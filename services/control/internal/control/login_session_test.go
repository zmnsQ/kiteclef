package control

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"io"
	"maps"
	"net/http"
	"net/url"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestPersistentAccountSessions(t *testing.T) {
	t.Run("memory", func(t *testing.T) { st := NewMemory(); exerciseAccountSessions(t, st, st) })
	t.Run("postgres", func(t *testing.T) {
		dsn := os.Getenv("CONTROL_TEST_DATABASE_URL")
		if dsn == "" {
			t.Skip("requires disposable PostgreSQL")
		}
		// This test advances its clock by more than a month and prunes records.
		// Give both server instances the same private schema for this run.
		db, err := sql.Open("pgx", dsn)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { db.Close() })
		schema := "kc_session_" + strings.ReplaceAll(uuid(), "-", "")
		if _, err = db.ExecContext(t.Context(), "CREATE SCHEMA "+schema); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			if _, err := db.Exec("DROP SCHEMA " + schema + " CASCADE"); err != nil {
				t.Error(err)
			}
		})
		cfg, err := pgx.ParseConfig(dsn)
		if err != nil {
			t.Fatal(err)
		}
		cfg.RuntimeParams["search_path"] = schema
		dsn = stdlib.RegisterConnConfig(cfg)
		t.Cleanup(func() { stdlib.UnregisterConnConfig(dsn) })
		a, err := OpenPostgres(t.Context(), dsn)
		if err != nil {
			t.Fatal(err)
		}
		b, err := OpenPostgres(t.Context(), dsn)
		if err != nil {
			a.Close()
			t.Fatal(err)
		}
		exerciseAccountSessions(t, a, b)
	})
}

