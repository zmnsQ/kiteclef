package control

import (
	"bytes"
	"crypto/hmac"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"

	webauthnproto "github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/webauthn"
)

type adminCeremony struct {
	Session              webauthn.SessionData
	Action, Origin, Name string
	Until                int64
}

func (s *Server) adminWebAuthn(w http.ResponseWriter, r *http.Request) {
	s.adminHeaders(w)
	w.Header().Set("Content-Type", "application/json")
	reject := func(code int, msg string) { w.WriteHeader(code); _ = json.NewEncoder(w).Encode(M{"error": msg}) }
	if r.Header.Get("Origin") == "" || !s.adminOrigin(r) {
		reject(403, "验证来源不匹配。")
		return
	}
	origin := r.Header.Get("Origin")
	uri, err := url.Parse(origin)
	if err != nil || uri.Scheme != "https" && uri.Hostname() != "localhost" && !net.ParseIP(uri.Hostname()).IsLoopback() {
		reject(403, "请使用 HTTPS 或本机回环地址。")
		return
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 128<<10))
	if err != nil {
		reject(400, "凭据过长。")
		return
	}
	path := strings.TrimPrefix(r.URL.Path, "/admin/")
	action, _, _ := strings.Cut(path, "/")
	ctx := cookieValue(r, "rd_admin_flow")
	if action == "security" {
		ctx = cookieValue(r, "rd_admin_session")
	}
	csrf := s.stepCSRF(r, ctx)
	if csrf == "" || !hmac.Equal([]byte(csrf), []byte(r.Header.Get("X-CSRF-Token"))) {
		reject(403, "请刷新页面后再试。")
		return
	}
	key := keyHash(action + ":" + ctx)
	options := strings.HasSuffix(path, "/options")
	status := 403
	msg := "通行证验证失败，请重新开始。"
	var response any
	var signed string
	err = s.transaction(r.Context(), func(u *unit) {
		p := readProfile(u)
		if action == "security" {
			if !p.Initialized || !s.activeAdminSession(u, ctx) {
				return
			}
		} else {
			f, ok := s.readFlow(u, r, p)
			if !ok || f.Stage != action+"-passkey" {
				return
			}
			if action == "setup" {
				p = f.Draft
			}
		}
		u.adminActor = p.Username
		if p.Origin != "" && p.Origin != origin {
			return
		}
		if !rate(u, "admin-webauthn:"+key, 24, time.Minute) {
			status = 429
			msg = "尝试次数过多，请稍后再试。"
			return
		}
		wa, e := webauthn.New(&webauthn.Config{RPID: uri.Hostname(), RPOrigins: []string{origin}, RPDisplayName: "筝序 · Kiteclef", AuthenticatorSelection: webauthnproto.AuthenticatorSelection{ResidentKey: webauthnproto.ResidentKeyRequirementPreferred, UserVerification: webauthnproto.VerificationRequired}})
		if e != nil {
			msg = "请通过已配置的 HTTPS 域名或 localhost 使用通行证。"
			return
		}
		var c adminCeremony
		if options {
			var input struct {
				Name string `json:"name"`
			}
			if len(raw) > 0 && json.Unmarshal(raw, &input) != nil {
				status = 400
				return
			}
			c = adminCeremony{Action: action, Origin: origin, Name: strings.TrimSpace(input.Name), Until: after(u.now, 3*time.Minute)}
			if c.Name == "" {
				c.Name = "我的通行证"
			}
			if utf8.RuneCountInString(c.Name) > 60 {
				status = 400
				msg = "名称最多 60 个字符。"
				return
			}
			var session *webauthn.SessionData
			if action == "login" {
				response, session, e = wa.BeginLogin(p, webauthn.WithUserVerification(webauthnproto.VerificationRequired))
			} else {
				if len(p.Passkeys) >= 20 {
					status = 400
					msg = "最多可绑定 20 枚通行证。"
					return
				}
				var exclude []webauthnproto.CredentialDescriptor
				for _, k := range p.Passkeys {
					exclude = append(exclude, k.Credential.Descriptor())
				}
				params := []webauthnproto.CredentialParameter{{Type: webauthnproto.PublicKeyCredentialType, Algorithm: -7}, {Type: webauthnproto.PublicKeyCredentialType, Algorithm: -257}}
				response, session, e = wa.BeginRegistration(p, webauthn.WithExclusions(exclude), webauthn.WithCredentialParameters(params))
			}
			if e != nil {
				return
			}
			c.Session = *session
			u.put("admin_ceremony", key, c, c.Until)
			status = 200
			return
		}
		if !u.get("admin_ceremony", key, &c) || c.Until <= u.now.Unix() || c.Action != action || c.Origin != origin {
			return
		}
		// Commit challenge consumption even when parsing or signature verification fails.
		u.del("admin_ceremony", key)
		if action == "login" {
			data, e := webauthnproto.ParseCredentialRequestResponseBytes(raw)
			if e != nil || data.Response.CollectedClientData.CrossOrigin {
				return
			}
			cred, e := wa.ValidateLogin(p, c.Session, data)
			if e != nil || cred.Authenticator.CloneWarning {
				return
			}
			for i, k := range p.Passkeys {
				if bytes.Equal(k.Credential.ID, cred.ID) {
					p.Passkeys[i].Credential = *cred
					break
				}
			}
		} else {
			data, e := webauthnproto.ParseCredentialCreationResponseBytes(raw)
			if e != nil || data.Response.CollectedClientData.CrossOrigin {
				return
			}
			cred, e := wa.CreateCredential(p, c.Session, data)
			if e != nil || !bytes.Equal(cred.ID, data.RawID) {
				return
			}
			for _, k := range p.Passkeys {
				if bytes.Equal(k.Credential.ID, cred.ID) {
					return
				}
			}
			p.Passkeys = append(p.Passkeys, adminPasskey{Name: c.Name, Credential: *cred, CreatedAt: stamp(u.now)})
			p.Origin = origin
			s.audit(u, "admin", "admin.passkey_add", "", "")
		}
		if action == "setup" {
			p.Initialized = true
			s.audit(u, "admin", "admin.setup_complete", "", "")
		}
		saveProfile(u, p)
		dest := "/admin?section=security"
		if action != "security" {
			u.del("admin_flow", keyHash(ctx))
			signed = s.issueAdminSession(u)
			s.audit(u, "admin", "admin.login", "", "")
			dest = "/admin"
		}
		response = M{"next": dest}
		status = 200
	})
	if err != nil {
		reject(503, "存储暂不可用。")
		return
	}
	if status != 200 {
		reject(status, msg)
		return
	}
	if signed != "" {
		s.setAdminNotice(w, r, "login")
		s.adminCookie(w, r, "rd_admin_flow", "", -1)
		s.adminCookie(w, r, "rd_admin_session", signed, int(adminSessionTTL.Seconds()))
		s.adminCookie(w, r, "rd_admin_csrf", token(), int(adminSessionTTL.Seconds()))
	} else if action == "security" && !options {
		s.setAdminNotice(w, r, "security/passkey")
	}
	_ = json.NewEncoder(w).Encode(response)
}

