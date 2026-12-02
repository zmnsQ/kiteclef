package control

import (
	"crypto/hmac"
	"crypto/sha1" // RFC 6238 interoperability with common authenticator apps.
	"crypto/subtle"
	"encoding/base32"
	"encoding/binary"
	"fmt"
	"html/template"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/go-webauthn/webauthn/webauthn"
	qrcode "github.com/skip2/go-qrcode"
)

type adminPasskey struct {
	Name, CreatedAt string
	Credential      webauthn.Credential
}

func (k adminPasskey) ID() string { return b64.EncodeToString(k.Credential.ID) }

type adminProfile struct {
	Initialized                            bool
	Username, Origin, UpdatedAt            string
	UserID, Salt, PasswordHash, TOTPSecret []byte
	TOTPLastStep                           int64
	RecoveryHashes                         []string
	Passkeys                               []adminPasskey
}

func readProfile(u *unit) (p adminProfile) { u.get("admin_profile", "owner", &p); return }
func saveProfile(u *unit, p adminProfile) {
	p.UpdatedAt = stamp(u.now)
	u.put("admin_profile", "owner", p, 0)
}
func (p adminProfile) WebAuthnID() []byte          { return p.UserID }
func (p adminProfile) WebAuthnName() string        { return p.Username }
func (p adminProfile) WebAuthnDisplayName() string { return p.Username }
func (p adminProfile) WebAuthnCredentials() []webauthn.Credential {
	c := make([]webauthn.Credential, len(p.Passkeys))
	for i, k := range p.Passkeys {
		c[i] = k.Credential
	}
	return c
}

type adminFlow struct {
	Stage           string
	Until           int64
	Draft           adminProfile
	PasswordVersion string
}

func (f adminFlow) page() string {
	if strings.HasPrefix(f.Stage, "setup-") {
		return "/admin/setup"
	}
	return "/admin/login/verify"
}
func (s *Server) readFlow(u *unit, r *http.Request, p adminProfile) (adminFlow, bool) {
	var f adminFlow
	key := cookieValue(r, "rd_admin_flow")
	parts := strings.Split(key, ".")
	if len(parts) != 3 || containsInvalidToken(parts[0]) || !hmac.Equal([]byte(parts[2]), []byte(s.mac("admin-flow:"+parts[0]+"."+parts[1]))) || !u.get("admin_flow", keyHash(key), &f) || f.Until <= u.now.Unix() || parts[1] != strconv.FormatInt(f.Until, 10) {
		return f, false
	}
	if strings.HasPrefix(f.Stage, "setup-") {
		return f, !p.Initialized && s.cfg.AdminToken != "" && f.PasswordVersion == keyHash(s.cfg.AdminToken)
	}
	return f, p.Initialized && f.PasswordVersion == hash(p.PasswordHash)
}
func (s *Server) stepCSRF(r *http.Request, ctx string) string {
	c := cookieValue(r, "rd_admin_csrf")
	if containsInvalidToken(c) {
		return ""
	}
	return s.mac("admin-csrf:" + keyHash(ctx) + ":" + c)
}
func (s *Server) issueAdminSession(u *unit) string {
	exp := after(u.now, adminSessionTTL)
	payload := token() + "." + strconv.FormatInt(exp, 10)
	raw := payload + "." + s.adminSignature(payload)
	u.put("admin_session", keyHash(raw), exp, exp)
	return raw
}

type adminStep struct {
	Flash                                     string
	Stage, Username, Error, CSRF, Secret, URI string
	QR                                        template.HTML
	Codes                                     []string
}

