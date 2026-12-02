package control

import (
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"reflect"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"
)

const adminSecret = "test-admin-credential-over-twenty-characters"

func TestRegistrationPasswordAuditAndPreferences(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{RegistrationMode: "open", AdminToken: adminSecret})
	email, pass := "owner@example.test", "first-owner-password"
	post := func(path, token string, body M, status int) M { return l.req("POST", path, token, body, "", status) }
	login := func(p string, status int) M { return post("/auth/login", "", M{"email": email, "password": p}, status) }
	if l.req("GET", "/instance", "", nil, "", 200)["registration_mode"] != "open" {
		t.Fatal("registration mode")
	}
	l.req("GET", "/audit", "", nil, "", 401)
	post("/auth/register", "", M{"email": email, "password": "short"}, 400)
	owner := post("/auth/register", "", M{"email": email, "password": pass}, 201)["account_id"]
	post("/auth/register", "", M{"email": strings.ToUpper(email), "password": pass}, 409)
	login("invalid-password", 401)
	first := login(pass, 200)
	second := login(pass, 200)
	access := str(first, "access_token")
	full := M{"gaming": M{"version": 1, "selected": "g", "layouts": []M{{"id": "g", "name": "移动", "keys": []M{{"id": "w", "label": "W", "usage": 26, "x": 0.2, "y": 0.65, "scale": 1.35, "opacity": 0.61, "shape": "stick"}}}}}, "desktop_settings": M{"quality": "uhd", "prevent_sleep": true, "start_at_login": false, "lock_after_session": true, "boss_key": "F8"}}
	put := M{"expected_revision": 0, "preferences": full}
	l.req("PUT", "/me/config", access, put, uuid(), 200)
	l.req("PUT", "/me/config", access, put, uuid(), 409)
	round := l.req("GET", "/me/config", access, nil, "", 200)
	if !reflect.DeepEqual(parse(marshal(full)), round["preferences"]) {
		t.Fatal("configuration did not round trip", round)
	}
	bad := parse(marshal(put))
	bad["expected_revision"] = 1
	bad["preferences"].(M)["gaming"].(M)["layouts"].([]any)[0].(M)["keys"].([]any)[0].(M)["usage"] = 232
	l.req("PUT", "/me/config", access, bad, uuid(), 400)
	post("/auth/password", access, M{"old_password": "wrong", "new_password": "even-better-password"}, 401)
	post("/auth/password", access, M{"old_password": pass, "new_password": "even-better-password"}, 200)
	for _, fam := range []M{first, second} {
		l.req("GET", "/me/config", str(fam, "access_token"), nil, "", 401)
		post("/auth/refresh", "", M{"refresh_token": fam["refresh_token"]}, 401)
	}
	login(pass, 401)
	newLogin := login("even-better-password", 200)
	if newLogin["account_id"] != owner {
		t.Fatal("account identifier changed")
	}
	access = str(newLogin, "access_token")
	page := l.req("GET", "/audit?limit=1", access, nil, "", 200)
	cursor := str(page, "next_cursor")
	next := l.req("GET", "/audit?cursor="+cursor+"&limit=1", access, nil, "", 200)
	if cursor == "" || reflect.DeepEqual(next["items"], page["items"]) {
		t.Fatal("audit cursor did not advance")
	}
	all := string(marshal(l.req("GET", "/audit", access, nil, "", 200)))
	for _, event := range []string{"password.change", "register", "UNAUTHENTICATED"} {
		if !strings.Contains(all, event) {
			t.Fatalf("audit missing %s", event)
		}
	}
	for _, cred := range []string{pass, "even-better-password", access, str(first, "refresh_token"), email} {
		if strings.Contains(all, cred) {
			t.Fatal("audit exposed a credential or email")
		}
	}
	other := l.actor("other@example.test")
	if strings.Contains(string(marshal(l.req("GET", "/audit", other.token, nil, "", 200))), "password.change") {
		t.Fatal("cross-account audit disclosure")
	}
}
func marshal(v any) []byte {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return b
}

