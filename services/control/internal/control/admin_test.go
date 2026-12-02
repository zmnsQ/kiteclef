package control

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/gorilla/websocket"
)

type adminClient struct {
	l       *lab
	cookies map[string]*http.Cookie
	csrf    string
}

func (a *adminClient) visit(path string, fields url.Values, headers map[string]string, want int) (string, *http.Response) {
	a.l.t.Helper()
	method := "GET"
	if fields != nil {
		method = "POST"
	}
	r, _ := http.NewRequest(method, a.l.h.URL+path, strings.NewReader(fields.Encode()))
	r.Header.Set("Accept", "text/html")
	if fields != nil {
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		r.Header.Set("Origin", a.l.h.URL)
	}
	for k, v := range headers {
		r.Header.Set(k, v)
	}
	for _, c := range a.cookies {
		r.AddCookie(c)
	}
	client := *a.l.h.Client()
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	resp, err := client.Do(r)
	if err != nil {
		a.l.t.Fatal(err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		a.l.t.Fatal(err)
	}
	if resp.StatusCode != want {
		a.l.t.Fatalf("%s: HTTP %d, want %d", path, resp.StatusCode, want)
	}
	for _, c := range resp.Cookies() {
		if c.MaxAge < 0 {
			delete(a.cookies, c.Name)
		} else {
			a.cookies[c.Name] = c
		}
	}
	if m := regexp.MustCompile(`name="csrf" value="([^"]+)"`).FindSubmatch(raw); m != nil {
		a.csrf = string(m[1])
	}
	return string(raw), resp
}
func (a *adminClient) post(path string, fields url.Values, status int) string {
	a.l.t.Helper()
	if fields == nil {
		fields = url.Values{}
	}
	fields.Set("csrf", a.csrf)
	body, _ := a.visit(path, fields, nil, status)
	return body
}

// Isolate the business routes from enrollment. The Chrome test obtains the
// same session and profile through a complete authenticator ceremony.
func signedAdmin(l *lab) *adminClient {
	a := &adminClient{l: l, cookies: map[string]*http.Cookie{}}
	err := l.s.transaction(context.Background(), func(u *unit) {
		p := adminProfile{Initialized: true, Username: "test.operator", Salt: random(16), PasswordHash: random(32), UserID: random(32), Passkeys: []adminPasskey{{Name: "test", Credential: webauthn.Credential{ID: random(16)}}}}
		saveProfile(u, p)
		a.cookies["rd_admin_session"] = &http.Cookie{Name: "rd_admin_session", Value: l.s.issueAdminSession(u)}
	})
	if err != nil {
		l.t.Fatal(err)
	}
	a.visit("/admin", nil, nil, 200)
	return a
}
func TestAdminEnrollmentGateAndRate(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{AdminToken: adminSecret})
	a := &adminClient{l: l, cookies: map[string]*http.Cookie{}}
	body, r := a.visit("/admin", nil, nil, 401)
	if r.Header.Get("WWW-Authenticate") != "" || !strings.Contains(body, "超级管理后台") {
		t.Fatal("browser login challenge")
	}
	f := url.Values{"username": {"admin"}, "password": {adminSecret}}
	a.visit("/admin/login", f, map[string]string{"Origin": "https://elsewhere.invalid"}, 403)
	_, r = a.visit("/admin/login", f, nil, 303)
	if r.Header.Get("Location") != "/admin/setup" || a.cookies["rd_admin_session"] != nil {
		t.Fatal("bootstrap issued full session")
	}
	_, r = a.visit("/admin/settings/registration", url.Values{"mode": {"open"}}, nil, 303)
	if r.Header.Get("Location") != "/admin/setup" {
		t.Fatal("business write allowed")
	}
	a.visit("/admin/setup", nil, nil, 200)
	a.post("/admin/setup/credentials", url.Values{"username": {"ADMIN"}, "password": {"Changed-password!234"}}, 400)
	a.post("/admin/setup/credentials", url.Values{"username": {"owner01"}, "password": {adminSecret}}, 400)
	a.post("/admin/setup/credentials", url.Values{"username": {"owner01"}, "password": {"Changed-password!234"}}, 303)
	page, _ := a.visit("/admin/setup", nil, nil, 200)
	if !strings.Contains(page, "<svg") || !strings.Contains(page, "manual-secret") {
		t.Fatal("missing offline enrollment")
	}
	l.clock(11 * time.Minute)
	_, r = a.visit("/admin/setup", nil, nil, 303)
	if r.Header.Get("Location") != "/admin/login" {
		t.Fatal("expired flow valid")
	}
	for range adminAttempts {
		a.visit("/admin/login", url.Values{"username": {"admin"}, "password": {"wrong"}}, nil, 401)
	}
	a.visit("/admin/login", f, map[string]string{"X-Real-IP": "192.0.2.9"}, 429)
	l.clock(11 * time.Minute)
	a.visit("/admin/login", f, nil, 303)
}
func TestAdminFactorReplayAndSessionLifetime(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{AdminToken: adminSecret})
	secret := []byte("12345678901234567890")
	if otpAt(secret, 1) != "287082" {
		t.Fatal("RFC 6238 SHA-1 truncation")
	}
	p := adminProfile{TOTPSecret: l.s.seal(secret)}
	now := time.Unix(59, 0)
	c := otpAt(secret, 1)
	if !l.s.verifyFactor(&p, c, now, false) || l.s.verifyFactor(&p, c, now, false) {
		t.Fatal("TOTP replay")
	}
	codes := l.s.newRecovery(&p)
	if len(codes) != 8 || len(p.RecoveryHashes) != 8 || p.RecoveryHashes[0] == codes[0] || !l.s.verifyFactor(&p, codes[0], now, true) || l.s.verifyFactor(&p, codes[0], now, true) {
		t.Fatal("single-use recovery")
	}
	a := signedAdmin(l)
	basic := &adminClient{l: l, cookies: map[string]*http.Cookie{}}
	basic.visit("/admin", nil, map[string]string{"Accept": "*/*", "Authorization": "Basic " + basicHeader(adminSecret)}, 401)
	basic.visit("/admin/login", url.Values{"username": {"admin"}, "password": {adminSecret}}, nil, 401)
	a.visit("/admin/settings/registration", url.Values{"csrf": {"bad"}, "mode": {"open"}}, nil, 403)
	a.visit("/admin/settings/registration", url.Values{"csrf": {a.csrf}, "mode": {"open"}}, map[string]string{"Origin": "http://" + strings.TrimPrefix(l.h.URL, "https://")}, 403)
	original := a.cookies["rd_admin_session"].Value
	tampered := &adminClient{l: l, cookies: map[string]*http.Cookie{"session": {Name: "rd_admin_session", Value: original + "x"}}}
	tampered.visit("/admin", nil, nil, 401)
	a.post("/admin/logout", nil, 303)
	a.cookies["rd_admin_session"] = &http.Cookie{Name: "rd_admin_session", Value: original}
	a.visit("/admin", nil, nil, 401)
	a = signedAdmin(l)
	l.clock(adminSessionTTL)
	a.visit("/admin", nil, nil, 401)
}