var adminName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.-]{2,39}$`)

func strongAdminPassword(user, pass, bootstrap string) bool {
	var classes [4]bool
	for _, c := range pass {
		switch {
		case unicode.IsUpper(c):
			classes[0] = true
		case unicode.IsLower(c):
			classes[1] = true
		case unicode.IsDigit(c):
			classes[2] = true
		case unicode.IsPunct(c) || unicode.IsSymbol(c):
			classes[3] = true
		}
	}
	n := 0
	for _, v := range classes {
		if v {
			n++
		}
	}
	size := utf8.RuneCountInString(pass)
	return size >= 12 && size <= 256 && n >= 3 && !strings.EqualFold(user, pass) && pass != bootstrap
}
func (s *Server) newRecovery(p *adminProfile) []string {
	p.RecoveryHashes = nil
	var codes []string
	for i := 0; i < 8; i++ {
		raw := base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(random(10))
		code := raw[:4] + "-" + raw[4:8] + "-" + raw[8:12] + "-" + raw[12:]
		codes = append(codes, code)
		p.RecoveryHashes = append(p.RecoveryHashes, s.mac("admin-recovery:"+code))
	}
	return codes
}
func otpAt(secret []byte, step int64) string {
	var b [8]byte
	binary.BigEndian.PutUint64(b[:], uint64(step))
	m := hmac.New(sha1.New, secret)
	m.Write(b[:])
	sum := m.Sum(nil)
	i := sum[len(sum)-1] & 15
	n := binary.BigEndian.Uint32(sum[i:i+4]) & 0x7fffffff
	return fmt.Sprintf("%06d", n%1000000)
}
func (s *Server) verifyFactor(p *adminProfile, code string, now time.Time, recovery bool) bool {
	code = strings.ToUpper(strings.TrimSpace(code))
	if len(code) == 6 {
		secret, err := s.unseal(p.TOTPSecret)
		if err != nil {
			return false
		}
		step := now.Unix() / 30
		for _, i := range []int64{step, step - 1, step + 1} {
			if i > p.TOTPLastStep && hmac.Equal([]byte(code), []byte(otpAt(secret, i))) {
				p.TOTPLastStep = i
				return true
			}
		}
	} else if recovery {
		d := s.mac("admin-recovery:" + code)
		for i, x := range p.RecoveryHashes {
			if hmac.Equal([]byte(x), []byte(d)) {
				p.RecoveryHashes = append(p.RecoveryHashes[:i], p.RecoveryHashes[i+1:]...)
				return true
			}
		}
	}
	return false
}

func qrSVG(uri string) (template.HTML, error) {
	q, err := qrcode.New(uri, qrcode.Medium)
	if err != nil {
		return "", err
	}
	grid := q.Bitmap()
	var b strings.Builder
	fmt.Fprintf(&b, `<svg class="qr" role="img" aria-label="身份验证器绑定二维码" viewBox="0 0 %d %d" shape-rendering="crispEdges"><rect width="100%%" height="100%%" fill="white"/><path d="`, len(grid), len(grid))
	for y, row := range grid {
		for x, black := range row {
			if black {
				fmt.Fprintf(&b, "M%d %dh1v1h-1z", x, y)
			}
		}
	}
	b.WriteString(`" fill="#191c20"/></svg>`)
	return template.HTML(b.String()), nil // Only integer grid coordinates and fixed SVG markup.
}

func (s *Server) installAdminSecurity() {
	s.mux.HandleFunc("GET /admin/assets/admin.js", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		_, _ = w.Write([]byte(adminJS))
	})
	for _, route := range []string{"GET /admin/setup", "POST /admin/setup/credentials", "POST /admin/setup/totp", "GET /admin/login/verify", "POST /admin/login/totp"} {
		s.mux.HandleFunc(route, s.adminSteps)
	}
	for _, base := range []string{"/admin/setup/passkey", "/admin/login/passkey", "/admin/security/passkey"} {
		for _, end := range []string{"/options", "/finish"} {
			s.mux.HandleFunc("POST "+base+end, s.adminWebAuthn)
		}
	}
}

