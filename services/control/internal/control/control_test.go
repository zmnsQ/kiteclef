package control

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"

	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sort"

	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"remotedesktop/control/internal/contract"
)

const protocol = "../../../../protocol/v1"

func parse(b []byte) M {
	var m M
	if len(b) > 0 {
		if e := json.Unmarshal(b, &m); e != nil {
			panic(e)
		}
	}
	return m
}
func TestVectors(t *testing.T) {
	w, e := contract.Load()
	if e != nil {
		t.Fatal(e)
	}
	for _, name := range []string{"openapi.json", "signaling.schema.json", "errors.json"} {
		want, e := os.ReadFile(filepath.Join(protocol, name))
		if e != nil {
			t.Fatal(e)
		}
		got, _ := contract.Documents.ReadFile(name)
		if !bytes.Equal(got, want) {
			t.Fatalf("stale embedded %s; run go generate ./...", name)
		}
	}
	b, e := os.ReadFile(filepath.Join(protocol, "vectors.json"))
	if e != nil {
		t.Fatal(e)
	}
	v := parse(b)
	keys := v["device_keys"].(M)
	reg := v["register"].(M)
	req := reg["request"].(M)
	if !verify(str(req, "public_key"), str(req, "proof"), "remoteDesktop/v1/device", reg["signed_body"].(M)) {
		t.Fatal("register proof")
	}
	for i, item := range v["signaling"].([]any) {
		f := item.(M)
		if e = w.Signal.Validate(f); e != nil {
			t.Fatal(e)
		}
		if hash(contract.Bytes(f)) != v["frame_hashes"].([]any)[i] {
			t.Fatal("digest")
		}
		sig := str(f, "sig")
		delete(f, "sig")
		if !verify(str(keys, str(f, "from")), sig, "remoteDesktop/v1/signal", f) {
			t.Fatal("signal signature")
		}
		if p := f["payload"].(M); p["sdp"] != nil {
			if _, ok := sdpICE(str(p, "sdp"), str(p, "fingerprint_sha256")); !ok {
				t.Fatal("vector SDP")
			}
		}
	}
	if len(w.Operations) != 31 {
		t.Fatal("REST route count", len(w.Operations))
	}
}

type lab struct {
	t            *testing.T
	s            *Server
	h            *httptest.Server
	now          atomic.Int64
	ops, signals map[string]bool
}
type endpoint struct {
	id, token, refresh string
	priv               ed25519.PrivateKey
	version            int
	c                  *websocket.Conn
}

