package control

import (
	"crypto/hmac"
	"embed"
	"html/template"
	"net/http"
	"strings"
)

//go:embed admin.html admin_login.html admin_setup.html
var adminFiles embed.FS

//go:embed admin.css
var adminCSS string

//go:embed admin.js
var adminJS string
var adminTemplates = template.Must(template.New("").ParseFS(adminFiles, "*.html"))

type adminAudit struct {
	Account string
	Actor   string `json:",omitempty"`
	auditEvent
}

var adminRoutes = map[string]struct{ section, success string }{
	"/admin/security/password":        {"security", "管理员密码已更新，其他浏览器已退出。"},
	"/admin/security/recovery":        {"security", "请保存新的应急恢复码，之前的恢复码已失效。"},
	"/admin/security/passkeys/rename": {"security", "通行证名称已更新。"},
	"/admin/security/passkeys/remove": {"security", "通行证已移除。"},
	"/admin/quota":                    {"accounts", "月度中转配额已更新。"},
	"/admin/accounts/create":          {"accounts", "账号已创建。"},
	"/admin/accounts/status":          {"accounts", "账号状态已更新。"},
	"/admin/accounts/password":        {"accounts", "密码已重置，原登录会话已撤销。"},
	"/admin/accounts/revoke-sessions": {"accounts", "账号已从所有设备下线。"},
	"/admin/devices/disconnect":       {"devices", "设备已断开。"},
	"/admin/devices/revoke":           {"devices", "设备已吊销。"},
	"/admin/sessions/terminate":       {"devices", "远控会话已终止。"},
	"/admin/settings/registration":    {"registration", "注册策略已生效。"},
	"/admin/invites":                  {"registration", "请复制本次邀请码，离开本页后仅显示前缀。"},
	"/admin/invites/revoke":           {"registration", "邀请码已作废。"},
}

func (s *Server) installAdmin() {
	s.installAdminSecurity()
	s.mux.HandleFunc("GET /admin", s.admin)
	s.mux.HandleFunc("GET /admin/login", s.adminLogin)
	s.mux.HandleFunc("POST /admin/login", s.adminLogin)
	s.mux.HandleFunc("POST /admin/logout", s.admin)
	s.mux.HandleFunc("GET /admin/style.css", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/css; charset=utf-8")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		_, _ = w.Write([]byte(adminCSS))
	})
	for path := range adminRoutes {
		s.mux.HandleFunc("POST "+path, s.admin)
	}
}

func wantsAdminHTML(r *http.Request) bool {
	for _, item := range strings.Split(strings.ToLower(r.Header.Get("Accept")), ",") {
		media, _, _ := strings.Cut(item, ";")
		if strings.TrimSpace(media) == "text/html" {
			return true
		}
	}
	return false
}

func (s *Server) denyAdmin(w http.ResponseWriter, r *http.Request, status int) {
	if status == 429 {
		w.Header().Set("Retry-After", "600")
		s.loginPage(w, status, "尝试次数过多，请在十分钟后重试。")
		return
	}
	if wantsAdminHTML(r) {
		s.loginPage(w, 401, "")
		return
	}
	w.Header().Set("WWW-Authenticate", `Basic realm="Remote Desktop Admin", charset="UTF-8"`)
	http.Error(w, "需要管理员凭据", 401)
}