func exerciseAccountSessions(t *testing.T, first, second Store) {
	inbox := &codeInbox{sent: map[string]string{}}
	opts := Options{RegistrationMode: "open", LoginEmailSender: inbox, Key: random(32)}
	l := newLabWith(t, first, opts)
	other := newLabWith(t, second, opts)
	other.now.Store(l.now.Load())
	advance := func(d time.Duration) { l.clock(d); other.now.Store(l.now.Load()) }
	email := uuid() + "@example.test"
	form := M{"email": email, "password": "password-for-local-test"}
	account := l.req("POST", "/auth/register", "", form, "", 201)
	if str(account, "account_id") == "" || str(account, "token") != str(account, "access_token") || str(account["user"].(M), "email") != email {
		t.Fatal("registration token shape")
	}
	id := str(account, "account_id")
	post := func(path string, data M, status int) M { return other.req("POST", "/auth/"+path, "", data, "", status) }
	challenge := func() string {
		ch := post("login", form, 202)
		if ch["masked_email"] == email || ch["mfa_required"] != true || str(ch, "refresh_token") != "" {
			t.Fatal("challenge disclosed login credentials")
		}
		return str(ch, "challenge_id")
	}
	verify := func(ch, code string, remember bool, status int) M {
		return post("login/verify", M{"challenge_id": ch, "email_code": code, "remember_device": remember, "device_name": "测试设备"}, status)
	}
	ch := challenge()
	post("login", M{"email": email, "password": "incorrect"}, 401)
	limited := post("login/email-code", M{"challenge_id": ch}, 429)
	if integer(limited, "retry_after") != 60 {
		t.Fatal("missing cooldown")
	}
	advance(time.Minute)
	post("login/email-code", M{"challenge_id": ch}, 202)
	wrong := "000000"
	if wrong == inbox.sent[email] {
		wrong = "123456"
	}
	for range 5 {
		verify(ch, wrong, true, 401)
	}
	denied := post("login", form, 429)
	if err := l.s.wire.Schemas["LoginCodeRateLimit"].Validate(denied); err != nil {
		t.Fatal(err)
	}
	verify(ch, inbox.sent[email], true, 401)
	advance(time.Minute)
	ch = challenge()
	advance(10 * time.Minute)
	verify(ch, inbox.sent[email], true, 401)
	ch = challenge()
	login := verify(ch, inbox.sent[email], true, 200)
	verify(ch, inbox.sent[email], true, 401)
	trust := str(login, "trust_token")
	if len(trust) != 43 {
		t.Fatal("missing trust token")
	}
	read := func(access string) []any {
		return l.req("GET", "/auth/trusted-devices", access, nil, "", 200)["devices"].([]any)
	}
	trusts := read(str(login, "token"))
	if len(trusts) != 1 || trusts[0].(M)["current"] != true || trusts[0].(M)["name"] != "测试设备" {
		t.Fatal("trust listing")
	}
	tid := str(trusts[0].(M), "id")
	if err := l.s.transaction(t.Context(), func(u *unit) {
		for _, record := range [][2]string{{"refresh", keyHash(str(login, "refresh_token"))}, {"trusted_login_devices", tid}, {"login_trust_digest", keyHash(trust)}} {
			v, err := u.r.Get(record[0], record[1])
			if err != nil || len(v) == 0 || bytes.Contains(v, []byte(trust)) || bytes.Contains(v, []byte(str(login, "refresh_token"))) {
				t.Error("credential not stored by digest")
			}
		}
	}); err != nil {
		t.Fatal(err)
	}
	trustedLogin := func(status int) M {
		return post("login", M{"email": email, "password": form["password"], "trust_token": trust}, status)
	}
	direct := trustedLogin(200)
	if str(direct, "trust_token") != "" {
		t.Fatal("unexpected new device")
	}
	secondAcct := l.req("POST", "/auth/register", "", M{"email": uuid() + "@example.test", "password": "password-for-local-test"}, "", 201)
	l.req("DELETE", "/auth/trusted-devices/"+tid, str(secondAcct, "token"), nil, "", 404)
	old := str(login, "refresh_token")
	advance(29 * 24 * time.Hour)
	rotated := post("refresh", M{"refresh_token": old}, 200)
	expiry, _ := time.Parse(time.RFC3339, str(rotated, "refresh_expires_at"))
	if expiry.Unix() != l.now.Load()+int64(sessionTTL.Seconds()) {
		t.Fatal("refresh TTL did not slide")
	}
	// After cleanup, an old spent credential must still revoke a sliding family.
	keep := post("refresh", M{"refresh_token": direct["refresh_token"]}, 200)
	advance(2 * 24 * time.Hour)
	if err := l.s.transaction(t.Context(), func(u *unit) { u.err = u.r.Prune(u.now.Unix()) }); err != nil {
		t.Fatal(err)
	}
	post("refresh", M{"refresh_token": account["refresh_token"]}, 401)
	post("refresh", M{"refresh_token": old}, 401)
	post("refresh", M{"refresh_token": rotated["refresh_token"]}, 401)
	l.req("GET", "/auth/trusted-devices", str(rotated, "token"), nil, "", 401)
	survivor := post("refresh", M{"refresh_token": keep["refresh_token"]}, 200)
	advance(2 * 24 * time.Hour)
	survivor = post("refresh", M{"refresh_token": survivor["refresh_token"]}, 200)
	if len(read(str(survivor, "token"))) != 0 {
		t.Fatal("expired trusted device")
	}
	ch = str(trustedLogin(202), "challenge_id")
	login = verify(ch, inbox.sent[email], true, 200)
	trust = str(login, "trust_token")
	tid = str(read(str(login, "token"))[0].(M), "id")
	l.req("DELETE", "/auth/trusted-devices/"+tid, str(login, "token"), nil, "", 204)
	ch = str(trustedLogin(202), "challenge_id")
	login = verify(ch, inbox.sent[email], false, 200)
	if login["trust_token"] != nil {
		t.Fatal("remember false created trust")
	}
	for _, action := range []string{"revoke-sessions", "password", "status"} {
		ch = challenge()
		login = verify(ch, inbox.sent[email], true, 200)
		trust = str(login, "trust_token")
		// Exercise the same admin mutations as the form handler; the request,
		// CSRF and superadmin authentication are independently tested by admin_test.
		salt := random(16)
		digest := derive(str(form, "password"), salt)
		req := &http.Request{URL: &url.URL{Path: "/admin/accounts/" + action}, PostForm: url.Values{"account_id": {id}, "status": {"disabled"}}}
		if err := l.s.transaction(t.Context(), func(u *unit) {
			if msg := l.s.adminWrite(u, req, salt, digest, &adminOverview{}); msg != "" {
				t.Error(msg)
			}
		}); err != nil {
			t.Fatal(err)
		}
		post("refresh", M{"refresh_token": login["refresh_token"]}, 401)
		l.req("GET", "/auth/trusted-devices", str(login, "token"), nil, "", 401)
		if action == "status" {
			trustedLogin(401)
		} else {
			trustedLogin(202)
			advance(time.Minute)
		}
	}
}