func basicHeader(pass string) string {
	r, _ := http.NewRequest("GET", "/", nil)
	r.SetBasicAuth("admin", pass)
	return strings.TrimPrefix(r.Header.Get("Authorization"), "Basic ")
}
func TestAdminPoliciesInvitationsAndAudit(t *testing.T) {
	store := NewMemory()
	opts := Options{AdminToken: adminSecret, RegistrationMode: "closed", Key: random(32), InviteCodes: []string{"deployment-invitation"}}
	l := newLabWith(t, store, opts)
	a := signedAdmin(l)
	a.post("/admin/settings/registration", url.Values{"mode": {"invalid"}}, 400)
	a.post("/admin/settings/registration", url.Values{"mode": {"invite"}}, 303)
	if l.req("GET", "/instance", "", nil, "", 200)["registration_mode"] != "invite" {
		t.Fatal("registration mode")
	}
	other := newLabWith(t, store, opts)
	if other.req("GET", "/instance", "", nil, "", 200)["registration_mode"] != "invite" {
		t.Fatal("persisted registration mode")
	}
	for _, x := range []struct {
		value string
		ttl   time.Duration
	}{{"24h", 24 * time.Hour}, {"7d", 7 * 24 * time.Hour}, {"30d", 30 * 24 * time.Hour}} {
		body := a.post("/admin/invites", url.Values{"duration": {x.value}, "note": {"QA <team>"}}, 200)
		code := issuedRandomInvite(t, body)
		id := l.s.mac("registration:" + code)
		if e := l.s.transaction(context.Background(), func(u *unit) {
			inv, ok := l.s.liveInvites(u)[id]
			if !ok || inv.Until != after(u.now, x.ttl) || inv.Note != "QA <team>" {
				t.Fatal("invite data")
			}
		}); e != nil {
			t.Fatal(e)
		}
		body, _ = a.visit("/admin?section=registration", nil, nil, 200)
		if strings.Contains(body, code) || !strings.Contains(body, "QA &lt;team&gt;") {
			t.Fatal("invitation disclosure")
		}
		a.post("/admin/invites/revoke", url.Values{"invite_id": {id}}, 303)
		l.req("POST", "/auth/register", "", M{"email": "unused@example.test", "password": "fixture-password", "invite_code": code}, "", 403)
	}
	a.post("/admin/invites/revoke", url.Values{"invite_id": {l.s.mac("registration:deployment-invitation")}}, 303)
	other.req("POST", "/auth/register", "", M{"email": "unused@example.test", "password": "fixture-password", "invite_code": "deployment-invitation"}, "", 403)
	a.post("/admin/settings/registration", url.Values{"mode": {"open"}}, 303)
	l.req("POST", "/auth/register", "", M{"email": "joined@example.test", "password": "fixture-password"}, "", 201)
	a.post("/admin/settings/registration", url.Values{"mode": {"closed"}}, 303)
	l.req("POST", "/auth/register", "", M{"email": "closed@example.test", "password": "fixture-password"}, "", 403)
	page, _ := a.visit("/admin?section=audit", nil, nil, 200)
	for _, kind := range []string{"registration.update", "invite.create", "invite.revoke"} {
		if !strings.Contains(page, kind) {
			t.Fatal("audit", kind)
		}
	}
}