func newLab(t *testing.T, st Store) *lab {
	t.Helper()
	return newLabWith(t, st, Options{TURNSecret: "fixture-secret", TURNURLs: []string{"turn:relay.example:3478"}})
}
func newLabWith(t *testing.T, st Store, opts Options) *lab {
	t.Helper()
	l := &lab{t: t, ops: map[string]bool{}, signals: map[string]bool{}}
	l.now.Store(time.Now().Unix())
	opts.Now = func() time.Time { return time.Unix(l.now.Load(), 0).UTC() }
	s, e := New(st, opts)
	if e != nil {
		t.Fatal(e)
	}
	l.s = s
	l.h = httptest.NewTLSServer(s)
	t.Cleanup(func() { l.h.Close(); s.Close(); st.Close() })
	return l
}
func (l *lab) req(method, path, access string, body any, key string, want int) M {
	l.t.Helper()
	var b []byte
	if body != nil {
		b, _ = json.Marshal(body)
	}
	return l.raw(method, path, access, b, key, want)
}
func (l *lab) raw(method, path, access string, b []byte, key string, want int) M {
	l.t.Helper()
	r, e := http.NewRequest(method, l.h.URL+"/v1"+path, bytes.NewReader(b))
	if e != nil {
		l.t.Fatal(e)
	}
	if access != "" {
		r.Header.Set("Authorization", "Bearer "+access)
	}
	if key != "" {
		r.Header.Set("Idempotency-Key", key)
	}
	_, pattern := l.s.mux.Handler(r)
	if pattern != "" {
		l.ops[pattern] = true
	}
	r.Header.Set("Content-Type", "application/json")
	resp, e := l.h.Client().Do(r)
	if e != nil {
		l.t.Fatal(e)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	o := parse(data)
	if resp.StatusCode != want {
		l.t.Fatalf("%s %s got %d, want %d (%v)", method, path, resp.StatusCode, want, o)
	}
	if want < 300 {
		for _, op := range l.s.wire.Operations {
			if op.Pattern != pattern {
				continue
			}
			if model := op.Outputs[want]; model != "" {
				if err := l.s.wire.Schemas[model].Validate(o); err != nil {
					l.t.Fatalf("invalid %s response: %v", model, err)
				}
			} else if len(data) != 0 {
				l.t.Fatal("unexpected response body")
			}
		}
	}
	if want >= 400 {
		if l.s.wire.Errors[str(o, "code")] != want || !validID(str(o, "request_id")) {
			l.t.Fatal("invalid error", o)
		}
	}
	return o
}
func (l *lab) actor(email string) *endpoint {
	l.t.Helper()
	if _, e := l.s.Seed(context.Background(), email, "fixture-password"); e != nil {
		l.t.Fatal(e)
	}
	m := l.req("POST", "/auth/login", "", M{"email": email, "password": "fixture-password"}, "", 200)
	_, p, _ := ed25519.GenerateKey(rand.Reader)
	return &endpoint{id: uuid(), priv: p, token: str(m, "access_token"), refresh: str(m, "refresh_token"), version: 1}
}
func sign(k ed25519.PrivateKey, domain string, m M) string {
	return b64.EncodeToString(ed25519.Sign(k, append([]byte(domain+"\x00"), contract.Bytes(m)...)))
}
func pub(k ed25519.PrivateKey) string { return b64.EncodeToString(k.Public().(ed25519.PublicKey)) }
func (l *lab) challenge(a *endpoint, purpose string) M {
	l.t.Helper()
	return l.req("POST", "/devices/challenges", a.token, M{"device_id": a.id, "purpose": purpose}, "", 201)
}
func (l *lab) register(a *endpoint) {
	l.t.Helper()
	ch := l.challenge(a, "register")
	payload := M{"device_id": a.id, "public_key": pub(a.priv), "display_name": "端点", "platform": "macos", "challenge_id": ch["challenge_id"], "proof": sign(a.priv, "remoteDesktop/v1/device", M{"challenge": ch, "public_key": pub(a.priv)})}
	key := uuid()
	d := l.req("POST", "/devices", a.token, payload, key, 201)
	l.req("POST", "/devices", a.token, payload, key, 201)
	payload["display_name"] = "different"
	l.req("POST", "/devices", a.token, payload, key, 409)
	if str(d, "device_id") != a.id {
		l.t.Fatal(d)
	}
}
func (l *lab) ticket(a *endpoint) string {
	l.t.Helper()
	ch := l.challenge(a, "socket")
	m := l.req("POST", "/devices/"+a.id+"/signal-tickets", a.token, M{"challenge_id": ch["challenge_id"], "proof": sign(a.priv, "remoteDesktop/v1/device", M{"challenge": ch, "public_key": pub(a.priv)})}, "", 201)
	return str(m, "ticket")
}
func (l *lab) dial(token string) (*websocket.Conn, int) {
	l.t.Helper()
	d := websocket.Dialer{Subprotocols: []string{"rd.v1"}, TLSClientConfig: l.h.Client().Transport.(*http.Transport).TLSClientConfig}
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+token)
	c, resp, err := d.Dial("wss"+strings.TrimPrefix(l.h.URL, "https")+"/v1/signal", hdr)
	if err != nil {
		if resp == nil {
			l.t.Fatal(err)
		}
		defer resp.Body.Close()
		return nil, resp.StatusCode
	}
	if c.Subprotocol() != "rd.v1" {
		l.t.Fatal("subprotocol")
	}
	l.t.Cleanup(func() { c.Close() })
	return c, 101
}
func (l *lab) connect(a *endpoint) {
	l.t.Helper()
	var n int
	a.c, n = l.dial(l.ticket(a))
	if n != 101 {
		l.t.Fatal(n)
	}
}
func (l *lab) read(a *endpoint, kind string) M {
	l.t.Helper()
	for {
		a.c.SetReadDeadline(time.Now().Add(5 * time.Second))
		_, b, e := a.c.ReadMessage()
		if e != nil {
			l.t.Fatalf("read %s: %v", kind, e)
		}
		m := parse(b)
		if e = l.s.wire.Signal.Validate(m); e != nil {
			l.t.Fatalf("invalid server frame %v: %v", m, e)
		}
		ty := str(m, "type")
		l.signals[ty] = true
		if ty == kind {
			return m
		}
		if ty != "presence" {
			l.t.Fatalf("wanted %s got %v", kind, m)
		}
	}
}
func (l *lab) send(a *endpoint, target, ty, sid string, g int, payload M) M {
	l.t.Helper()
	f := M{"v": 1, "id": uuid(), "type": ty, "from": a.id, "to": target, "payload": payload}
	if sid != "" {
		f["sid"] = sid
		f["generation"] = g
	}
	if target != "server" {
		f["key_version"] = a.version
		f["sig"] = sign(a.priv, "remoteDesktop/v1/signal", f)
	}
	if err := a.c.WriteJSON(f); err != nil {
		l.t.Fatal(err)
	}
	l.signals[ty] = true
	return f
}
func (l *lab) ack(a *endpoint, id string) {
	l.t.Helper()
	ack := l.read(a, "ack")
	if str(ack["payload"].(M), "request_id") != id {
		l.t.Fatal("wrong ack", ack)
	}
}
func (l *lab) expectErr(a *endpoint, code string) {
	l.t.Helper()
	m := l.read(a, "error")
	if str(m["payload"].(M), "code") != code {
		l.t.Fatalf("wanted %s got %v", code, m)
	}
}
func (l *lab) forward(a, d *endpoint, ty, sid string, g int, b M) M {
	l.t.Helper()
	f := l.send(a, d.id, ty, sid, g, b)
	l.ack(a, str(f, "id"))
	actual := l.read(d, ty)
	if !bytes.Equal(contract.Bytes(f), contract.Bytes(actual)) {
		l.t.Fatal("altered signed frame")
	}
	return f
}
func (l *lab) clock(d time.Duration) { l.now.Add(int64(d / time.Second)) }
func (l *lab) rotate(a *endpoint) {
	l.t.Helper()
	ch := l.challenge(a, "rotate")
	_, newPriv, _ := ed25519.GenerateKey(rand.Reader)
	body := M{"challenge": ch, "public_key": pub(a.priv), "new_public_key": pub(newPriv)}
	req := M{"challenge_id": ch["challenge_id"], "new_public_key": pub(newPriv), "old_proof": sign(a.priv, "remoteDesktop/v1/device", body), "new_proof": sign(newPriv, "remoteDesktop/v1/device", body)}
	resp := l.req("PUT", "/devices/"+a.id+"/key", a.token, req, uuid(), 200)
	a.priv = newPriv
	a.version++
	if integer(resp, "key_version") != a.version {
		l.t.Fatal(resp)
	}
}