func (s *Server) adminLogin(w http.ResponseWriter, r *http.Request) {
	s.adminHeaders(w)
	var p adminProfile
	var next string
	if err := s.transaction(r.Context(), func(u *unit) {
		p = readProfile(u)
		if f, ok := s.readFlow(u, r, p); ok {
			next = f.page()
		}
	}); err != nil {
		s.loginPage(w, 503, "存储暂不可用。")
		return
	}
	if !p.Initialized && s.cfg.AdminToken == "" {
		http.NotFound(w, r)
		return
	}
	if r.Method != "POST" {
		if next != "" {
			http.Redirect(w, r, next, 303)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		flash := s.takeAdminNotice(w, r)
		_ = adminTemplates.ExecuteTemplate(w, "admin_login.html", adminStep{Flash: flash})
		return
	}
	if !s.readAdminForm(w, r) {
		return
	}
	name, pass := r.PostForm.Get("username"), r.PostForm.Get("password")
	status := 200
	source := s.requestSource(r)
	if p.Initialized {
		err := s.transaction(r.Context(), func(u *unit) {
			if !rate(u, "admin-password:"+keyHash(source), adminAttempts, 10*time.Minute) {
				status = 429
			}
		})
		if err != nil {
			s.loginPage(w, 503, "存储暂不可用。")
			return
		}
		if status == 200 {
			select {
			case s.passwordSlots <- struct{}{}:
			default:
				s.loginPage(w, 429, "请稍后重试。")
				return
			}
			match := subtle.ConstantTimeCompare(p.PasswordHash, derive(pass, p.Salt))
			<-s.passwordSlots
			nameMatch := subtle.ConstantTimeCompare([]byte(keyHash(name)), []byte(keyHash(p.Username)))
			if match&nameMatch != 1 {
				status = 401
			}
		}
	}
	var id string
	if status == 200 {
		err := s.transaction(r.Context(), func(u *unit) {
			current := readProfile(u)
			if current.Initialized != p.Initialized || !hmac.Equal(current.PasswordHash, p.PasswordHash) {
				status = 401
				return
			}
			f := adminFlow{Until: after(u.now, 10*time.Minute), Stage: "login-totp", PasswordVersion: hash(p.PasswordHash)}
			if !p.Initialized {
				status = s.adminCredential(u, source, name, pass)
				if status != 200 {
					return
				}
				f.Stage = "setup-credentials"
				f.PasswordVersion = keyHash(s.cfg.AdminToken)
			}
			if prev := cookieValue(r, "rd_admin_flow"); prev != "" {
				u.del("admin_flow", keyHash(prev))
			}
			payload := token() + "." + strconv.FormatInt(f.Until, 10)
			id = payload + "." + s.mac("admin-flow:"+payload)
			u.put("admin_flow", keyHash(id), f, f.Until)
			next = f.page()
		})
		if err != nil {
			s.loginPage(w, 503, "存储暂不可用。")
			return
		}
	}
	if status == 429 {
		s.denyAdmin(w, r, status)
		return
	}
	if status != 200 {
		s.loginPage(w, status, "用户名或密码无效。")
		return
	}
	s.adminCookie(w, r, "rd_admin_flow", id, 600)
	s.adminCookie(w, r, "rd_admin_csrf", token(), 600)
	http.Redirect(w, r, next, 303)
}

func (s *Server) adminSteps(w http.ResponseWriter, r *http.Request) {
	s.adminHeaders(w)
	v := adminStep{}
	id := cookieValue(r, "rd_admin_flow")
	v.CSRF = s.stepCSRF(r, id)
	post := r.Method == "POST"
	if post {
		if !s.readAdminForm(w, r) {
			return
		}
		if v.CSRF == "" || !hmac.Equal([]byte(v.CSRF), []byte(r.PostForm.Get("csrf"))) {
			http.Error(w, "表单校验失败", 403)
			return
		}
	}
	status := 200
	dest := ""
	err := s.transaction(r.Context(), func(u *unit) {
		p := readProfile(u)
		f, ok := s.readFlow(u, r, p)
		if !ok {
			dest = "/admin/login"
			return
		}
		if !post && r.URL.Path != f.page() {
			dest = f.page()
			return
		}
		if post {
			switch {
			case r.URL.Path == "/admin/setup/credentials" && f.Stage == "setup-credentials":
				user, pass := strings.TrimSpace(r.PostForm.Get("username")), r.PostForm.Get("password")
				if !adminName.MatchString(user) || strings.EqualFold(user, "admin") || !strongAdminPassword(user, pass, s.cfg.AdminToken) {
					v.Error = "请更换用户名，并设置符合要求的新密码。"
					status = 400
					break
				}
				f.Draft = adminProfile{Username: user, UserID: random(32), Salt: random(16), TOTPSecret: s.seal(random(20))}
				f.Draft.PasswordHash = derive(pass, f.Draft.Salt)
				s.audit(u, "admin", "admin.enrollment_credentials", "", "")
				f.Stage = "setup-totp"
			case r.URL.Path == "/admin/setup/totp" && f.Stage == "setup-totp", r.URL.Path == "/admin/login/totp" && f.Stage == "login-totp":
				if !rate(u, "admin-factor:"+keyHash(s.requestSource(r)), adminAttempts, 5*time.Minute) {
					status = 429
					v.Error = "尝试次数过多，请稍后重试。"
					break
				}
				setup := f.Stage == "setup-totp"
				target := &p
				if setup {
					target = &f.Draft
				}
				if !s.verifyFactor(target, r.PostForm.Get("code"), u.now, !setup) {
					status = 401
					v.Error = "验证码无效或已使用。"
					break
				}
				if setup {
					v.Codes = s.newRecovery(target)
					s.audit(u, "admin", "admin.totp_enroll", "", "")
					f.Stage = "setup-passkey"
				} else {
					saveProfile(u, p)
					if len(strings.TrimSpace(r.PostForm.Get("code"))) != 6 {
						s.audit(u, "admin", "admin.recovery_use", "", "")
					}
					f.Stage = "login-passkey"
				}
			default:
				status = 403
				v.Error = "请按当前步骤完成验证。"
			}
			if status == 200 {
				u.put("admin_flow", keyHash(id), f, f.Until)
				if len(v.Codes) == 0 {
					dest = f.page()
					return
				}
			}
		}
		v.Stage = f.Stage
		v.Username = f.Draft.Username
		if v.Stage == "setup-totp" {
			key, err := s.unseal(f.Draft.TOTPSecret)
			if err != nil {
				u.err = err
				return
			}
			v.Secret = base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(key)
			v.URI = "otpauth://totp/Kiteclef:" + url.PathEscape(v.Username) + "?" + url.Values{"secret": {v.Secret}, "issuer": {"Kiteclef"}}.Encode()
			v.QR, u.err = qrSVG(v.URI)
		}
	})
	if err != nil {
		http.Error(w, "存储暂不可用。", 503)
		return
	}
	if dest != "" {
		http.Redirect(w, r, dest, 303)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(status)
	_ = adminTemplates.ExecuteTemplate(w, "admin_setup.html", v)
}
