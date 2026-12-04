package control

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/argon2"
	"remotedesktop/control/internal/contract"
)

type M = map[string]any
type Options struct {
	EmailSender          CodeSender
	LoginEmailSender     CodeSender
	LatestRelease        M
	LatestMacOSRelease   M
	LatestAndroidRelease M
	EmailCodeKey         []byte
	RegistrationMode     string
	InviteCodes          []string
	AdminToken           string
	MonthlyRelayQuota    *int
	RelayNodes           []RelayNode
	STUNURLs             []string
	TrustedProxy         string
	Key                  []byte
	TURNSecret           string
	TURNURLs             []string
	Now                  func() time.Time
}
type Server struct {
	relayHealth   map[string]nodeHealth
	mu            sync.Mutex
	closing       bool
	store         Store
	wire          *contract.Contracts
	cfg           Options
	aead          cipher.AEAD
	mux           *http.ServeMux
	peers         map[string]*peer
	sessions      map[string]*session
	seen          map[string]receipt
	passwordSlots chan struct{}
	stop          chan struct{}
	wg            sync.WaitGroup
}

func New(st Store, c Options) (*Server, error) {
	if c.Now == nil {
		c.Now = time.Now
	}
	if len(c.Key) == 0 {
		c.Key = random(32)
	}
	if len(c.EmailCodeKey) > 0 && len(c.EmailCodeKey) < 32 {
		return nil, fmt.Errorf("email code key must be at least 32 bytes")
	}
	if len(c.Key) != 32 {
		return nil, fmt.Errorf("control key must be 32 bytes")
	}
	b, e := aes.NewCipher(c.Key)
	if e != nil {
		return nil, e
	}
	a, e := cipher.NewGCM(b)
	if e != nil {
		return nil, e
	}
	if e := validateProductionOptions(&c); e != nil {
		return nil, e
	}
	w, e := contract.Load()
	if e != nil {
		return nil, e
	}
	for name, release := range map[string]M{"latest release": c.LatestRelease, "latest macOS release": c.LatestMacOSRelease, "latest Android release": c.LatestAndroidRelease} {
		if release != nil {
			if e := w.Schemas["LatestRelease"].Validate(release); e != nil {
				return nil, fmt.Errorf("invalid %s: %w", name, e)
			}
		}
	}
	s := &Server{
		relayHealth: map[string]nodeHealth{}, store: st, wire: w, cfg: c, aead: a, mux: http.NewServeMux(),
		peers: make(map[string]*peer), sessions: make(map[string]*session),
		seen: make(map[string]receipt), passwordSlots: make(chan struct{}, 4), stop: make(chan struct{}),
	}
	// Backfill the reverse account index once for databases created by v1.
	if err := s.transaction(context.Background(), func(u *unit) {
		var migrated bool
		if u.get("migration", "account-index-v1", &migrated) && migrated {
			return
		}
		for _, email := range u.keys("account") {
			var a account
			if u.get("account", email, &a) {
				u.put("account_index", a.ID, email, 0)
			}
		}
		u.put("migration", "account-index-v1", true, 0)
	}); err != nil {
		return nil, err
	}
	for _, op := range w.Operations {
		s.mux.HandleFunc(op.Pattern, func(w http.ResponseWriter, r *http.Request) { s.http(w, r, op) })
	}
	s.installAdmin()
	s.installWeb()
	s.mux.HandleFunc("GET /v1/signal", s.socket)
	s.mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) })
	s.mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) { s.sendHTTP(w, fail("NOT_FOUND")) })
	s.wg.Add(1)
	go s.maintenance()
	if len(c.RelayNodes) > 0 {
		s.wg.Add(1)
		go s.monitorRelays()
	}
	return s, nil
}
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) { s.mux.ServeHTTP(w, r) }
func (s *Server) Close() {
	s.mu.Lock()
	if s.closing {
		s.mu.Unlock()
		return
	}
	s.closing = true
	close(s.stop)
	for _, p := range s.peers {
		s.detach(p, 1001)
	}
	s.mu.Unlock()
	s.wg.Wait()
}
func (s *Server) transaction(ctx context.Context, f func(*unit)) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.transactionLocked(ctx, f)
}
func (s *Server) transactionLocked(ctx context.Context, f func(*unit)) error {
	u := &unit{now: s.cfg.Now().UTC()}
	e := s.store.Update(ctx, func(r Records) error { u.r = r; f(u); return u.err })
	if e == nil {
		for _, fn := range u.after {
			fn()
		}
	}
	return e
}
func random(n int) []byte {
	b := make([]byte, n)
	if _, e := rand.Read(b); e != nil {
		panic(e)
	}
	return b
}

