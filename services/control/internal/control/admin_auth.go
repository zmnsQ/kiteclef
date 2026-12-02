package control

import (
	"crypto/hmac"
	"crypto/subtle"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const adminSessionTTL = 12 * time.Hour
const adminAttempts = 8

func (s *Server) adminHeaders(w http.ResponseWriter) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Content-Security-Policy", "default-src 'none'; style-src 'self'; script-src 'self'; connect-src 'self'; img-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Referrer-Policy", "same-origin")
}

func (s *Server) adminCookie(w http.ResponseWriter, r *http.Request, name, value string, seconds int) {
	http.SetCookie(w, &http.Cookie{Name: name, Value: value, MaxAge: seconds, Path: "/admin", Secure: s.secureWeb(r), HttpOnly: true, SameSite: http.SameSiteStrictMode})
}

func cookieValue(r *http.Request, name string) string {
	c, err := r.Cookie(name)
	if err != nil {
		return ""
	}
	return c.Value
}

func containsInvalidToken(value string) bool {
	v, err := b64.DecodeString(value)
	return err != nil || len(v) != 32
}

func (s *Server) adminOrigin(r *http.Request) bool {
	if r.Header.Get("Sec-Fetch-Site") == "cross-site" {
		return false
	}
	v := r.Header.Values("Origin")
	if len(v) == 0 {
		return true
	}
	if len(v) != 1 {
		return false
	}
	o, err := url.Parse(v[0])
	scheme := "http"
	if s.secureWeb(r) {
		scheme = "https"
	}
	return err == nil && o.Scheme == scheme && strings.EqualFold(o.Host, r.Host) && o.User == nil && o.Path == "" && o.RawQuery == "" && !o.ForceQuery && o.Fragment == ""
}

func (s *Server) readAdminForm(w http.ResponseWriter, r *http.Request) bool {
	if !s.adminOrigin(r) {
		http.Error(w, "请求来源不匹配，请重新打开管理后台。", 403)
		return false
	}
	r.Body = http.MaxBytesReader(w, r.Body, 8192)
	if r.ParseForm() != nil {
		http.Error(w, "表单无效或过长。", 400)
		return false
	}
	return true
}

func (s *Server) adminSignature(payload string) string {
	return s.mac("admin-session/v1:" + payload)
}

func (s *Server) activeAdminSession(u *unit, raw string) bool {
	parts := strings.Split(raw, ".")
	if len(parts) != 3 || containsInvalidToken(parts[0]) || !hmac.Equal([]byte(parts[2]), []byte(s.adminSignature(parts[0]+"."+parts[1]))) {
		return false
	}
	exp, err := strconv.ParseInt(parts[1], 10, 64)
	var stored int64
	return err == nil && exp > u.now.Unix() && u.get("admin_session", keyHash(raw), &stored) && exp == stored
}

// Both authentication methods share the trusted transport's per-source failure budget.
func (s *Server) adminCredential(u *unit, source, name, password string) int {
	key := "admin-login:" + keyHash(source)
	var c counter
	if u.get("rate", key, &c) && c.Until > u.now.Unix() && c.N >= adminAttempts {
		return http.StatusTooManyRequests
	}
	matches := subtle.ConstantTimeCompare([]byte(keyHash(password)), []byte(keyHash(s.cfg.AdminToken)))
	if matches != 1 || name != "admin" {
		rate(u, key, adminAttempts, 10*time.Minute)
		return http.StatusUnauthorized
	}
	return http.StatusOK
}

func (s *Server) loginPage(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(status)
	_ = adminTemplates.ExecuteTemplate(w, "admin_login.html", adminStep{Error: msg})
}

func (s *Server) setAdminNotice(w http.ResponseWriter, r *http.Request, kind string) {
	s.adminCookie(w, r, "rd_admin_notice", kind+"."+s.mac("admin-notice:"+kind), 60)
}
func (s *Server) takeAdminNotice(w http.ResponseWriter, r *http.Request) string {
	raw := cookieValue(r, "rd_admin_notice")
	if raw == "" {
		return ""
	}
	s.adminCookie(w, r, "rd_admin_notice", "", -1)
	kind, sig, ok := strings.Cut(raw, ".")
	if !ok || !hmac.Equal([]byte(sig), []byte(s.mac("admin-notice:"+kind))) {
		return ""
	}
	switch kind {
	case "login":
		return "身份验证完成，已登录超级管理后台。"
	case "logout":
		return "已安全退出管理后台。"
	case "security/passkey":
		return "已添加通行证。"
	default:
		return adminRoutes["/admin/"+kind].success
	}
}