func TestAdminAccountAndDeviceRevocation(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{AdminToken: adminSecret})
	a := signedAdmin(l)
	email := "ops@example.test"
	pass := "fixture-password"
	form := url.Values{"email": {strings.ToUpper(email)}, "password": {pass}, "limit": {"32"}}
	a.post("/admin/accounts/create", url.Values{"email": {email}, "password": {"short"}}, 400)
	a.post("/admin/accounts/create", form, 303)
	a.post("/admin/accounts/create", form, 400)
	ep := l.actor(email)
	l.register(ep)
	l.connect(ep)
	ticket := l.ticket(ep)
	auth := func(p string, status int) M {
		return l.req("POST", "/auth/login", "", M{"email": email, "password": p}, "", status)
	}
	id := str(auth(pass, 200), "account_id")
	action := url.Values{"account_id": {id}, "status": {"disabled"}}
	a.post("/admin/accounts/status", action, 303)
	expectAdminClose(t, ep, "")
	auth(pass, 401)
	l.req("POST", "/auth/refresh", "", M{"refresh_token": ep.refresh}, "", 401)
	l.req("GET", "/me/config", ep.token, nil, "", 401)
	if _, status := l.dial(ticket); status != 401 {
		t.Fatal("preissued socket ticket accepted")
	}
	action.Set("status", "enabled")
	a.post("/admin/accounts/status", action, 303)
	login := auth(pass, 200)
	l.req("GET", "/me/config", ep.token, nil, "", 401)
	a.post("/admin/accounts/revoke-sessions", action, 303)
	l.req("GET", "/devices", str(login, "access_token"), nil, "", 401)
	login = auth(pass, 200)
	action.Set("password", "another-fixture-password")
	a.post("/admin/accounts/password", action, 303)
	auth(pass, 401)
	l.req("POST", "/auth/refresh", "", M{"refresh_token": login["refresh_token"]}, "", 401)
	ep.token = str(auth(action.Get("password"), 200), "access_token")
	l.connect(ep)
	d := url.Values{"device_id": {ep.id}}
	a.post("/admin/devices/disconnect", d, 303)
	expectAdminClose(t, ep, "")
	l.connect(ep)
	ticket = l.ticket(ep)
	a.post("/admin/devices/revoke", d, 303)
	expectAdminClose(t, ep, "")
	if _, status := l.dial(ticket); status != 401 {
		t.Fatal("revoked device reconnected")
	}
	page, _ := a.visit("/admin?section=devices", nil, nil, 200)
	if !strings.Contains(page, "已吊销") || !strings.Contains(page, email) {
		t.Fatal("device status")
	}
	page, _ = a.visit("/admin?section=audit", nil, nil, 200)
	for _, kind := range []string{"account.create", "account.disable", "account.enable", "account.password_reset", "account.sessions_revoke", "device.disconnect", "device.revoke"} {
		if !strings.Contains(page, kind) {
			t.Fatal("audit", kind)
		}
	}
}
func expectAdminClose(t *testing.T, p *endpoint, reason string) {
	t.Helper()
	p.c.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		_, _, err := p.c.ReadMessage()
		if err == nil {
			continue
		}
		ce, ok := err.(*websocket.CloseError)
		if !ok || ce.Code != 1008 || ce.Text != reason {
			t.Fatalf("expected policy close %q, got %v", reason, err)
		}
		return
	}
}