func TestSessionCookies(t *testing.T) {
	mail := &codeInbox{sent: map[string]string{}}
	l := newLabWith(t, NewMemory(), Options{LoginEmailSender: mail, RegistrationMode: "open"})
	form := M{"email": "cookie@example.test", "password": "local-testing-password"}
	request := func(path string, body any, origin, guard string, cookies []*http.Cookie, want int) (M, map[string]*http.Cookie) {
		t.Helper()
		var buf bytes.Buffer
		if body != nil {
			json.NewEncoder(&buf).Encode(body)
		}
		r, _ := http.NewRequest("POST", l.h.URL+"/v1/auth/"+path, &buf)
		r.Header.Set("Content-Type", "application/json")
		if origin != "" {
			r.Header.Set("Origin", origin)
		}
		if guard != "" {
			r.Header.Set("X-Kiteclef-Auth", guard)
		}
		for _, c := range cookies {
			r.AddCookie(c)
		}
		resp, err := l.h.Client().Do(r)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		data, _ := io.ReadAll(resp.Body)
		if resp.StatusCode != want {
			t.Fatalf("%s got %d want %d", path, resp.StatusCode, want)
		}
		out := map[string]*http.Cookie{}
		for _, c := range resp.Cookies() {
			if c.Path != "/" || !c.Secure || !c.HttpOnly || c.SameSite != http.SameSiteStrictMode || c.MaxAge != 2592000 && c.MaxAge != -1 {
				t.Fatal("cookie attributes", c.Name)
			}
			out[c.Name] = c
		}
		return parse(data), out
	}
	body, c := request("register", form, "", "", nil, 201)
	if c["kc_refresh"].Value != body["refresh_token"] {
		t.Fatal("missing registration cookie")
	}
	cookies := []*http.Cookie{c["kc_refresh"]}
	request("refresh", nil, "", "", cookies, 403)
	request("refresh", nil, "", "1", cookies, 403)
	request("refresh", M{}, "https://other.test", "1", cookies, 403)
	refreshed, c := request("refresh", nil, l.h.URL, "1", cookies, 200)
	if c["kc_refresh"].Value != refreshed["refresh_token"] {
		t.Fatal("rotation cookie")
	}
	_, cleared := request("refresh", M{"refresh_token": "invalid"}, "", "", nil, 401)
	if cleared["kc_refresh"].MaxAge != -1 {
		t.Fatal("401 must clear cookie")
	}
	login, _ := request("login", form, l.h.URL, "1", nil, 202)
	body, c = request("login/verify", M{"challenge_id": login["challenge_id"], "email_code": mail.sent["cookie@example.test"], "remember_device": true}, l.h.URL, "1", nil, 200)
	trust := c["kc_device_trust"]
	if trust.Value != body["trust_token"] {
		t.Fatal("trust cookie")
	}
	cookies = []*http.Cookie{c["kc_refresh"], trust}
	request("logout", nil, "", "", cookies, 403)
	_, cleared = request("logout", nil, l.h.URL, "1", cookies, 204)
	if cleared["kc_refresh"].MaxAge != -1 || cleared["kc_device_trust"] != nil {
		t.Fatal("logout cookie policy")
	}
	request("refresh", nil, l.h.URL, "1", cookies, 401)
	_, c = request("login", form, l.h.URL, "1", []*http.Cookie{trust}, 200)
	_, cleared = request("logout", M{"forget_device": true}, l.h.URL, "1", []*http.Cookie{c["kc_refresh"], trust}, 204)
	if cleared["kc_device_trust"].MaxAge != -1 {
		t.Fatal("forget must clear trust cookie")
	}
	request("login", form, l.h.URL, "1", []*http.Cookie{trust}, 202)
}

func TestLoginEmailVerificationAtomicUse(t *testing.T) {
	mail := &codeInbox{sent: map[string]string{}}
	l := newLabWith(t, NewMemory(), Options{LoginEmailSender: mail})
	email := "atomic@example.test"
	pass := "test-atomic-password"
	if _, err := l.s.Seed(context.Background(), email, pass); err != nil {
		t.Fatal(err)
	}
	ch := l.req("POST", "/auth/login", "", M{"email": email, "password": pass}, "", 202)
	b, _ := json.Marshal(M{"challenge_id": ch["challenge_id"], "email_code": mail.sent[email], "remember_device": true})
	result := make(chan int, 2)
	for range 2 {
		go func() {
			r, e := l.h.Client().Post(l.h.URL+"/v1/auth/login/verify", "application/json", strings.NewReader(string(b)))
			if e != nil {
				result <- 0
				return
			}
			defer r.Body.Close()
			result <- r.StatusCode
		}()
	}
	a, bstatus := <-result, <-result
	if !(a == 200 && bstatus == 401 || a == 401 && bstatus == 200) {
		t.Fatal("duplicate exchange", a, bstatus)
	}
}

