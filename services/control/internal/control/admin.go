package control

import (
	"crypto/subtle"
	_ "embed"
	"fmt"
	"html/template"
	"net"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"time"
)

//go:embed admin.html
var adminHTML string
var dashboard = template.Must(template.New("admin").Parse(adminHTML))

type adminAudit struct {
	Account string
	auditEvent
}
type adminAccount struct {
	ID, Email   string
	Used, Quota int
}
type adminOverview struct {
	CSRF, Period, Registration, Flash, NewCode, Next string
	P2P, Relay, Unreported, Online                   int
	DirectPercent, RelayPercent                      string
	Nodes                                            []M
	Devices                                          []device
	Accounts                                         []adminAccount
	Audit                                            []adminAudit
}

func (s *Server) installAdmin() {
	s.mux.HandleFunc("GET /admin", s.admin)
	s.mux.HandleFunc("POST /admin/quota", s.admin)
	s.mux.HandleFunc("POST /admin/invites", s.admin)
}
func (s *Server) admin(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
	if s.cfg.AdminToken == "" {
		http.NotFound(w, r)
		return
	}
	name, pass, ok := r.BasicAuth()
	if !ok || name != "admin" || subtle.ConstantTimeCompare([]byte(keyHash(pass)), []byte(keyHash(s.cfg.AdminToken))) != 1 {
		w.Header().Set("WWW-Authenticate", `Basic realm="Remote Desktop Admin", charset="UTF-8"`)
		http.Error(w, "需要管理员凭据", 401)
		return
	}
	cookie, err := r.Cookie("rd_admin_csrf")
	csrf := ""
	if err == nil && len(cookie.Value) == 43 && !containsInvalidToken(cookie.Value) {
		csrf = cookie.Value
	}
	if r.Method == "POST" {
		r.Body = http.MaxBytesReader(w, r.Body, 8192)
		if r.ParseForm() != nil || csrf == "" || subtle.ConstantTimeCompare([]byte(s.mac("admin-csrf:"+csrf)), []byte(r.PostForm.Get("csrf"))) != 1 {
			http.Error(w, "操作校验失败，请刷新页面", 403)
			return
		}
		if origin := r.Header.Get("Origin"); origin != "" {
			u, e := url.Parse(origin)
			if e != nil || u.Host != r.Host {
				http.Error(w, "来源不匹配", 403)
				return
			}
		}
	} else if csrf == "" {
		csrf = token()
		// Caddy terminates TLS in production; it overwrites the scheme header.
		remote, _, _ := net.SplitHostPort(r.RemoteAddr)
		proxy := fromTunnelSocket(r) || s.cfg.TrustedProxy != "" && remote == s.cfg.TrustedProxy
		secure := r.TLS != nil || proxy && r.Header.Get("X-Forwarded-Proto") == "https"
		http.SetCookie(w, &http.Cookie{Name: "rd_admin_csrf", Value: csrf, Path: "/admin", SameSite: http.SameSiteStrictMode, HttpOnly: true, Secure: secure, MaxAge: 3600})
	}
	cursor := r.URL.Query().Get("cursor")
	if cursor != "" && !validID(cursor) {
		http.Error(w, "账号分页游标无效", 400)
		return
	}
	v := adminOverview{CSRF: s.mac("admin-csrf:" + csrf)}
	var bad bool
	e := s.transaction(r.Context(), func(u *unit) {
		if r.Method == "POST" {
			switch r.URL.Path {
			case "/admin/quota":
				owner := r.PostForm.Get("account_id")
				n, err := strconv.Atoi(r.PostForm.Get("limit"))
				var email string
				if !validID(owner) || err != nil || n < 0 || n > 100000000 || !u.get("account_index", owner, &email) {
					bad = true
					return
				}
				u.put("quota", owner, n, 0)
				s.audit(u, owner, "quota.update", "", "")
				v.Flash = "配额已更新"
			case "/admin/invites":
				if s.cfg.RegistrationMode != "invite" {
					bad = true
					return
				}
				v.NewCode = token()
				until := after(u.now, 24*time.Hour)
				u.put("register_invite", s.mac("registration:"+v.NewCode), invitation{Until: until}, until)
				s.audit(u, "admin", "invite.create", "", "")
			}
		}
		v.Period = period(u.now)
		v.Registration = s.cfg.RegistrationMode
		v.Nodes = s.regions(u.now)
		v.P2P = usage(u, "global_sessions", "p2p")
		v.Relay = usage(u, "global_sessions", "relay")
		v.DirectPercent, v.RelayPercent = "—", "—"
		if total := v.P2P + v.Relay; total > 0 {
			v.DirectPercent = fmt.Sprintf("%.1f%%", 100*float64(v.P2P)/float64(total))
			v.RelayPercent = fmt.Sprintf("%.1f%%", 100*float64(v.Relay)/float64(total))
		}
		for _, z := range s.sessions {
			if z.expires > u.now.Unix() && z.answer != "" {
				var path string
				if !u.get("path", quotaKey(z.invite, u), &path) {
					v.Unreported++
				}
			}
		}
		for id := range s.peers {
			if d, exists := deviceBy(u, id); exists && !d.Revoked {
				v.Devices = append(v.Devices, d)
			}
		}
		sort.Slice(v.Devices, func(i, j int) bool { return v.Devices[i].Name < v.Devices[j].Name })
		v.Online = len(v.Devices)
		ids := u.keys("account_index")
		sort.Strings(ids)
		for _, id := range ids {
			if id <= cursor {
				continue
			}
			if len(v.Accounts) == 100 {
				v.Next = v.Accounts[len(v.Accounts)-1].ID
				break
			}
			var email string
			if u.get("account_index", id, &email) {
				v.Accounts = append(v.Accounts, adminAccount{id, email, usage(u, "tickets", id), s.quota(u, id)})
			}
		}
		u.get("admin", "recent", &v.Audit)
	})
	if e != nil {
		http.Error(w, "存储暂不可用", 503)
		return
	}
	if bad {
		http.Error(w, "无效的操作或账号", 400)
		return
	}
	if r.Method == "POST" && r.URL.Path == "/admin/quota" {
		http.Redirect(w, r, "/admin", http.StatusSeeOther)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_ = dashboard.Execute(w, v)
}
func containsInvalidToken(s string) bool {
	v, e := b64.DecodeString(s)
	return e != nil || len(v) != 32
}