func TestAdminAndSingleUseInvites(t *testing.T) {
	closed := newLab(t, NewMemory())
	closed.req("POST", "/auth/register", "", M{"email": "closed@example.test", "password": "example-password"}, "", 403)
	adminForm(t, closed, "/admin", nil, nil, "", 404)
	l := newLabWith(t, NewMemory(), Options{RegistrationMode: "invite", AdminToken: adminSecret, InviteCodes: []string{"deploy-test-invite"}})
	owner := l.req("POST", "/auth/register", "", M{"email": "owner@example.test", "password": "owner-password", "invite_code": "deploy-test-invite"}, "", 201)
	adminForm(t, l, "/admin", nil, nil, "", 401)
	html, cookie := adminForm(t, l, "/admin", nil, nil, adminSecret, 200)
	if !strings.Contains(html, "owner@example.test") || cookie == nil || !cookie.HttpOnly || !cookie.Secure || cookie.SameSite != http.SameSiteStrictMode {
		t.Fatal("admin page auth/cookie")
	}
	csrf := regexp.MustCompile(`name="csrf" value="([^"]+)"`).FindStringSubmatch(html)[1]
	form := url.Values{"csrf": {csrf}, "account_id": {str(owner, "account_id")}, "limit": {"0"}}
	adminForm(t, l, "/admin/quota", form, nil, adminSecret, 403)
	adminForm(t, l, "/admin/quota", form, cookie, adminSecret+"!", 401)
	adminForm(t, l, "/admin/quota", form, cookie, adminSecret, 303)
	login := l.req("POST", "/auth/login", "", M{"email": "owner@example.test", "password": "owner-password"}, "", 200)
	summary := l.req("GET", "/metrics/summary", str(login, "access_token"), nil, "", 200)
	if integer(summary, "relay_quota") != 0 {
		t.Fatal(summary)
	}
	invitePage, _ := adminForm(t, l, "/admin/invites", url.Values{"csrf": {csrf}}, cookie, adminSecret, 200)
	code := regexp.MustCompile(`<code>([A-Za-z0-9_-]{43})</code>`).FindStringSubmatch(invitePage)[1]
	l.req("POST", "/auth/register", "", M{"email": "wrong@example.test", "password": "invite-password", "invite_code": "unused"}, "", 403)
	// Simultaneous admission cannot consume a code twice. Avoid the tracking map in lab.req.
	var wg sync.WaitGroup
	status := make(chan int, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			body := M{"email": fmt.Sprintf("guest%d@example.test", i), "password": "invite-password", "invite_code": code}
			r, err := l.h.Client().Post(l.h.URL+"/v1/auth/register", "application/json", strings.NewReader(string(marshal(body))))
			if err != nil {
				status <- 0
				return
			}
			r.Body.Close()
			status <- r.StatusCode
		}()
	}
	wg.Wait()
	close(status)
	counts := map[int]int{}
	for s := range status {
		counts[s]++
	}
	if counts[201] != 1 || counts[403] != 1 {
		t.Fatal(counts)
	}
	expired, _ := adminForm(t, l, "/admin/invites", url.Values{"csrf": {csrf}}, cookie, adminSecret, 200)
	expiredCode := regexp.MustCompile(`<code>([A-Za-z0-9_-]{43})</code>`).FindStringSubmatch(expired)[1]
	l.now.Add(86401)
	l.req("POST", "/auth/register", "", M{"email": "expired@example.test", "password": "invite-password", "invite_code": expiredCode}, "", 403)
}
func adminForm(t *testing.T, l *lab, path string, form url.Values, cookie *http.Cookie, pass string, want int) (string, *http.Cookie) {
	t.Helper()
	method := "GET"
	if form != nil {
		method = "POST"
	}
	r, _ := http.NewRequest(method, l.h.URL+path, strings.NewReader(form.Encode()))
	if form != nil {
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
	if cookie != nil {
		r.AddCookie(cookie)
	}
	if pass != "" {
		r.SetBasicAuth("admin", pass)
	}
	client := *l.h.Client()
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	resp, e := client.Do(r)
	if e != nil {
		t.Fatal(e)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != want {
		t.Fatalf("admin %s %d want %d: %s", path, resp.StatusCode, want, b)
	}
	var c *http.Cookie
	if cookies := resp.Cookies(); len(cookies) > 0 {
		c = cookies[0]
	}
	return string(b), c
}

// Reuse the real signed WSS session in both the memory and PostgreSQL suites.
func checkLiveMetrics(t *testing.T, l *lab, sid string, v, h *endpoint) {
	t.Helper()
	m := func(token string) M { return l.req("GET", "/metrics/summary", token, nil, "", 200) }
	audit := l.req("GET", "/audit", h.token, nil, "", 200)
	accepted := false
	for _, raw := range audit["items"].([]any) {
		e := raw.(M)
		if e["action"] == "session.accept" && e["session_id"] == sid {
			accepted = true
		}
	}
	if !accepted {
		t.Fatal("session approval absent from audit")
	}
	path := "/sessions/" + sid + "/path"
	report := func(a *endpoint, g int, pathName string, want int) {
		l.req("POST", path, a.token, M{"device_id": a.id, "generation": g, "path": pathName}, "", want)
	}
	if integer(m(v.token), "unreported_active_sessions") != 1 {
		t.Fatal("unreported session lost")
	}
	report(h, 1, "LAN", 403)
	report(v, 2, "P2P", 409)
	report(v, 1, "LAN", 200)
	report(v, 1, "IPv6", 200)
	b := m(h.token)
	if integer(b, "p2p_sessions") != 1 || integer(b, "relay_sessions") != 0 || integer(b, "unreported_active_sessions") != 0 {
		t.Fatal(b)
	}
	report(v, 1, "RELAY", 200)
	report(v, 1, "RELAY", 200)
	for _, a := range []*endpoint{v, h} {
		b = m(a.token)
		if integer(b, "p2p_sessions") != 0 || integer(b, "relay_sessions") != 1 || integer(b, "relay_tickets") != 0 {
			t.Fatal(b)
		}
	}
}
func stunFixture(t *testing.T, bad bool) string {
	t.Helper()
	c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			var buf [1500]byte
			n, src, err := c.ReadFromUDP(buf[:])
			if err != nil {
				return
			}
			if n != 20 {
				continue
			}
			reply := make([]byte, 32)
			copy(reply, buf[:20])
			binary.BigEndian.PutUint16(reply, 0x101)
			binary.BigEndian.PutUint16(reply[2:], 12)
			binary.BigEndian.PutUint16(reply[20:], 0x20)
			binary.BigEndian.PutUint16(reply[22:], 8)
			reply[25] = 1
			binary.BigEndian.PutUint16(reply[26:], uint16(src.Port)^0x2112)
			binary.BigEndian.PutUint32(reply[28:], binary.BigEndian.Uint32(src.IP.To4())^0x2112a442)
			if bad {
				reply[8] ^= 1
			}
			_, _ = c.WriteToUDP(reply, src)
		}
	}()
	t.Cleanup(func() { c.Close(); <-done })
	return c.LocalAddr().String()
}
func TestRegionalSelectionHealthAndQuota(t *testing.T) {
	healthy := stunFixture(t, false)
	invalid := stunFixture(t, true)
	if binding(context.Background(), invalid) == nil {
		t.Fatal("foreign transaction accepted")
	}
	if err := binding(context.Background(), healthy); err != nil {
		t.Fatal(err)
	}
	one := 1
	nodes := []RelayNode{
		{ID: "a", Region: "us", Secret: "regional-secret-a", ProbeAddr: healthy, URLs: []string{"turn:west.example:3478"}},
		{ID: "b", Region: "eu", Secret: "regional-secret-b", ProbeAddr: healthy, URLs: []string{"turn:east.example:3478"}},
		{ID: "bad", Region: "ap", Secret: "regional-secret-c", ProbeAddr: invalid, URLs: []string{"turn:down.example:3478"}},
	}
	l := newLabWith(t, NewMemory(), Options{RelayNodes: nodes, STUNURLs: []string{"stun:host.example:3478"}, MonthlyRelayQuota: &one})
	ready := false
	until := time.Now().Add(3 * time.Second)
	for time.Now().Before(until) {
		l.s.mu.Lock()
		ready = len(l.s.relayHealth) == 3
		l.s.mu.Unlock()
		if ready {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !ready {
		t.Fatal("regional health monitor did not run")
	}
	public := l.req("GET", "/instance", "", nil, "", 200)
	regions := public["relay_regions"].([]any)
	if len(regions) != 3 || regions[0].(M)["healthy"] != true || regions[2].(M)["healthy"] != false {
		t.Fatal(public)
	}
	for _, v := range []string{"regional-secret", "west.example", healthy} {
		if strings.Contains(string(marshal(public)), v) {
			t.Fatal("public directory leaked internal configuration")
		}
	}
	err := l.s.transaction(context.Background(), func(u *unit) {
		s, ok := l.s.selectRelay(u, "eu")
		if !ok || s.ID != "b" {
			t.Fatal("region preference", s)
		}
		s, ok = l.s.selectRelay(u, "ap")
		if !ok || s.ID == "bad" {
			t.Fatal("unhealthy selection")
		}
		sid, owner := uuid(), uuid()
		p := &peer{id: uuid(), owner: owner, region: "eu"}
		l.s.sessions[sid] = &session{viewer: p.id, accept: "accepted", generation: 1, expires: after(u.now, 30*time.Minute)}
		frame := M{"type": "relay.request", "sid": sid, "generation": float64(1), "id": uuid(), "payload": M{"reason": "direct_failed"}}
		code, emit := l.s.administrative(u, p, frame)
		if code != "" {
			t.Fatal(code)
		}
		r := parse(emit())["payload"].(M)
		if r["urls"].([]any)[0] != "turn:east.example:3478" {
			t.Fatal("wrong TURN node", r["urls"])
		}
		mac := hmac.New(sha1.New, []byte(nodes[1].Secret))
		mac.Write([]byte(str(r, "username")))
		if str(r, "credential") != base64.StdEncoding.EncodeToString(mac.Sum(nil)) {
			t.Fatal("wrong regional credential key")
		}
		if code, _ := l.s.administrative(u, p, frame); code != "RATE_LIMITED" {
			t.Fatal("quota not enforced", code)
		}
		if usage(u, "tickets", owner) != 1 || usage(u, "node_tickets", "b") != 1 {
			t.Fatal("incorrect accounting")
		}
		u.now = u.now.AddDate(0, 1, 0)
		if usage(u, "tickets", owner) != 0 || !l.s.chargeRelay(u, owner, "a") {
			t.Fatal("monthly reset")
		}
		if _, ok := l.s.selectRelay(u, "eu"); ok {
			t.Fatal("stale health received ticket")
		}
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestPasswordChangeRevokesSocket(t *testing.T) {
	l := newLab(t, NewMemory())
	a := l.actor("socket@example.test")
	l.register(a)
	l.connect(a)
	pending := l.ticket(a)
	l.req("POST", "/auth/password", a.token, M{"old_password": "fixture-password", "new_password": "rotated-socket-password"}, "", 200)
	if _, code := l.dial(pending); code != 401 {
		t.Fatal("socket ticket survived password change")
	}
	a.c.SetReadDeadline(time.Now().Add(2 * time.Second))
	for {
		_, _, err := a.c.ReadMessage()
		if err != nil {
			if netErr, ok := err.(net.Error); ok && netErr.Timeout() {
				t.Fatal("live socket survived password change")
			}
			break
		}
	}
}
