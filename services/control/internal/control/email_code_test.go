package control

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

const emailPath = "/auth/register/email-code"

type codeInbox struct {
	mu     sync.Mutex
	sent   map[string]string
	reject bool
}

func (m *codeInbox) SendCode(_ context.Context, email, code string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.reject {
		return errors.New("SMTP error with private contents")
	}
	m.sent[email] = code
	return nil
}
func newCodeLab(t *testing.T, mode string) (*lab, *codeInbox) {
	m := &codeInbox{sent: map[string]string{}}
	return newLabWith(t, NewMemory(), Options{RegistrationMode: mode, EmailSender: m, InviteCodes: []string{"private-invite"}}), m
}

func TestEmailVerificationPolicyAndFailures(t *testing.T) {
	l, m := newCodeLab(t, "invite")
	const email = "fresh@example.test"
	issue := M{"email": email, "invite_code": "private-invite"}
	form := M{"email": email, "password": "long-demo-password", "invite_code": "private-invite"}
	post := func(path string, body M, status int) M { return l.req("POST", path, "", body, "", status) }
	if got := l.req("GET", "/instance", "", nil, "", 200)["registration_email_verification"]; got != true {
		t.Fatal("instance policy", got)
	}
	post(emailPath, M{"email": email}, 403)
	post(emailPath, M{"email": email, "invite_code": "invalid"}, 403)
	post("/auth/register", form, 403)
	state := post(emailPath, issue, 202)
	if integer(state, "expires_in") != 600 || integer(state, "retry_after") != 60 {
		t.Fatal(state)
	}
	post(emailPath, issue, 429)
	correct := m.sent[email]
	if len(correct) != 6 {
		t.Fatal("no six-digit message")
	}
	_ = l.s.transaction(context.Background(), func(u *unit) {
		raw, err := u.r.Get("email_code", l.s.mac("registration-mailbox:"+email))
		if err != nil || len(raw) == 0 || bytes.Contains(raw, []byte(`"`+correct+`"`)) || bytes.Contains(raw, []byte(email)) {
			t.Error("private email/code retention")
		}
	})
	bad := "000000"
	if correct == bad {
		bad = "111111"
	}
	form["email_code"] = bad
	for range 5 {
		post("/auth/register", form, 403)
	}
	form["email_code"] = correct
	post("/auth/register", form, 403)
	l.clock(time.Minute)
	post(emailPath, issue, 202)
	form["email_code"] = m.sent[email]
	l.clock(10 * time.Minute)
	post("/auth/register", form, 403)
	// Neither invalid codes nor expired ones consume the invitation.
	post(emailPath, issue, 202)
	form["email_code"] = m.sent[email]
	form["invite_code"] = "bad"
	post("/auth/register", form, 403)
	form["invite_code"] = "private-invite"
	post("/auth/register", form, 201)
	post("/auth/register", form, 403)
	post(emailPath, M{"email": "different@example.test", "invite_code": "private-invite"}, 403)

	closed, _ := newCodeLab(t, "closed")
	closed.req("POST", emailPath, "", M{"email": email}, "", 403)
	off := newLabWith(t, NewMemory(), Options{RegistrationMode: "open"})
	if _, present := off.req("GET", "/instance", "", nil, "", 200)["registration_email_verification"]; present {
		t.Fatal("disabled deployment should preserve legacy instance shape")
	}
	off.req("POST", emailPath, "", M{"email": email}, "", 403)
	off.req("POST", "/auth/register", "", M{"email": email, "password": "long-demo-password"}, "", 201)
}

func TestEmailCodeSMTPFailureAndResend(t *testing.T) {
	l, m := newCodeLab(t, "open")
	email := "retry@example.test"
	body := M{"email": email}
	m.reject = true
	got := l.req("POST", emailPath, "", body, "", 503)
	if strings.Contains(fmt.Sprint(got), "SMTP") {
		t.Fatal("SMTP detail leaked")
	}
	m.reject = false
	l.req("POST", emailPath, "", body, "", 202)
	previous := m.sent[email]
	l.clock(time.Minute)
	m.reject = true
	l.req("POST", emailPath, "", body, "", 503)
	l.req("POST", "/auth/register", "", M{"email": email, "password": "secure-fixture-password", "email_code": previous}, "", 201)
	m.reject = false
	// An existing and an unregistered inbox receive the same 202 and the same
	// mail template; account existence is disclosed only after proof of control.
	existing := l.req("POST", emailPath, "", body, "", 202)
	fresh := l.req("POST", emailPath, "", M{"email": "new@example.test"}, "", 202)
	if integer(fresh, "expires_in") != integer(existing, "expires_in") || len(m.sent[email]) != 6 {
		t.Fatal("observable email existence")
	}
	l.req("POST", "/auth/register", "", M{"email": email, "password": "fixture-password", "email_code": m.sent[email]}, "", 409)
}