var b64 = base64.RawURLEncoding.Strict()

func token() string { return b64.EncodeToString(random(32)) }
func uuid() string {
	b := random(16)
	b[6] = (b[6] & 15) | 64
	b[8] = (b[8] & 63) | 128
	x := hex.EncodeToString(b)
	return x[:8] + "-" + x[8:12] + "-" + x[12:16] + "-" + x[16:20] + "-" + x[20:]
}

var validID = regexp.MustCompile("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$").MatchString

func hash(b []byte) string     { h := sha256.Sum256(b); return hex.EncodeToString(h[:]) }
func str(o M, k string) string { x, _ := o[k].(string); return x }
func integer(o M, k string) int {
	switch x := o[k].(type) {
	case json.Number:
		n, _ := x.Int64()
		return int(n)
	case float64:
		return int(x)
	case int:
		return x
	}
	return 0
}
func stringsOf(x any) []string {
	b, _ := json.Marshal(x)
	var out []string
	_ = json.Unmarshal(b, &out)
	return out
}
func includes(a []string, x string) bool {
	for _, v := range a {
		if x == v {
			return true
		}
	}
	return false
}
func subset(a, b []string) bool {
	for _, v := range a {
		if !includes(b, v) {
			return false
		}
	}
	return true
}
func after(t time.Time, d time.Duration) int64 { return t.Add(d).Unix() }
func stamp(t time.Time) string                 { return t.UTC().Format("2006-01-02T15:04:05Z") }
func keyHash(s string) string                  { return hash([]byte(s)) }
func (s *Server) mac(v string) string {
	h := hmac.New(sha256.New, s.cfg.Key)
	h.Write([]byte(v))
	return hex.EncodeToString(h.Sum(nil))
}
func (s *Server) seal(b []byte) []byte {
	n := random(s.aead.NonceSize())
	return s.aead.Seal(n, n, b, nil)
}
func (s *Server) unseal(b []byte) ([]byte, error) {
	n := s.aead.NonceSize()
	if len(b) < n {
		return nil, fmt.Errorf("invalid cache")
	}
	return s.aead.Open(nil, b[:n], b[n:], nil)
}
func bearer(r *http.Request) string {
	v := r.Header.Get("Authorization")
	if !strings.HasPrefix(v, "Bearer ") {
		return ""
	}
	v = strings.TrimPrefix(v, "Bearer ")
	b, e := b64.DecodeString(v)
	if e != nil || len(b) != 32 {
		return ""
	}
	return v
}

type result struct {
	code   string
	body   any
	status int
}

func fail(c string) result { return result{code: c} }
func good(v any) result    { return result{body: v} }
func (s *Server) sendHTTP(w http.ResponseWriter, o result) {
	w.Header().Set("Cache-Control", "no-store")
	if o.code != "" {
		o.status = s.wire.Errors[o.code]
		if o.body == nil {
			o.body = M{"code": o.code, "request_id": uuid()}
		}
	}
	if o.status == 0 {
		o.status = 200
	}
	if o.body != nil {
		w.Header().Set("Content-Type", "application/json")
	}
	w.WriteHeader(o.status)
	if o.body != nil {
		_ = json.NewEncoder(w).Encode(o.body)
	}
}

type call struct {
	op                            contract.Operation
	data                          M
	dev, wake, sid, actor, source string
	auth                          family
	client                        string
	trustCookie, trustID          string
	cursor                        string
	platform                      string
	limit                         int
}
type cached struct {
	Code   string
	Digest string
	Body   []byte
	Until  int64
}

// The original mobile Instance decoder rejects additional properties. Its HTTP
// client sends this default Dart SDK user agent and no platform selector.
var dartIOUserAgent = regexp.MustCompile(`^Dart/[0-9]+\.[0-9]+(\.[0-9]+)? \(dart:io\)$`)