func TestEndToEnd(t *testing.T) { exercise(t, NewMemory()) }
func TestPostgresEndToEnd(t *testing.T) {
	dsn := os.Getenv("CONTROL_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("set CONTROL_TEST_DATABASE_URL to a disposable PostgreSQL database")
	}
	st, e := OpenPostgres(context.Background(), dsn)
	if e != nil {
		t.Fatal(e)
	}
	exercise(t, st)
}
func exercise(t *testing.T, store Store) {
	l := newLab(t, store)
	suffix := uuid() + "@test.example"
	v, h := l.actor("v"+suffix), l.actor("h"+suffix)
	l.register(v)
	l.register(h)
	dpath := "/devices/" + h.id
	l.req("GET", dpath, v.token, nil, "", 404)
	l.req("GET", dpath, h.token, nil, "", 200)
	first := l.req("GET", "/me/config", v.token, nil, "", 200)
	pref := M{"expected_revision": integer(first, "revision"), "preferences": M{"target_fps": "60"}}
	l.req("PUT", "/me/config", v.token, pref, uuid(), 200)
	l.req("PUT", "/me/config", v.token, pref, uuid(), 409)
	l.req("GET", dpath+"/acl", h.token, nil, "", 200)
	code := l.req("POST", dpath+"/access-codes", h.token, M{"scopes": []string{"view", "input"}}, uuid(), 201)
	redeem := M{"code": code["code"], "viewer_device_id": v.id}
	g := l.req("POST", "/access-codes/redeem", v.token, redeem, uuid(), 201)
	l.req("POST", "/access-codes/redeem", v.token, redeem, uuid(), 403)
	page := l.req("GET", "/devices?limit=1", v.token, nil, "", 200)
	if cursor := str(page, "next_cursor"); cursor == "" {
		t.Fatal("missing pagination")
	} else {
		l.req("GET", "/devices?limit=1&cursor="+cursor, v.token, nil, "", 200)
	}
	l.connect(v)
	tk := l.ticket(h)
	var status int
	h.c, status = l.dial(tk)
	if status != 101 {
		t.Fatal(status)
	}
	if _, n := l.dial(tk); n != 401 {
		t.Fatal("ticket reused")
	}
	l.read(v, "presence")
	// Exercise wake dispatch from an explicitly opted-in online proxy, through authenticated boot.
	sleeper := l.actor("h" + suffix)
	l.register(sleeper)
	heartbeat := l.send(h, "server", "heartbeat", "", 0, M{"wake_targets": []string{sleeper.id}})
	l.ack(h, str(heartbeat, "id"))
	job := l.req("POST", "/devices/"+sleeper.id+"/wake", h.token, nil, uuid(), 202)
	if str(job, "state") != "queued" {
		t.Fatal(job)
	}
	action := l.read(h, "wol.dispatch")
	if str(action["payload"].(M), "wake_id") != str(job, "wake_id") {
		t.Fatal("wrong wake job")
	}
	wr := l.send(h, "server", "wol.result", "", 0, M{"wake_id": job["wake_id"], "state": "sent"})
	l.ack(h, str(wr, "id"))
	jpath := "/wake/" + str(job, "wake_id")
	if got := l.req("GET", jpath, h.token, nil, "", 200); str(got, "state") != "sent" {
		t.Fatal(got)
	}
	l.connect(sleeper)
	if got := l.req("GET", jpath, h.token, nil, "", 200); str(got, "state") != "online" {
		t.Fatal(got)
	}
	b, e := os.ReadFile(filepath.Join(protocol, "vectors.json"))
	if e != nil {
		t.Fatal(e)
	}
	vs := parse(b)["signaling"].([]any)
	tmpl := vs[0].(M)["payload"].(M)
	inviteBody := M{"mode": "builtin.rtc", "scopes": []string{"view", "input"}, "formats": tmpl["formats"], "expires_at": stamp(time.Unix(l.now.Load()+60, 0)), "grant_id": g["grant_id"]}
	sid := uuid()
	// Approval may require the recipient to visit system permission settings.
	// Reject invitations beyond the advertised five-minute review window.
	tooLong := M{"mode": "builtin.rtc", "scopes": []string{"view", "input"}, "formats": tmpl["formats"], "expires_at": stamp(time.Unix(l.now.Load()+301, 0)), "grant_id": g["grant_id"]}
	l.send(v, h.id, "session.invite", uuid(), 1, tooLong)
	l.expectErr(v, "EXPIRED")
	// 0.2.1 binaries installed before capability negotiation sign a 299s invitation.
	inviteBody["expires_at"] = stamp(time.Unix(l.now.Load()+299, 0))
	invite := l.forward(v, h, "session.invite", sid, 1, inviteBody)
	l.req("GET", "/devices/"+v.id, h.token, nil, "", 200)
	deny := M{"invite_hash": hash(contract.Bytes(invite)), "reason": "declined"}
	l.forward(h, v, "session.reject", sid, 1, deny)
	l.req("GET", "/devices/"+v.id, h.token, nil, "", 404)
	l.send(v, h.id, "session.invite", uuid(), 1, inviteBody)
	l.expectErr(v, "FORBIDDEN")
	aclReq := M{"expected_revision": 0, "entries": []M{{"viewer_device_id": v.id, "scopes": []string{"view", "input"}}}}
	l.req("PUT", dpath+"/acl", h.token, aclReq, uuid(), 200)
	l.req("PUT", dpath+"/acl", h.token, aclReq, uuid(), 409)
	sid = uuid()
	delete(inviteBody, "grant_id")
	l.send(v, h.id, "session.invite", uuid(), 1, inviteBody)
	l.expectErr(v, "FORBIDDEN")
	code = l.req("POST", dpath+"/access-codes", h.token, M{"scopes": []string{"view", "input"}}, uuid(), 201)
	redeem["code"] = code["code"]
	inviteBody["grant_id"] = l.req("POST", "/access-codes/redeem", v.token, redeem, uuid(), 201)["grant_id"]
	invite = l.forward(v, h, "session.invite", sid, 1, inviteBody)
	accept := l.forward(h, v, "session.accept", sid, 1, M{"invite_hash": hash(contract.Bytes(invite)), "mode": "builtin.rtc", "granted": []string{"view", "input"}, "expires_at": stamp(time.Unix(l.now.Load()+3000, 0))})
	offerBody := vs[2].(M)["payload"].(M)
	offerBody["accept_hash"] = hash(contract.Bytes(accept))
	// Candidate arriving before signed SDP is held and released after matching MID/ufrag.
	cand := l.send(v, h.id, "ice.candidate", sid, 1, M{"mid": "v", "ufrag": "testview", "candidate": "candidate:1 1 udp 100 192.0.2.1 49160 typ host"})
	l.ack(v, str(cand, "id"))
	offer := l.forward(v, h, "rtc.offer", sid, 1, offerBody)
	queued := l.read(h, "ice.candidate")
	if str(queued, "id") != str(cand, "id") {
		t.Fatal(queued)
	}
	// An exact retry acks without forwarding it a second time.
	if e = v.c.WriteJSON(offer); e != nil {
		t.Fatal(e)
	}
	l.ack(v, str(offer, "id"))
	bad := M{}
	for k, x := range offer {
		bad[k] = x
	}
	bad["id"] = uuid()
	if e = v.c.WriteJSON(bad); e != nil {
		t.Fatal(e)
	}
	l.expectErr(v, "UNAUTHENTICATED")
	ansBody := vs[3].(M)["payload"].(M)
	ansBody["offer_hash"] = hash(contract.Bytes(offer))
	l.forward(h, v, "rtc.answer", sid, 1, ansBody)
	checkLiveMetrics(t, l, sid, v, h)
	l.forward(v, h, "ice.end", sid, 1, M{"mid": "v", "ufrag": "testview"})
	l.send(v, h.id, "ice.end", sid, 1, M{"mid": "v", "ufrag": "old"})
	l.expectErr(v, "STALE_GENERATION")
	rr := l.send(v, "server", "relay.request", sid, 1, M{"reason": "direct_failed"})
	relay := l.read(v, "relay.ticket")["payload"].(M)
	if str(relay, "request_id") != str(rr, "id") {
		t.Fatal(relay)
	}
	mac := hmac.New(sha1.New, []byte("fixture-secret"))
	mac.Write([]byte(str(relay, "username")))
	if base64.StdEncoding.EncodeToString(mac.Sum(nil)) != str(relay, "credential") {
		t.Fatal("TURN HMAC")
	}
	// The credentials endpoint is bounded even when the caller varies request IDs.
	for i := 0; i < 3; i++ {
		l.send(v, "server", "relay.request", sid, 1, M{"reason": "refresh"})
		l.read(v, "relay.ticket")
	}
	l.send(v, "server", "relay.request", sid, 1, M{"reason": "refresh"})
	l.expectErr(v, "RATE_LIMITED")
	altered := M{}
	for k, x := range offer {
		if k != "sig" {
			altered[k] = x
		}
	}
	altered["payload"] = M{"accept_hash": hash(contract.Bytes(accept)), "sdp": "v=0", "fingerprint_sha256": str(offerBody, "fingerprint_sha256")}
	altered["sig"] = sign(v.priv, "remoteDesktop/v1/signal", altered)
	if e = v.c.WriteJSON(altered); e != nil {
		t.Fatal(e)
	}
	l.expectErr(v, "CONFLICT")
	l.forward(h, v, "rtc.restart_request", sid, 1, M{"reason": "retry_direct"})
	off2 := l.forward(v, h, "rtc.offer", sid, 2, offerBody)
	ansBody["offer_hash"] = hash(contract.Bytes(off2))
	l.forward(h, v, "rtc.answer", sid, 2, ansBody)
	l.send(v, h.id, "ice.end", sid, 1, M{"mid": "v", "ufrag": "testview"})
	l.expectErr(v, "STALE_GENERATION")
	l.forward(v, h, "session.close", sid, 2, M{"reason": "user"})
	l.send(v, "server", "relay.request", sid, 2, M{"reason": "refresh"})
	l.expectErr(v, "EXPIRED")
	if e = v.c.WriteJSON(rr); e != nil {
		t.Fatal(e)
	}
	l.expectErr(v, "EXPIRED")
	oldTicket := l.ticket(h)
	l.rotate(h)
	if _, n := l.dial(oldTicket); n != 401 {
		t.Fatal("old key still accepted")
	}
	l.connect(h)
	revoked := l.ticket(h)
	l.req("DELETE", dpath+"/key", h.token, nil, uuid(), 204)
	if _, n := l.dial(revoked); n != 401 {
		t.Fatal("revoked ticket was accepted")
	}
	newer := l.req("POST", "/auth/refresh", "", M{"refresh_token": v.refresh}, "", 200)
	l.req("POST", "/auth/refresh", "", M{"refresh_token": v.refresh}, "", 401)
	l.req("GET", "/me/config", str(newer, "access_token"), nil, "", 401)
	if len(l.signals) != 17 {
		var got []string
		for k := range l.signals {
			got = append(got, k)
		}
		sort.Strings(got)
		t.Fatalf("wire types %d: %s", len(got), got)
	}
	if len(l.ops) != 20 {
		t.Fatalf("REST operations %d: %v", len(l.ops), l.ops)
	}
}
func TestBoundaryCases(t *testing.T) {
	l := newLab(t, NewMemory())
	a := l.actor("bounds@test.example")
	l.register(a)
	l.raw("POST", "/devices/challenges", a.token, []byte(`{"purpose":"register","purpose":"rotate","device_id":"x"}`), "", 400)
	l.raw("POST", "/devices/challenges", a.token, bytes.Repeat([]byte("a"), (256<<10)+1), "", 400)
	l.req("PUT", "/me/config", a.token, M{"expected_revision": 0, "preferences": M{}}, "not-uuid", 400)
	tk := l.ticket(a)
	l.clock(31 * time.Second)
	if _, n := l.dial(tk); n != 401 {
		t.Fatal("expired socket ticket")
	}
	ch := l.challenge(a, "rotate")
	_, next, _ := ed25519.GenerateKey(rand.Reader)
	body := M{"challenge": ch, "public_key": pub(a.priv), "new_public_key": pub(next)}
	payload := M{"new_public_key": pub(next), "challenge_id": ch["challenge_id"], "old_proof": sign(next, "remoteDesktop/v1/device", body), "new_proof": sign(next, "remoteDesktop/v1/device", body)}
	l.req("PUT", "/devices/"+a.id+"/key", a.token, payload, uuid(), 401)
	l.clock(61 * time.Second)
	payload["old_proof"] = sign(a.priv, "remoteDesktop/v1/device", body)
	l.req("PUT", "/devices/"+a.id+"/key", a.token, payload, uuid(), 410)
	l.clock(5 * time.Minute)
	l.req("DELETE", "/devices/"+a.id+"/key", a.token, nil, uuid(), 403)
	l.req("POST", "/auth/login", "", M{"email": "bounds@test.example", "password": "bad"}, "", 401)

}