func (s *Server) adminSecurityWrite(u *unit, r *http.Request, v *adminOverview) string {
	p := readProfile(u)
	session := cookieValue(r, "rd_admin_session")
	if !p.Initialized || !s.activeAdminSession(u, session) {
		return "请先完成三步管理员验证。"
	}
	switch r.URL.Path {
	case "/admin/security/password":
		old, pass := r.PostForm.Get("old_password"), r.PostForm.Get("password")
		if !strongAdminPassword(p.Username, pass, s.cfg.AdminToken) || old == pass {
			return "请使用符合要求且不同于旧密码的新密码。"
		}
		if !hmac.Equal(derive(old, p.Salt), p.PasswordHash) {
			return "当前密码不正确。"
		}
		p.Salt = random(16)
		p.PasswordHash = derive(pass, p.Salt)
		for _, id := range u.keys("admin_session") {
			if id != keyHash(session) {
				u.del("admin_session", id)
			}
		}
		s.audit(u, "admin", "admin.password_change", "", "")
	case "/admin/security/recovery":
		v.RecoveryCodes = s.newRecovery(&p)
		s.audit(u, "admin", "admin.recovery_regenerate", "", "")
	default:
		i := -1
		for idx, k := range p.Passkeys {
			if k.ID() == r.PostForm.Get("credential_id") {
				i = idx
				break
			}
		}
		if i < 0 {
			return "找不到此通行证。"
		}
		if r.URL.Path == "/admin/security/passkeys/rename" {
			name := strings.TrimSpace(r.PostForm.Get("name"))
			if name == "" || utf8.RuneCountInString(name) > 60 {
				return "请输入 1 至 60 个字符的名称。"
			}
			p.Passkeys[i].Name = name
			s.audit(u, "admin", "admin.passkey_rename", "", "")
		} else {
			if len(p.Passkeys) == 1 {
				return "必须保留至少一枚通行证。"
			}
			p.Passkeys = append(p.Passkeys[:i], p.Passkeys[i+1:]...)
			s.audit(u, "admin", "admin.passkey_remove", "", "")
		}
	}
	saveProfile(u, p)
	return ""
}