func (s *Server) http(w http.ResponseWriter, r *http.Request, op contract.Operation) {
	o := call{op: op, dev: r.PathValue("device_id"), wake: r.PathValue("wake_id"), sid: r.PathValue("session_id"), limit: 100, trustID: r.PathValue("id")}
	o.source = s.requestSource(r)
	if op.ID == "registerDevice" {
		o.client = nativeClient
		origin := r.Header.Get("Origin")
		if strings.EqualFold(origin, "https://"+r.Host) || strings.EqualFold(origin, "http://"+r.Host) {
			o.client = webViewer
		}
	}
	bad := func() { s.sendHTTP(w, fail("INVALID_MESSAGE")) }
	if o.trustID != "" && !validID(o.trustID) || o.dev != "" && !validID(o.dev) || o.wake != "" && !validID(o.wake) || o.sid != "" && !validID(o.sid) {
		bad()
		return
	}
	query := r.URL.Query()
	legacyMobile := op.ID == "instance" && !query.Has("platform") && dartIOUserAgent.MatchString(r.UserAgent())
	if legacyMobile {
		o.platform = "android"
	}
	for k, v := range query {
		if op.ID == "instance" && k == "platform" && len(v) == 1 && len(v[0]) <= 64 {
			o.platform = v[0]
			continue
		}
		if (op.ID != "listDevices" && op.ID != "listAudit") || (k != "limit" && k != "cursor") || len(v) != 1 {
			bad()
			return
		}
	}
	if v := query.Get("limit"); query.Has("limit") {
		n, e := strconv.Atoi(v)
		if e != nil || n < 1 || n > 1000 {
			bad()
			return
		}
		o.limit = n
	}
	if v := query.Get("cursor"); query.Has("cursor") {
		if !validID(v) {
			bad()
			return
		}
		o.cursor = v
	}
	key := r.Header.Get("Idempotency-Key")
	if op.Idempotent && !validID(key) {
		bad()
		return
	}
	raw, e := io.ReadAll(http.MaxBytesReader(w, r.Body, 256<<10))
	if e != nil {
		bad()
		return
	}
	var j []byte
	if (op.ID == "refresh" || op.ID == "logout") && len(raw) == 0 {
		raw = []byte("{}")
	}
	if op.Input != "" {
		o.data, j, e = contract.Decode(raw)
		if e != nil || s.wire.Schemas[op.Input].Validate(o.data) != nil {
			bad()
			return
		}
	} else if len(raw) > 0 {
		bad()
		return
	}
	if !s.readSessionCookies(w, r, &o) {
		return
	}
	if op.ID == "resendLoginCode" {
		s.sendHTTP(w, s.sendLoginCode(r.Context(), o, false))
		return
	}
	if op.ID == "issueRegistrationEmailCode" {
		s.sendHTTP(w, s.issueEmailCode(r.Context(), o))
		return
	}
	if op.ID == "registerAccount" || op.ID == "changePassword" {
		out := s.accountPassword(r.Context(), o, bearer(r))
		if out.code == "" {
			out.status = op.Status
		}
		s.writeSessionCookies(w, r, o, out)
		s.sendHTTP(w, out)
		return
	}
	if op.ID == "login" {
		out := s.login(r.Context(), o)
		s.writeSessionCookies(w, r, o, out)
		s.sendHTTP(w, out)
		return
	}
	var out result
	e = s.transaction(r.Context(), func(u *unit) {
		if op.Auth {
			f, ok := s.authorize(u, bearer(r))
			if !ok {
				out = fail("UNAUTHENTICATED")
				return
			}
			o.auth = f
			o.actor = f.Account
			if f.GuestDevice != "" {
				if !s.guestAccess(u, o) {
					out = fail("FORBIDDEN")
					return
				}
				if !rate(u, "guest-http:"+f.ID, 120, time.Minute) {
					out = fail("RATE_LIMITED")
					return
				}
			}
		}
		cacheKey := keyHash(o.actor + "|" + r.Method + "|" + r.URL.Path + "|" + key)
		if op.Idempotent {
			var c cached
			if u.get("idempotency", cacheKey, &c) && c.Until > u.now.Unix() {
				if hash(j) != c.Digest {
					out = fail("CONFLICT")
					return
				}
				b, e := s.unseal(c.Body)
				if e != nil {
					u.err = e
					return
				}
				out = result{code: c.Code}
				if len(b) > 0 {
					out.body = json.RawMessage(b)
				}
				return
			}
		}
		out = s.handle(u, o)
		if auditOperation[o.op.ID] && o.actor != "" {
			s.audit(u, o.actor, o.op.ID, out.code, o.dev)
		}
		if op.Idempotent {
			if out.code != "" {
				out.body = M{"code": out.code, "request_id": uuid()}
			}
			var b []byte
			if out.body != nil {
				b, _ = json.Marshal(out.body)
			}
			exp := after(u.now, 10*time.Minute)
			u.put("idempotency", cacheKey, cached{Code: out.code, Digest: hash(j), Body: s.seal(b), Until: exp}, exp)
		}
	})
	if e != nil {
		out = fail("UNAVAILABLE")
	}
	if out.code == "" {
		out.status = op.Status
	}
	if op.ID == "instance" {
		w.Header().Add("Vary", "User-Agent")
		if body, ok := out.body.(M); ok && legacyMobile {
			delete(body, "max_invite_ttl_seconds")
		}
	}
	s.writeSessionCookies(w, r, o, out)
	s.sendHTTP(w, out)
}