func TestAdminTerminatesBothSignalingLinks(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{AdminToken: adminSecret})
	admin := signedAdmin(l)
	a, b := l.actor("pair@example.test"), l.actor("pair@example.test")
	l.register(a)
	l.register(b)
	l.connect(a)
	l.connect(b)
	sid := uuid()
	formats := []M{{"width": 1280, "height": 720, "fps": 30, "codec": "h264", "chroma": "420", "depth": 8, "hdr": false}}
	l.forward(a, b, "session.invite", sid, 1, M{"mode": "builtin.rtc", "scopes": []string{"view"}, "formats": formats, "expires_at": stamp(time.Unix(l.now.Load()+55, 0))})
	admin.post("/admin/sessions/terminate", url.Values{"session_id": {sid}}, 303)
	expectAdminClose(t, a, "session.close "+sid)
	expectAdminClose(t, b, "session.close "+sid)
	page, _ := admin.visit("/admin?section=devices", nil, nil, 200)
	if strings.Contains(page, sid) {
		t.Fatal("closed session still listed")
	}
	admin.post("/admin/sessions/terminate", url.Values{"session_id": {sid}}, 400)
}

func TestAdminPasskeyGuardsAndChallengeConsumption(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{AdminToken: adminSecret})
	a := signedAdmin(l)
	post := func(kind, body, origin, proof string, want int) M {
		r := httptest.NewRequest("POST", "https://admin.example.test/admin/security/passkey/"+kind, strings.NewReader(body))
		for _, c := range a.cookies {
			r.AddCookie(c)
		}
		r.Header.Set("Origin", origin)
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("X-CSRF-Token", proof)
		w := httptest.NewRecorder()
		l.s.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("passkey %s got %d want %d", kind, w.Code, want)
		}
		var data M
		if err := json.Unmarshal(w.Body.Bytes(), &data); err != nil {
			t.Fatal(err)
		}
		return data
	}
	const origin = "https://admin.example.test"
	post("options", "{}", "https://other.example.test", a.csrf, 403)
	post("options", "{}", origin, "mismatch", 403)
	post("finish", "{}", origin, a.csrf, 403)
	opts := post("options", "{}", origin, a.csrf, 200)["publicKey"].(M)
	sel := opts["authenticatorSelection"].(M)
	if opts["rp"].(M)["id"] != "admin.example.test" || sel["residentKey"] != "preferred" || sel["userVerification"] != "required" || len(opts["pubKeyCredParams"].([]any)) != 2 {
		t.Fatal("incorrect enrollment options")
	}
	var key string
	if err := l.s.transaction(context.Background(), func(u *unit) {
		keys := u.keys("admin_ceremony")
		if len(keys) != 1 {
			t.Fatal("missing challenge")
		}
		key = keys[0]
	}); err != nil {
		t.Fatal(err)
	}
	post("finish", "{}", origin, a.csrf, 403)
	if err := l.s.transaction(context.Background(), func(u *unit) {
		var c adminCeremony
		if u.get("admin_ceremony", key, &c) {
			t.Fatal("used challenge remained active")
		}
	}); err != nil {
		t.Fatal(err)
	}
	newOpts := post("options", "{}", origin, a.csrf, 200)["publicKey"].(M)
	if opts["challenge"] == newOpts["challenge"] {
		t.Fatal("challenge reuse")
	}
	l.clock(4 * time.Minute)
	post("finish", "{}", origin, a.csrf, 403)
	var id string
	if err := l.s.transaction(context.Background(), func(u *unit) { id = readProfile(u).Passkeys[0].ID() }); err != nil {
		t.Fatal(err)
	}
	a.post("/admin/security/passkeys/remove", url.Values{"credential_id": {id}}, 400)
	body := a.post("/admin/security/recovery", nil, 200)
	if !strings.Contains(body, "剩余 8 枚") {
		t.Fatal("recovery count did not refresh")
	}
	page, _ := a.visit("/admin?section=security", nil, nil, 200)
	if strings.Contains(page, "class=\"codes\"") {
		t.Fatal("recovery codes displayed twice")
	}
}