func TestACLRevocationAndPresenceReplacement(t *testing.T) {
	l := newLab(t, NewMemory())
	a, b := l.actor("viewer@test.example"), l.actor("host@test.example")
	l.register(a)
	l.register(b)
	path := "/devices/" + b.id + "/acl"
	l.req("PUT", path, b.token, M{"expected_revision": 0, "entries": []M{{"viewer_device_id": a.id, "scopes": []string{"view", "input"}}}}, uuid(), 200)
	l.connect(a)
	l.connect(b)
	l.read(a, "presence")
	old := b.c
	l.connect(b)
	old.SetReadDeadline(time.Now().Add(time.Second))
	for {
		_, _, err := old.ReadMessage()
		if err != nil {
			break
		}
	}
	if d := l.req("GET", "/devices/"+b.id, a.token, nil, "", 200); d["presence"] != "online" {
		t.Fatal("old reader removed replacement", d)
	}
	vec, _ := os.ReadFile(filepath.Join(protocol, "vectors.json"))
	fm := parse(vec)["signaling"].([]any)[0].(M)["payload"].(M)["formats"]
	sid := uuid()
	code := l.req("POST", "/devices/"+b.id+"/access-codes", b.token, M{"scopes": []string{"view", "input"}}, uuid(), 201)
	g := l.req("POST", "/access-codes/redeem", a.token, M{"code": code["code"], "viewer_device_id": a.id}, uuid(), 201)
	inv := l.forward(a, b, "session.invite", sid, 1, M{"mode": "builtin.rtc", "scopes": []string{"view", "input"}, "formats": fm, "grant_id": g["grant_id"], "expires_at": stamp(time.Unix(l.now.Load()+60, 0))})
	l.forward(b, a, "session.accept", sid, 1, M{"mode": "builtin.rtc", "granted": []string{"view", "input"}, "invite_hash": hash(contract.Bytes(inv)), "expires_at": stamp(time.Unix(l.now.Load()+300, 0))})
	l.req("PUT", path, b.token, M{"expected_revision": 1, "entries": []M{{"viewer_device_id": a.id, "scopes": []string{"view"}}}}, uuid(), 200)
	for _, p := range []*endpoint{a, b} {
		p.c.SetReadDeadline(time.Now().Add(2 * time.Second))
		for {
			_, _, e := p.c.ReadMessage()
			if e != nil {
				if !websocket.IsCloseError(e, 1008) {
					t.Fatalf("want policy close, got %v", e)
				}
				break
			}
		}
	}
	l.connect(a)
	l.connect(b)
	l.send(a, "server", "relay.request", sid, 1, M{"reason": "refresh"})
	l.expectErr(a, "EXPIRED")
	l.clock(46 * time.Second)
	limit := time.Now().Add(4 * time.Second)
	for {
		d := l.req("GET", "/devices/"+b.id, b.token, nil, "", 200)
		if d["presence"] == "offline" {
			break
		}
		if time.Now().After(limit) {
			t.Fatal("heartbeat TTL")
		}
		time.Sleep(40 * time.Millisecond)
	}
}
func TestCodeOnlyReplacementExpiryAndViewerBinding(t *testing.T) {
	l := newLab(t, NewMemory())
	v, h := l.actor("lookup-v@test.example"), l.actor("lookup-h@test.example")
	l.register(v)
	l.register(h)
	path := "/devices/" + h.id + "/access-codes"
	issue := func() string {
		return str(l.req("POST", path, h.token, M{"scopes": []string{"view"}}, uuid(), 201), "code")
	}
	redeem := func(code, viewer, bearer string, status int) M {
		return l.req("POST", "/access-codes/redeem", bearer, M{"viewer_device_id": viewer, "code": code}, uuid(), status)
	}
	first := issue()
	current := issue()
	redeem(first, v.id, v.token, 403)
	redeem(current, h.id, v.token, 403)
	g := redeem(current, v.id, v.token, 201)
	if g["host_device_id"] != h.id || g["viewer_device_id"] != v.id {
		t.Fatalf("incorrect grant binding")
	}
	redeem(current, v.id, v.token, 403)
	l.clock(time.Minute)
	expired := issue()
	l.clock(5 * time.Minute)
	redeem(expired, v.id, v.token, 403)
	for i := 0; i < 4; i++ {
		redeem(expired, v.id, v.token, 403)
	}
	redeem(expired, v.id, v.token, 429)
}