func (s *Server) requestSource(r *http.Request) string {
	source, _, _ := net.SplitHostPort(r.RemoteAddr)
	if fromTunnelSocket(r) {
		// Only the connector group can open this Unix socket. TCP requests
		// cannot supply the listener address stored by net/http in context.
		source = "tunnel-unknown"
		if ips := r.Header.Values("CF-Connecting-IP"); len(ips) == 1 {
			if addr := net.ParseIP(ips[0]); addr != nil {
				source = addr.String()
			}
		}
	} else if s.cfg.TrustedProxy != "" && source == s.cfg.TrustedProxy {
		if addr := net.ParseIP(r.Header.Get("X-Real-IP")); addr != nil {
			source = addr.String()
		}
	}
	return source
}

func fromTunnelSocket(r *http.Request) bool {
	addr, ok := r.Context().Value(http.LocalAddrContextKey).(*net.UnixAddr)
	return ok && addr.Net == "unix"
}

type counter struct {
	N     int
	Until int64
}

func rate(u *unit, key string, n int, d time.Duration) bool { return rateWait(u, key, n, d) == 0 }

func rateWait(u *unit, key string, n int, d time.Duration) int64 {
	var c counter
	u.get("rate", key, &c)
	if c.Until <= u.now.Unix() {
		c = counter{Until: after(u.now, d)}
	}
	if c.N >= n {
		return c.Until - u.now.Unix()
	}
	c.N++
	u.put("rate", key, c, c.Until)
	return 0
}

type account struct {
	ID             string
	Salt, Password []byte
	Disabled       bool `json:",omitempty"`
}

func derive(pass string, salt []byte) []byte {
	return argon2.IDKey([]byte(pass), salt, 2, 32*1024, 1, 32)
}
func (s *Server) Seed(ctx context.Context, email, password string) (string, error) {
	email = strings.ToLower(strings.TrimSpace(email))
	if email == "" || password == "" {
		return "", fmt.Errorf("seed email and password required")
	}
	var id string
	e := s.transaction(ctx, func(u *unit) {
		var a account
		if !u.get("account", email, &a) {
			a = account{ID: uuid(), Salt: random(16)}
			a.Password = derive(password, a.Salt)
			u.put("account", email, a, 0)
		}
		u.put("account_index", a.ID, email, 0)
		id = a.ID
	})
	return id, e
}

type family struct {
	ID, Account           string
	Login, Until          int64
	Revoked               bool
	GuestDevice, GuestKey string
	TrustID               string
}
type credential struct {
	Family string
	Until  int64
	Spent  bool
}