func TestInstanceLegacyDartRepresentation(t *testing.T) {
	downloads := M{}
	for _, key := range []string{"macos_arm64", "windows_x64", "windows_arm64", "android_arm64", "android_universal"} {
		downloads[key] = "https://example.test/download/" + key
	}
	release := M{"version": "0.2.3", "tag": "v0.2.3", "release_url": "https://example.test/releases/v0.2.3", "notes": "update", "downloads": downloads}
	android := maps.Clone(release)
	android["version"], android["tag"] = "0.2.5", "v0.2.5"
	l := newLabWith(t, NewMemory(), Options{LatestRelease: release, LatestAndroidRelease: android, LoginEmailSender: &codeInbox{}})
	standard := l.req("GET", "/instance", "", nil, "", 200)
	if integer(standard, "max_invite_ttl_seconds") != 300 || standard["latest_release"] == nil || standard["login_email_2fa"] != true {
		t.Fatal("missing standard instance fields")
	}
	for _, test := range []struct {
		name, userAgent, query string
		legacy                 bool
	}{
		{"default Dart mobile", "Dart/3.14 (dart:io)", "", true},
		{"earlier Dart SDK", "Dart/3.12 (dart:io)", "", true},
		{"explicit platform", "Dart/3.14 (dart:io)", "?platform=android", false},
		{"desktop updater", "Kiteclef-Desktop/0.2.2", "", false},
		{"native node", "", "", false},
		{"explicit Windows", "Dart/3.14 (dart:io)", "?platform=windows", false},
		{"explicit empty platform", "Dart/3.14 (dart:io)", "?platform=", false},
		{"custom Dart product", "Dart/3.14 (dart:io) MyApp", "", false},
	} {
		t.Run(test.name, func(t *testing.T) {
			req, err := http.NewRequest("GET", l.h.URL+"/v1/instance"+test.query, nil)
			if err != nil {
				t.Fatal(err)
			}
			req.Header.Set("User-Agent", test.userAgent)
			req.Header.Set("Accept", "application/json")
			res, err := l.h.Client().Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer res.Body.Close()
			var body M
			if err := json.NewDecoder(res.Body).Decode(&body); err != nil {
				t.Fatal(err)
			}
			if res.StatusCode != http.StatusOK || res.Header.Get("Vary") != "User-Agent" {
				t.Fatalf("status %d, Vary %q", res.StatusCode, res.Header.Get("Vary"))
			}
			want := maps.Clone(standard)
			if test.legacy {
				delete(want, "max_invite_ttl_seconds")
			}
			if test.legacy || test.query == "?platform=android" {
				want["latest_release"] = android
			}
			if !reflect.DeepEqual(body, want) {
				t.Fatalf("got %v, want %v", body, want)
			}
		})
	}
}

func TestInstanceLoginAndRelease(t *testing.T) {
	l := newLab(t, NewMemory())
	instance := l.req("GET", "/instance", "", nil, "", 200)
	if integer(instance, "max_invite_ttl_seconds") != 300 {
		t.Fatal("unexpected advertised invitation lifetime")
	}
	if instance["login_email_2fa"] != nil || instance["latest_release"] != nil {
		t.Fatal("legacy defaults")
	}
	downloads := M{}
	for _, platform := range []string{"macos_arm64", "windows_x64", "windows_arm64", "android_arm64", "android_universal"} {
		downloads[platform] = "https://example.test/releases/" + platform
	}
	release := M{"version": "1.0.0", "tag": "v1.0.0", "notes": "测试发行说明", "release_url": "https://example.test/releases/v1.0.0", "downloads": downloads}
	opts := Options{LatestRelease: release, LoginEmailSender: &codeInbox{sent: map[string]string{}}}
	l = newLabWith(t, NewMemory(), opts)
	instance = l.req("GET", "/instance", "", nil, "", 200)
	if instance["login_email_2fa"] != true || instance["registration_email_verification"] != nil || instance["latest_release"].(M)["notes"] != "测试发行说明" {
		t.Fatal("instance metadata")
	}
	if got := l.req("GET", "/instance?platform=macos", "", nil, "", 200)["latest_release"].(M)["version"]; got != "1.0.0" {
		t.Fatal("missing macOS release should use default", got)
	}
	macRelease := M{"version": "1.0.1", "tag": "v1.0.1", "notes": "macOS", "release_url": "https://example.test/releases/v1.0.1", "downloads": downloads}
	opts.LatestMacOSRelease = macRelease
	l = newLabWith(t, NewMemory(), opts)
	for path, want := range map[string]string{"/instance?platform=macos": "1.0.1", "/instance": "1.0.0", "/instance?platform=windows": "1.0.0", "/instance?platform=android": "1.0.0"} {
		if got := l.req("GET", path, "", nil, "", 200)["latest_release"].(M)["version"]; got != want {
			t.Errorf("%s: got %v, want %s", path, got, want)
		}
	}
	l.req("GET", "/instance?platform=macos&platform=windows", "", nil, "", 400)
	invalid := M{"version": "1.0.0", "tag": "v1.0.0", "notes": "", "release_url": "file:///tmp/release", "downloads": downloads}
	if bad, e := New(NewMemory(), Options{LatestRelease: invalid}); e == nil {
		bad.Close()
		t.Fatal("accepted a non-HTTPS release URL")
	}
	if bad, e := New(NewMemory(), Options{LatestMacOSRelease: invalid}); e == nil {
		bad.Close()
		t.Fatal("accepted a non-HTTPS macOS release URL")
	}
}