func (s *Server) admin(w http.ResponseWriter, r *http.Request) {
	s.adminHeaders(w)
	session := cookieValue(r, "rd_admin_session")
	name, password, basic := r.BasicAuth()
	status := http.StatusUnauthorized
	var profile adminProfile
	next := ""
	if err := s.transaction(r.Context(), func(u *unit) {
		profile = readProfile(u)
		if !profile.Initialized && s.cfg.AdminToken == "" {
			status = 404
			return
		}
		if flow, ok := s.readFlow(u, r, profile); ok {
			next = flow.page()
			return
		}
		if profile.Initialized && s.activeAdminSession(u, session) {
			status = 200
			basic = false
			return
		}
		legacy := (r.URL.Path == "/admin" && r.URL.Query().Get("section") == "") || r.URL.Path == "/admin/quota" || r.URL.Path == "/admin/invites"
		if basic && legacy && !profile.Initialized && !wantsAdminHTML(r) {
			status = s.adminCredential(u, s.requestSource(r), name, password)
		}
	}); err != nil {
		http.Error(w, "存储暂不可用", 503)
		return
	}
	if next != "" {
		http.Redirect(w, r, next, 303)
		return
	}
	if status == 404 {
		http.NotFound(w, r)
		return
	}
	if status != 200 {
		s.denyAdmin(w, r, status)
		return
	}
	csrf := cookieValue(r, "rd_admin_csrf")
	if containsInvalidToken(csrf) {
		csrf = ""
	}
	if r.Method != http.MethodPost && csrf == "" {
		csrf = token()
		s.adminCookie(w, r, "rd_admin_csrf", csrf, int(adminSessionTTL.Seconds()))
	}
	binding := "basic"
	if !basic {
		binding = keyHash(session)
	}
	v := adminOverview{Section: r.URL.Query().Get("section"), CSRF: s.mac("admin-csrf:" + binding + ":" + csrf)}
	cursor := r.URL.Query().Get("cursor")
	if cursor != "" && !validID(cursor) {
		http.Error(w, "账号分页游标无效", 400)
		return
	}
	action := adminRoutes[r.URL.Path]
	post := r.Method == http.MethodPost
	var salt, digest []byte
	if post {
		if !s.readAdminForm(w, r) {
			return
		}
		if csrf == "" || !hmac.Equal([]byte(r.PostForm.Get("csrf")), []byte(v.CSRF)) {
			http.Error(w, "操作校验失败，请刷新页面。", 403)
			return
		}
		v.Section = action.section
		if r.URL.Path == "/admin/accounts/create" || r.URL.Path == "/admin/accounts/password" {
			pass := r.PostForm.Get("password")
			if s.wire.Schemas["PasswordChange"].Validate(M{"old_password": "_", "new_password": pass}) != nil {
				v.Error = "密码须为 12 至 256 个字符。"
			} else {
				select {
				case s.passwordSlots <- struct{}{}:
					salt = random(16)
					digest = derive(pass, salt)
					<-s.passwordSlots
				default:
					http.Error(w, "正在处理其他密码请求，请稍后重试。", 429)
					return
				}
			}
		}
	}
	logout := post && r.URL.Path == "/admin/logout"
	redirect := false
	err := s.transaction(r.Context(), func(u *unit) {
		profile = readProfile(u)
		if basic && profile.Initialized {
			status = 401
			return
		}
		if !basic && !s.activeAdminSession(u, session) {
			status = 401
			return
		}
		u.adminActor = profile.Username
		if basic {
			u.adminActor = "admin"
		}
		if logout {
			if session != "" {
				u.del("admin_session", keyHash(session))
			}
			s.audit(u, "admin", "admin.logout", "", "")
			return
		}
		if post && v.Error == "" {
			v.Error = s.adminWrite(u, r, salt, digest, &v)
			if v.Error == "" {
				v.Flash = action.success
				if v.NewCode == "" && len(v.RecoveryCodes) == 0 {
					redirect = true
					return
				}
			}
		}
		if post && len(v.RecoveryCodes) > 0 {
			profile = readProfile(u)
		}
		v.Username = "admin"
		if profile.Initialized {
			v.Username = profile.Username
			v.Passkeys = profile.Passkeys
			v.RecoveryCount = len(profile.RecoveryHashes)
		}
		s.adminRead(u, cursor, &v)
	})
	if err != nil {
		http.Error(w, "存储暂不可用，请稍后重试。", 503)
		return
	}
	if status == 401 {
		s.denyAdmin(w, r, status)
		return
	}
	if logout {
		for _, n := range []string{"rd_admin_session", "rd_admin_csrf"} {
			s.adminCookie(w, r, n, "", -1)
		}
		s.setAdminNotice(w, r, "logout")
		http.Redirect(w, r, "/admin/login", 303)
		return
	}
	if redirect {
		s.setAdminNotice(w, r, strings.TrimPrefix(r.URL.Path, "/admin/"))
		dest := "/admin?section=" + action.section
		if basic {
			dest = "/admin"
		}
		http.Redirect(w, r, dest, 303)
		return
	}
	if notice := s.takeAdminNotice(w, r); !post && notice != "" {
		v.Flash = notice
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if v.Error != "" {
		w.WriteHeader(400)
	}
	_ = adminTemplates.ExecuteTemplate(w, "admin.html", v)
}