func (s *Server) authorize(u *unit, access string) (family, bool) {
	var f family
	var c credential
	ok := access != "" && u.get("access", keyHash(access), &c) && c.Until > u.now.Unix() && u.get("family", c.Family, &f)
	return f, ok && s.familyActive(u, f)
}
func (s *Server) familyActive(u *unit, f family) bool {
	if f.Revoked || f.Until <= u.now.Unix() {
		return false
	}
	if f.GuestDevice != "" {
		return true
	}
	var email string
	var a account
	return u.get("account_index", f.Account, &email) && u.get("account", email, &a) && a.ID == f.Account && !a.Disabled
}
func issue(u *unit, f family) result {
	a, r := token(), token()
	u.put("access", keyHash(a), credential{f.ID, after(u.now, 15*time.Minute), false}, after(u.now, 15*time.Minute))
	u.put("refresh", keyHash(r), credential{f.ID, f.Until, false}, f.Until)
	body := M{"access_token": a, "refresh_token": r, "token_type": "Bearer", "account_id": f.Account, "expires_in": 900}
	if f.GuestDevice == "" {
		var email string
		u.get("account_index", f.Account, &email)
		body["token"] = a
		body["expires_at"] = stamp(u.now.Add(15 * time.Minute))
		body["refresh_expires_at"] = stamp(time.Unix(f.Until, 0))
		body["user"] = M{"id": f.Account, "email": email}
	}
	return good(body)
}

// Password derivation happens outside the store transaction and connection registry lock.
func (s *Server) login(ctx context.Context, o call) result {
	out := s.checkLoginPassword(ctx, o)
	if out.code == "" && out.status == 202 && out.body.(M)["mfa_required"] == nil {
		o.data["challenge_id"] = out.body.(M)["challenge_id"]
		return s.sendLoginCode(ctx, o, true)
	}
	return out
}

func (s *Server) checkLoginPassword(ctx context.Context, o call) result {
	select {
	case s.passwordSlots <- struct{}{}:
		defer func() { <-s.passwordSlots }()
	default:
		return throttled(1)
	}
	email := strings.ToLower(str(o.data, "email"))
	var a account
	var found bool
	var retry int64
	err := s.transaction(ctx, func(u *unit) {
		retry = rateWait(u, "login-ip:"+o.source, 60, time.Minute)
		if retry == 0 {
			retry = rateWait(u, "login-email:"+keyHash(email), 20, time.Minute)
		}
		if retry == 0 {
			found = u.get("account", email, &a)
		}
	})
	if err != nil {
		return fail("UNAVAILABLE")
	}
	if retry > 0 {
		return throttled(retry)
	}
	salt := a.Salt
	if !found {
		salt = s.cfg.Key[:16]
	}
	test := derive(str(o.data, "password"), salt)
	if subtle.ConstantTimeCompare(a.Password, test) != 1 || !found {
		if found {
			if err := s.transaction(ctx, func(u *unit) { s.audit(u, a.ID, "login", "UNAUTHENTICATED", "") }); err != nil {
				return fail("UNAVAILABLE")
			}
		}
		return fail("UNAUTHENTICATED")
	}
	var out result
	err = s.transaction(ctx, func(u *unit) {
		var current account
		if !u.get("account", email, &current) || current.ID != a.ID || current.Disabled || subtle.ConstantTimeCompare(current.Password, test) != 1 {
			out = fail("UNAUTHENTICATED")
			return
		}
		trust := s.loginTrust(u, a.ID, str(o.data, "trust_token"), o.trustCookie)
		if s.cfg.LoginEmailSender != nil && trust.ID == "" {
			out = s.beginLoginChallenge(u, o, a, email)
			return
		}
		s.audit(u, a.ID, "login", "", "")
		out = newAccountFamily(u, a.ID, trust.ID)
	})
	if err != nil {
		return fail("UNAVAILABLE")
	}
	return out
}
func (s *Server) refresh(u *unit, o call) result {
	key := keyHash(str(o.data, "refresh_token"))
	var c credential
	var f family
	if !u.get("refresh", key, &c) || !u.get("family", c.Family, &f) || !s.familyActive(u, f) {
		return fail("UNAUTHENTICATED")
	}
	if c.Spent {
		f.Revoked = true
		u.put("family", f.ID, f, f.Until)
		s.kickFamily(u, f.ID)
		s.audit(u, f.Account, "refresh_reuse", "UNAUTHENTICATED", "")
		return fail("UNAUTHENTICATED")
	}
	if c.Until <= u.now.Unix() {
		return fail("UNAUTHENTICATED")
	}
	if f.GuestDevice != "" && !rate(u, "guest-refresh:"+f.ID, 12, time.Hour) {
		return fail("RATE_LIMITED")
	}
	c.Spent = true
	u.put("refresh", key, c, c.Until)
	if f.GuestDevice == "" {
		f.Until = after(u.now, sessionTTL)
		u.put("family", f.ID, f, f.Until)
	}
	return issue(u, f)
}