func TestCodesGrantExpiryAndRate(t *testing.T) {
	l := newLab(t, NewMemory())
	a, b := l.actor("codes-v@test.example"), l.actor("codes-h@test.example")
	l.register(a)
	l.register(b)
	path := "/devices/" + b.id + "/access-codes"
	issued := l.req("POST", path, b.token, M{"scopes": []string{"view"}}, uuid(), 201)
	digits := str(issued, "code")
	bad := "00000000"
	if digits == bad {
		bad = "00000001"
	}
	req := M{"viewer_device_id": a.id, "host_device_id": b.id, "code": bad}
	id := uuid()
	err1 := l.req("POST", "/access-codes/redeem", a.token, req, id, 403)
	for i := 0; i < 5; i++ {
		r := l.req("POST", "/access-codes/redeem", a.token, req, id, 403)
		if err1["request_id"] != r["request_id"] {
			t.Fatal("failed retry changed result")
		}
	}
	req["code"] = digits
	l.req("POST", "/access-codes/redeem", a.token, req, id, 409)
	l.req("POST", "/access-codes/redeem", a.token, req, uuid(), 201)
	issued = l.req("POST", path, b.token, M{"scopes": []string{"view"}}, uuid(), 201)
	digits = str(issued, "code")
	bad = "00000000"
	if digits == bad {
		bad = "00000001"
	}
	req["code"] = bad
	for i := 0; i < 5; i++ {
		l.req("POST", "/access-codes/redeem", a.token, req, uuid(), 403)
	}
	req["code"] = digits
	l.req("POST", "/access-codes/redeem", a.token, req, uuid(), 403)
	issued = l.req("POST", path, b.token, M{"scopes": []string{"view"}}, uuid(), 201)
	req["code"] = issued["code"]
	l.clock(5 * time.Minute)
	l.req("POST", "/access-codes/redeem", a.token, req, uuid(), 403)
	for i := 0; i < 10; i++ {
		l.req("POST", path, b.token, M{"scopes": []string{"view"}}, uuid(), 201)
	}
	l.req("POST", path, b.token, M{"scopes": []string{"view"}}, uuid(), 429)
}

// Simultaneous transmissions of a single idempotency key must have one durable effect.
func TestConcurrentConfig(t *testing.T) {
	l := newLab(t, NewMemory())
	a := l.actor("cas@test.example")
	const n = 8
	tasks := make(chan error, n)
	key := uuid()
	for i := 0; i < n; i++ {
		go func() {
			req, e := http.NewRequest("PUT", l.h.URL+"/v1/me/config", strings.NewReader(`{"expected_revision":0,"preferences":{}}`))
			if e == nil {
				req.Header.Set("Authorization", "Bearer "+a.token)
				req.Header.Set("Idempotency-Key", key)
				var resp *http.Response
				resp, e = l.h.Client().Do(req)
				if e == nil {
					var p preferences
					e = json.NewDecoder(resp.Body).Decode(&p)
					resp.Body.Close()
					if resp.StatusCode != 200 || p.Revision != 1 {
						e = fmt.Errorf("status=%d revision=%d", resp.StatusCode, p.Revision)
					}
				}
			}
			tasks <- e
		}()
	}
	for i := 0; i < n; i++ {
		if e := <-tasks; e != nil {
			t.Fatal(e)
		}
	}
}
