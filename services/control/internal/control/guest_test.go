package control

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"remotedesktop/control/internal/contract"
)

func startTestGuest(l *lab) *endpoint {
	l.t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		l.t.Fatal(err)
	}
	m := l.req("POST", "/auth/guest", "", M{"public_key": pub(key)}, "", 201)
	return &endpoint{id: str(m, "device_id"), token: str(m, "access_token"), refresh: str(m, "refresh_token"), priv: key, version: 1}
}

func TestGuestDeviceIsolationAndLimits(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{AdminToken: "test-private-admin-token-guest", RegistrationMode: "closed"})
	guest, registered := startTestGuest(l), l.actor("member@example.test")
	l.register(registered)
	l.req("GET", "/devices/"+guest.id, guest.token, nil, "", 404)
	l.req("POST", "/devices/challenges", registered.token, M{"device_id": guest.id, "purpose": "register"}, "", 403)
	l.req("POST", "/devices/challenges", guest.token, M{"device_id": uuid(), "purpose": "register"}, "", 403)
	ch := l.challenge(guest, "register")
	wrong := pub(registered.priv)
	l.req("POST", "/devices", guest.token, M{"device_id": guest.id, "public_key": wrong, "display_name": "Test", "platform": "linux", "challenge_id": ch["challenge_id"], "proof": sign(registered.priv, "remoteDesktop/v1/device", M{"challenge": ch, "public_key": wrong})}, uuid(), 403)
	l.register(guest)
	l.req("GET", "/devices/"+guest.id, guest.token, nil, "", 200)
	for _, path := range []string{"/devices", "/devices/" + registered.id, "/devices/" + guest.id + "/acl", "/me/config", "/metrics/summary", "/audit", "/wake/" + uuid()} {
		l.req("GET", path, guest.token, nil, "", 403)
	}
	l.req("POST", "/devices/challenges", guest.token, M{"device_id": guest.id, "purpose": "rotate"}, "", 403)
	l.req("POST", "/devices/"+guest.id+"/wake", guest.token, nil, uuid(), 403)
	l.req("POST", "/auth/password", guest.token, M{"old_password": "old-password", "new_password": "new-password-example"}, "", 403)
	l.req("PUT", "/devices/"+registered.id+"/acl", registered.token, M{"expected_revision": 0, "entries": []entry{{guest.id, []string{"view"}}}}, uuid(), 403)
	for _, scope := range []string{"file.write", "clipboard.read", "terminal", "seamless"} {
		l.req("POST", "/devices/"+guest.id+"/access-codes", guest.token, M{"scopes": []string{"view", scope}}, uuid(), 403)
	}
	l.req("POST", "/devices/"+guest.id+"/access-codes", guest.token, M{"scopes": []string{"view", "ports"}}, uuid(), 400)
	l.req("DELETE", "/auth/guest", registered.token, nil, "", 403)
	r, _ := http.NewRequest("GET", l.h.URL+"/admin", nil)
	r.Header.Set("Authorization", "Bearer "+guest.token)
	resp, err := l.h.Client().Do(r)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 401 {
		t.Fatalf("guest admin response %d", resp.StatusCode)
	}
	for i := 1; i < 6; i++ {
		startTestGuest(l)
	}
	l.req("POST", "/auth/guest", "", M{"public_key": pub(guest.priv)}, "", 429)
	l.clock(59 * time.Minute)
	m := l.req("POST", "/auth/refresh", "", M{"refresh_token": guest.refresh}, "", 200)
	l.req("GET", "/devices/"+guest.id, str(m, "access_token"), nil, "", 200)
	code := l.req("POST", "/devices/"+guest.id+"/access-codes", str(m, "access_token"), M{"scopes": []string{"view"}}, uuid(), 201)
	if code["expires_at"] != stamp(time.Unix(l.now.Load()+60, 0)) {
		t.Fatalf("code overran hard guest lifetime: %v", code)
	}
	l.clock(time.Minute)
	l.req("GET", "/devices/"+guest.id, str(m, "access_token"), nil, "", 401)
	l.req("POST", "/auth/refresh", "", M{"refresh_token": m["refresh_token"]}, "", 401)
	err = l.s.transaction(context.Background(), func(u *unit) {
		if _, ok := deviceBy(u, guest.id); ok {
			t.Error("expired guest device before pruning")
		}
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestGuestHostSignedApprovalAndLogout(t *testing.T) {
	l := newLab(t, NewMemory())
	host, viewer := startTestGuest(l), l.actor("viewer@example.test")
	l.register(host)
	l.register(viewer)
	l.connect(host)
	l.connect(viewer)
	raw, err := os.ReadFile(filepath.Join(protocol, "vectors.json"))
	if err != nil {
		t.Fatal(err)
	}
	vectors := parse(raw)["signaling"].([]any)
	invite := vectors[0].(M)["payload"].(M)
	requested := []string{"view", "audio", "input"}
	invite["scopes"] = requested
	invite["expires_at"] = stamp(time.Unix(l.now.Load()+50, 0))
	delete(invite, "grant_id")
	sid := uuid()
	l.send(host, viewer.id, "session.invite", sid, 1, invite)
	l.expectErr(host, "FORBIDDEN")
	l.send(viewer, host.id, "session.invite", sid, 1, invite)
	l.expectErr(viewer, "FORBIDDEN")
	l.send(host, "server", "heartbeat", "", 0, M{"wake_targets": []string{viewer.id}})
	l.expectErr(host, "FORBIDDEN")
	code := l.req("POST", "/devices/"+host.id+"/access-codes", host.token, M{"scopes": requested}, uuid(), 201)
	l.req("POST", "/access-codes/redeem", host.token, M{"code": code["code"], "viewer_device_id": host.id}, uuid(), 403)
	gr := l.req("POST", "/access-codes/redeem", viewer.token, M{"code": code["code"], "viewer_device_id": viewer.id}, uuid(), 201)
	invite["grant_id"] = gr["grant_id"]
	invite["mode"] = "bridge.gamestream"
	l.send(viewer, host.id, "session.invite", sid, 1, invite)
	l.expectErr(viewer, "FORBIDDEN")
	invite["mode"] = "builtin.rtc"
	invite["scopes"] = []string{"view", "terminal"}
	l.send(viewer, host.id, "session.invite", sid, 1, invite)
	l.expectErr(viewer, "FORBIDDEN")
	invite["scopes"] = requested
	sent := l.forward(viewer, host, "session.invite", sid, 1, invite)
	l.req("GET", "/devices/"+viewer.id, host.token, nil, "", 200)
	l.send(host, "server", "relay.request", sid, 1, M{"reason": "direct_failed"})
	l.expectErr(host, "FORBIDDEN")
	offer := vectors[2].(M)["payload"].(M)
	l.send(viewer, host.id, "rtc.offer", sid, 1, offer)
	l.expectErr(viewer, "CONFLICT")
	accept := M{"mode": "builtin.rtc", "invite_hash": hash(contract.Bytes(sent)), "granted": []string{"view", "seamless"}, "expires_at": stamp(time.Unix(l.now.Load()+900, 0))}
	l.send(host, viewer.id, "session.accept", sid, 1, accept)
	l.expectErr(host, "FORBIDDEN")
	accept["granted"] = []string{"view", "audio"}
	approved := l.forward(host, viewer, "session.accept", sid, 1, accept)
	offer["accept_hash"] = hash(contract.Bytes(approved))
	l.forward(viewer, host, "rtc.offer", sid, 1, offer)
	l.send(host, "server", "relay.request", sid, 1, M{"reason": "direct_failed"})
	l.read(host, "relay.ticket")
	if err := l.s.transaction(context.Background(), func(u *unit) {
		payer := l.s.peers[viewer.id].owner
		if usage(u, "tickets", payer) != 1 || usage(u, "tickets", l.s.peers[host.id].owner) != 0 {
			t.Error("guest relay must use the authenticated Viewer's budget")
		}
		u.put("quota", payer, 1, 0)
	}); err != nil {
		t.Fatal(err)
	}
	l.send(host, "server", "relay.request", sid, 1, M{"reason": "direct_failed"})
	l.expectErr(host, "RATE_LIMITED")
	unusedTicket := l.ticket(host)
	unusedCode := l.req("POST", "/devices/"+host.id+"/access-codes", host.token, M{"scopes": []string{"view"}}, uuid(), 201)
	l.req("DELETE", "/auth/guest", host.token, nil, "", 204)
	l.req("GET", "/devices/"+host.id, host.token, nil, "", 401)
	l.req("POST", "/auth/refresh", "", M{"refresh_token": host.refresh}, "", 401)
	l.req("POST", "/access-codes/redeem", viewer.token, M{"code": unusedCode["code"], "viewer_device_id": viewer.id}, uuid(), 403)
	if _, n := l.dial(unusedTicket); n != 401 {
		t.Fatal("guest ticket survived logout", n)
	}
	if e := l.s.transaction(context.Background(), func(u *unit) {
		if l.s.sessions[sid] != nil || l.s.peers[host.id] != nil {
			t.Error("guest connection survived logout")
		}
	}); e != nil {
		t.Fatal(e)
	}
}
