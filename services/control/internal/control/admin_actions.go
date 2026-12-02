package control

import (
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

func quotaFromForm(value string) (int, bool) {
	n, err := strconv.Atoi(value)
	return n, err == nil && n >= 0 && n <= 100000000
}

func (s *Server) adminWrite(u *unit, r *http.Request, salt, digest []byte, v *adminOverview) string {
	if strings.HasPrefix(r.URL.Path, "/admin/security/") {
		return s.adminSecurityWrite(u, r, v)
	}
	form := r.PostForm
	owner := form.Get("account_id")
	var a account
	var email string
	if r.URL.Path == "/admin/quota" || strings.HasPrefix(r.URL.Path, "/admin/accounts/") && r.URL.Path != "/admin/accounts/create" {
		if !validID(owner) || !u.get("account_index", owner, &email) || !u.get("account", email, &a) || a.ID != owner {
			return "找不到此账号，请刷新列表。"
		}
	}
	switch r.URL.Path {
	case "/admin/accounts/create":
		email = strings.ToLower(strings.TrimSpace(form.Get("email")))
		if s.wire.Schemas["RegisterAccount"].Validate(M{"email": email, "password": form.Get("password")}) != nil {
			return "请输入有效的电子邮箱和初始密码。"
		}
		if u.get("account", email, &a) {
			return "这个邮箱已注册。"
		}
		owner = uuid()
		if q := form.Get("limit"); q != "" {
			n, ok := quotaFromForm(q)
			if !ok {
				return "配额须为 0 到 100000000 之间的整数。"
			}
			u.put("quota", owner, n, 0)
		}
		u.put("account", email, account{ID: owner, Salt: salt, Password: digest}, 0)
		u.put("account_index", owner, email, 0)
		s.audit(u, owner, "account.create", "", "")
	case "/admin/quota":
		n, ok := quotaFromForm(form.Get("limit"))
		if !ok {
			return "配额须为 0 到 100000000 之间的整数。"
		}
		u.put("quota", owner, n, 0)
		s.audit(u, owner, "quota.update", "", "")
	case "/admin/accounts/status":
		switch form.Get("status") {
		case "disabled":
			a.Disabled = true
			s.revokeFamilies(u, owner)
			s.audit(u, owner, "account.disable", "", "")
		case "enabled":
			a.Disabled = false
			s.audit(u, owner, "account.enable", "", "")
		default:
			return "请选择启用或禁用。"
		}
		u.put("account", email, a, 0)
	case "/admin/accounts/password":
		a.Salt, a.Password = salt, digest
		u.put("account", email, a, 0)
		s.revokeFamilies(u, owner)
		s.audit(u, owner, "account.password_reset", "", "")
	case "/admin/accounts/revoke-sessions":
		s.revokeFamilies(u, owner)
		s.audit(u, owner, "account.sessions_revoke", "", "")
	case "/admin/devices/disconnect", "/admin/devices/revoke":
		id := form.Get("device_id")
		var row storedDevice
		if !validID(id) || !u.get("device", id, &row) {
			return "找不到此设备。"
		}
		if r.URL.Path == "/admin/devices/disconnect" {
			if s.peers[id] == nil {
				return "设备已离线。"
			}
			s.disconnect(u, s.peers[id], 1008)
			s.audit(u, row.Owner, "device.disconnect", "", id)
			return ""
		}
		row.Revoked = true
		var exp int64
		if row.GuestFamily != "" {
			var f family
			if !u.get("family", row.GuestFamily, &f) || f.Until <= u.now.Unix() {
				return "访客设备已过期。"
			}
			exp = f.Until
			f.Revoked = true
			u.put("family", f.ID, f, f.Until)
		}
		u.put("device", id, row, exp)
		s.invalidateDeviceCredentials(u, id)
		s.audit(u, row.Owner, "device.revoke", "", id)
	case "/admin/sessions/terminate":
		sid := form.Get("session_id")
		z := s.sessions[sid]
		if !validID(sid) || z == nil || z.expires <= u.now.Unix() {
			return "此会话已结束。"
		}
		s.recordAudit(u, "admin", auditEvent{Action: "session.terminate", Session: sid})
		// rd.v1 application close frames must be signed by the other device.
		// Existing endpoints tear down WebRTC on loss of their signaling link.
		for _, id := range []string{z.viewer, z.host} {
			if p := s.peers[id]; p != nil {
				u.onCommit(func() { p.closeReason = "session.close " + sid })
				s.disconnect(u, p, 1008)
			}
		}
		u.onCommit(func() { delete(s.sessions, sid) })
	case "/admin/settings/registration":
		mode := form.Get("mode")
		if mode != "invite" && mode != "closed" && mode != "open" {
			return "请选择有效的注册策略。"
		}
		u.put("settings", "registration_mode", mode, 0)
		s.audit(u, "admin", "registration.update", "", "")
	case "/admin/invites":
		if s.registrationMode(u) != "invite" {
			return "请先将注册策略切换为「仅邀请码」。"
		}
		var ttl time.Duration
		switch form.Get("duration") {
		case "", "24h":
			ttl = 24 * time.Hour
		case "7d":
			ttl = 7 * 24 * time.Hour
		case "30d":
			ttl = 30 * 24 * time.Hour
		default:
			return "有效期可选 24 小时、7 天或 30 天。"
		}
		note := strings.TrimSpace(form.Get("note"))
		if utf8.RuneCountInString(note) > 160 {
			return "备注最长为 160 个字符。"
		}
		custom := form.Get("code")
		if custom != "" && !shortInvite(custom) {
			return "指定的邀请码须为 6 位，只能使用大写字母 A–Z 和数字 0–9。"
		}
		code, message := s.issueInvite(u, custom, note, ttl)
		if message != "" {
			return message
		}
		v.NewCode = code
		s.audit(u, "admin", "invite.create", "", "")
	case "/admin/invites/revoke":
		key := form.Get("invite_id")
		inv, ok := s.liveInvites(u)[key]
		if !ok {
			return "邀请码已使用、过期或作废。"
		}
		inv.Spent = true
		u.put("register_invite", key, inv, inv.Until)
		s.audit(u, "admin", "invite.revoke", "", "")
	default:
		return "未知操作。"
	}
	return ""
}

func (s *Server) issueInvite(u *unit, custom, note string, ttl time.Duration) (string, string) {
	for range 16 {
		code := custom
		if code == "" {
			var err error
			code, err = randomRegistrationInvite()
			if err != nil {
				u.err = err
				return "", "暂时无法生成邀请码。"
			}
		}
		key := s.mac("registration:" + code)
		var existing invitation
		// A consumed or revoked code stays reserved through its original expiry.
		// Preconfigured codes and their spent records have no expiry.
		if s.configuredInvite(key) || u.get("register_invite", key, &existing) && (existing.Until == 0 || existing.Until > u.now.Unix()) {
			if custom != "" {
				return "", "该邀请码已被占用，请换一个。"
			}
			continue
		}
		inv := invitation{Until: after(u.now, ttl), Prefix: code[:2], Note: note}
		u.put("register_invite", key, inv, inv.Until)
		return code, ""
	}
	return "", "暂时无法分配邀请码，请重试。"
}

func (s *Server) liveInvites(u *unit) map[string]invitation {
	list := map[string]invitation{}
	for _, code := range s.cfg.InviteCodes {
		// Environment invitations have no expiry and use durable spent tombstones.
		chars := []rune(code)
		n := min(6, len(chars)-1)
		if shortInvite(code) {
			n = 2
		}
		list[s.mac("registration:"+code)] = invitation{Prefix: string(chars[:n]), Note: "部署时配置"}
	}
	for _, id := range u.keys("register_invite") {
		var inv invitation
		if !u.get("register_invite", id, &inv) {
			continue
		}
		if inv.Spent || inv.Until != 0 && inv.Until <= u.now.Unix() {
			delete(list, id)
			continue
		}
		if inv.Prefix == "" {
			inv.Prefix = "历史邀请码"
		}
		list[id] = inv
	}
	return list
}

type adminAccount struct {
	ID, Email            string
	Devices, Used, Quota int
	Disabled             bool
}
type adminDevice struct {
	device
	OwnerLabel, State string
	Online            bool
}
type adminSession struct{ ID, Viewer, Host, Path, Scopes, Remaining string }
type adminInvite struct{ ID, Prefix, Note, Expires string }
type adminOverview struct {
	Username                                                                  string
	Passkeys                                                                  []adminPasskey
	RecoveryCount                                                             int
	RecoveryCodes                                                             []string
	Section, CSRF, Period, Registration, Flash, Error, NewCode, Next, Cursor  string
	P2P, Relay, Unreported, Online, ActiveSessions, AccountTotal, DeviceTotal int
	Nodes                                                                     []M
	Devices                                                                   []adminDevice
	Accounts                                                                  []adminAccount
	Sessions                                                                  []adminSession
	Invites                                                                   []adminInvite
	Audit                                                                     []adminAudit
}

func (s *Server) adminRead(u *unit, cursor string, v *adminOverview) {
	v.Cursor = cursor
	switch v.Section {
	case "audit":
		u.get("admin", "recent", &v.Audit)
		return
	case "security":
		return
	case "registration":
		v.Registration = s.registrationMode(u)
		for id, inv := range s.liveInvites(u) {
			until := "长期有效"
			if inv.Until != 0 {
				until = stamp(time.Unix(inv.Until, 0))
			}
			v.Invites = append(v.Invites, adminInvite{id, inv.Prefix, inv.Note, until})
		}
		sort.Slice(v.Invites, func(i, j int) bool { return v.Invites[i].ID < v.Invites[j].ID })
		return
	case "nodes":
		v.Nodes = s.regions(u.now)
		return
	case "accounts", "devices":
	default:
		v.Section = "overview"
		v.Period = period(u.now)
		v.Registration = s.registrationMode(u)
		v.P2P = usage(u, "global_sessions", "p2p")
		v.Relay = usage(u, "global_sessions", "relay")
	}
	count := map[string]int{}
	names := map[string]string{}
	for _, id := range u.keys("device") {
		var row storedDevice
		if !u.get("device", id, &row) {
			continue
		}
		var owner string
		if row.GuestFamily != "" {
			var f family
			if !u.get("family", row.GuestFamily, &f) || f.Until <= u.now.Unix() {
				continue
			}
			owner = "匿名访客"
		} else if v.Section == "devices" {
			u.get("account_index", row.Owner, &owner)
		}
		names[id] = row.Name
		count[row.Owner]++
		d := adminDevice{device: row.device, OwnerLabel: owner, State: "离线"}
		if row.Revoked {
			d.State = "已吊销"
		} else if s.peers[id] != nil {
			d.State = "在线"
			d.Online = true
			v.Online++
		}
		v.DeviceTotal++
		if v.Section == "devices" {
			v.Devices = append(v.Devices, d)
		}
	}
	sort.Slice(v.Devices, func(i, j int) bool {
		a, b := v.Devices[i], v.Devices[j]
		if a.Name == b.Name {
			return a.ID < b.ID
		}
		return a.Name < b.Name
	})
	if v.Section != "devices" {
		ids := u.keys("account_index")
		sort.Strings(ids)
		v.AccountTotal = len(ids)
		pageSize := 100
		if v.Section == "overview" {
			pageSize = 4
		}
		for _, id := range ids {
			if id <= cursor {
				continue
			}
			if len(v.Accounts) == pageSize {
				v.Next = v.Accounts[pageSize-1].ID
				break
			}
			var email string
			var a account
			if u.get("account_index", id, &email) && u.get("account", email, &a) {
				v.Accounts = append(v.Accounts, adminAccount{ID: id, Email: email, Disabled: a.Disabled, Devices: count[id], Used: usage(u, "tickets", id), Quota: s.quota(u, id)})
			}
		}
	}
	if v.Section == "accounts" {
		return
	}
	for sid, z := range s.sessions {
		if z.expires <= u.now.Unix() {
			continue
		}
		if z.accept != "" {
			v.ActiveSessions++
		}
		var path string
		if !u.get("path", quotaKey(z.invite, u), &path) && z.answer != "" {
			v.Unreported++
		}
		if path == "" {
			path = "待上报"
		}
		scopes := strings.Join(z.granted, " · ")
		if scopes == "" {
			scopes = "待授权"
		}
		v.Sessions = append(v.Sessions, adminSession{sid, names[z.viewer], names[z.host], path, scopes, (time.Duration(z.expires-u.now.Unix()) * time.Second).String()})
	}
	sort.Slice(v.Sessions, func(i, j int) bool { return v.Sessions[i].ID < v.Sessions[j].ID })
}