func TestEmailRateLimits(t *testing.T) {
	l, _ := newCodeLab(t, "open")
	for i := 0; i < 12; i++ {
		l.req("POST", emailPath, "", M{"email": fmt.Sprintf("r%d@example.test", i)}, "", 202)
	}
	l.req("POST", emailPath, "", M{"email": "limit@example.test"}, "", 429)
	l.clock(10 * time.Minute)
	err := l.s.transaction(context.Background(), func(u *unit) {
		u.put("rate", "email-code-global", counter{120, after(u.now, time.Minute)}, after(u.now, time.Minute))
	})
	if err != nil {
		t.Fatal(err)
	}
	l.req("POST", emailPath, "", M{"email": "limit@example.test"}, "", 429)
}

func TestEmailCodeConcurrentRedemption(t *testing.T) {
	t.Run("memory", func(t *testing.T) { st := NewMemory(); twoMailServers(t, st, st) })
	t.Run("postgres", func(t *testing.T) {
		dsn := os.Getenv("CONTROL_TEST_DATABASE_URL")
		if dsn == "" {
			t.Skip("set CONTROL_TEST_DATABASE_URL to a disposable database")
		}
		a, err := OpenPostgres(context.Background(), dsn)
		if err != nil {
			t.Fatal(err)
		}
		b, err := OpenPostgres(context.Background(), dsn)
		if err != nil {
			a.Close()
			t.Fatal(err)
		}
		twoMailServers(t, a, b)
	})
}
func twoMailServers(t *testing.T, first, second Store) {
	m := &codeInbox{sent: map[string]string{}}
	invite := uuid()
	opts := Options{RegistrationMode: "invite", Key: random(32), EmailSender: m, InviteCodes: []string{invite}}
	a, b := newLabWith(t, first, opts), newLabWith(t, second, opts)
	email := uuid() + "@example.test"
	counter := func(route string, data M) map[int]int {
		t.Helper()
		res := make(chan int, 2)
		buf, _ := json.Marshal(data)
		start := make(chan struct{})
		for _, lab := range []*lab{a, b} {
			go func() {
				<-start
				r, e := lab.h.Client().Post(lab.h.URL+"/v1"+route, "application/json", bytes.NewReader(buf))
				if e != nil {
					res <- 0
					return
				}
				r.Body.Close()
				res <- r.StatusCode
			}()
		}
		close(start)
		count := map[int]int{}
		count[<-res]++
		count[<-res]++
		return count
	}
	if got := counter(emailPath, M{"email": strings.ToUpper(email), "invite_code": invite}); got[202] != 1 || got[429] != 1 {
		t.Fatal(got)
	}
	got := counter("/auth/register", M{"email": email, "password": "shared-db-fixture", "invite_code": invite, "email_code": m.sent[email]})
	if got[http.StatusCreated] != 1 || got[403] != 1 {
		t.Fatal(got)
	}
}

type failingSignupStore struct {
	Store
	mu       sync.Mutex
	failNext bool
}
type failSignupWrite struct {
	Records
	owner *failingSignupStore
}

func (s *failingSignupStore) Update(ctx context.Context, f func(Records) error) error {
	return s.Store.Update(ctx, func(r Records) error { return f(failSignupWrite{r, s}) })
}
func (w failSignupWrite) Set(bucket, id string, data []byte, exp int64) error {
	if bucket == "account" {
		w.owner.mu.Lock()
		fail := w.owner.failNext
		w.owner.failNext = false
		w.owner.mu.Unlock()
		if fail {
			return errors.New("simulated commit failure")
		}
	}
	return w.Records.Set(bucket, id, data, exp)
}
func TestEmailProofAndInviteRollBackWithAccount(t *testing.T) {
	st := &failingSignupStore{Store: NewMemory(), failNext: true}
	box := &codeInbox{sent: map[string]string{}}
	l := newLabWith(t, st, Options{RegistrationMode: "invite", InviteCodes: []string{"one-time-fixture"}, EmailSender: box})
	email := "rollback@example.test"
	l.req("POST", emailPath, "", M{"email": email, "invite_code": "one-time-fixture"}, "", 202)
	form := M{"email": email, "password": "durable-fixture-password", "invite_code": "one-time-fixture", "email_code": box.sent[email]}
	l.req("POST", "/auth/register", "", form, "", 503)
	// The same proof and invitation are still valid after the transaction aborts.
	l.req("POST", "/auth/register", "", form, "", 201)
}
