package control

import (
	"context"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"testing"
	"time"
)

var inviteOnReceipt = regexp.MustCompile(`<code>([A-Z0-9]{6})</code>`)

func issuedRandomInvite(t *testing.T, html string) string {
	t.Helper()
	codes := inviteOnReceipt.FindAllStringSubmatch(html, -1)
	if len(codes) != 1 {
		t.Fatal("expected exactly one six-character invitation on the issuance receipt")
	}
	code := codes[0][1]
	if !strings.ContainsAny(code, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") || !strings.ContainsAny(code, "0123456789") {
		t.Fatal("a randomly issued invitation must mix letters and digits")
	}
	return code
}

func TestRandomRegistrationInviteAlphabet(t *testing.T) {
	for range 128 {
		code, err := randomRegistrationInvite()
		if err != nil {
			t.Fatal(err)
		}
		var letters, digits int
		for _, r := range code {
			switch {
			case 'A' <= r && r <= 'Z':
				letters++
			case '0' <= r && r <= '9':
				digits++
			}
		}
		if len(code) != 6 || letters+digits != 6 || digits == 0 || letters == 0 {
			t.Fatal("random code must contain exactly six ASCII characters, including both letters and digits")
		}
	}
}

func TestAdminDesignatedInvites(t *testing.T) {
	const envCode = "ENV241"
	l := newLabWith(t, NewMemory(), Options{RegistrationMode: "invite", InviteCodes: []string{envCode}, AdminToken: adminSecret})
	a := signedAdmin(l)
	issue := func(code string, status int) string {
		t.Helper()
		return a.post("/admin/invites", url.Values{"code": {code}}, status)
	}
	register := func(code, email string, status int) {
		t.Helper()
		l.req("POST", "/auth/register", "", M{"invite_code": code, "email": email, "password": "fixture-password"}, "", status)
	}

	for _, invalid := range []string{"ABCDE", "ABCDEFG", "ABcD12", "AB-123", "ＡB1234", "12AB C"} {
		page := issue(invalid, http.StatusBadRequest)
		if inviteOnReceipt.MatchString(page) {
			t.Fatal("invalid designated code caused a new invitation to be issued")
		}
	}

	const mixed = "A7B2C9"
	for _, code := range []string{mixed, "ABCDEF", "019284"} {
		page := issue(code, http.StatusOK)
		if !strings.Contains(page, "<code>"+code+"</code>") {
			t.Fatal("receipt did not contain the requested code")
		}
	}
	list, _ := a.visit("/admin?section=registration", nil, nil, http.StatusOK)
	for _, code := range []string{mixed, "ABCDEF", "019284", envCode} {
		if strings.Contains(list, code) {
			t.Fatal("registration list disclosed a full code")
		}
		issue(code, http.StatusBadRequest)
	}

	register(strings.ToLower(mixed), "used@example.test", http.StatusCreated)
	issue(mixed, http.StatusBadRequest)
	register(mixed, "replay@example.test", http.StatusForbidden)

	a.post("/admin/invites/revoke", url.Values{"invite_id": {l.s.mac("registration:ABCDEF")}}, http.StatusSeeOther)
	issue("ABCDEF", http.StatusBadRequest)
	register("abcdef", "revoked@example.test", http.StatusForbidden)

	register(strings.ToLower(envCode), "deployment@example.test", http.StatusCreated)
	issue(envCode, http.StatusBadRequest)
	register(envCode, "env-replay@example.test", http.StatusForbidden)
	register("019284", "leading-zero@example.test", http.StatusCreated)
}

func TestLegacyStoredInviteRemainsCaseSensitiveAndSingleUse(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{RegistrationMode: "invite"})
	// Version 1 stored HMAC-keyed rows with the prefix of a 43-character token.
	const oldCode = "Legacy_" + "Aa1Bb2Cc3Dd4" + "Ee5Ff6Gg7Hh8" + "Ii9Jj0Kk1Ll2"
	if err := l.s.transaction(context.Background(), func(u *unit) {
		until := after(u.now, 24*time.Hour)
		u.put("register_invite", l.s.mac("registration:"+oldCode), invitation{Until: until, Prefix: oldCode[:6]}, until)
	}); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		code, email string
		status      int
	}{
		{strings.ToUpper(oldCode), "wrong-case@example.test", 403},
		{oldCode, "legacy@example.test", 201},
		{oldCode, "used@example.test", 403},
	} {
		l.req("POST", "/auth/register", "", M{"invite_code": tc.code, "email": tc.email, "password": "fixture-password"}, "", tc.status)
	}
}

func TestConcurrentAdminsCannotIssueSameCode(t *testing.T) {
	st := NewMemory()
	opts := Options{RegistrationMode: "invite", AdminToken: adminSecret, Key: random(32)}
	first, second := newLabWith(t, st, opts), newLabWith(t, st, opts)
	admin := signedAdmin(first)
	const code = "RR0823"
	results := make(chan int, 2)
	start := make(chan struct{})
	for _, l := range []*lab{first, second} {
		form := url.Values{"csrf": {admin.csrf}, "code": {code}}
		r, err := http.NewRequest(http.MethodPost, l.h.URL+"/admin/invites", strings.NewReader(form.Encode()))
		if err != nil {
			t.Fatal(err)
		}
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		r.Header.Set("Origin", l.h.URL)
		for _, cookie := range admin.cookies {
			r.AddCookie(cookie)
		}
		go func() {
			<-start
			response, err := l.h.Client().Do(r)
			if err != nil {
				results <- 0
				return
			}
			response.Body.Close()
			results <- response.StatusCode
		}()
	}
	close(start)
	counts := map[int]int{}
	for range 2 {
		counts[<-results]++
	}
	if counts[http.StatusOK] != 1 || counts[http.StatusBadRequest] != 1 {
		t.Fatalf("expected exactly one issuer across both servers, got %v", counts)
	}
	first.req("POST", "/auth/register", "", M{"invite_code": code, "email": "winner@example.test", "password": "fixture-password"}, "", http.StatusCreated)
	second.req("POST", "/auth/register", "", M{"invite_code": code, "email": "replay@example.test", "password": "fixture-password"}, "", http.StatusForbidden)
}
