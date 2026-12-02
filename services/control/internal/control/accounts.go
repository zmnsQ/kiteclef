package control

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"math/big"
	"regexp"
	"strings"
	"time"
)

var auditOperation = map[string]bool{"registerDevice": true, "rotateKey": true, "revokeKey": true, "replaceAcl": true, "issueAccessCode": true, "redeemAccessCode": true, "wakeDevice": true}

type auditEvent struct {
	ID      string `json:"id"`
	At      string `json:"at"`
	Action  string `json:"action"`
	Outcome string `json:"outcome"`
	Device  string `json:"device_id,omitempty"`
	Session string `json:"session_id,omitempty"`
}

func (s *Server) audit(u *unit, account, action, code, device string) {
	s.recordAudit(u, account, auditEvent{Action: action, Outcome: code, Device: device})
}
func (s *Server) recordAudit(u *unit, account string, entry auditEvent) {
	entry.ID, entry.At = uuid(), stamp(u.now)
	if entry.Outcome == "" {
		entry.Outcome = "ok"
	}
	until := after(u.now, 90*24*time.Hour)
	var ids []string
	u.get("audit_index", account, &ids)
	ids = append([]string{entry.ID}, ids...)
	if len(ids) > 512 {
		u.del("audit:"+account, ids[512])
		ids = ids[:512]
	}
	u.put("audit_index", account, ids, until)
	u.put("audit:"+account, entry.ID, entry, until)
	var recent []adminAudit
	u.get("admin", "recent", &recent)
	recent = append([]adminAudit{{Account: account, Actor: u.adminActor, auditEvent: entry}}, recent...)
	if len(recent) > 100 {
		recent = recent[:100]
	}
	u.put("admin", "recent", recent, until)
}
func (s *Server) auditSession(u *unit, sid string, z *session, action string) {
	owners := map[string]bool{}
	for _, id := range []string{z.viewer, z.host} {
		if p := s.peers[id]; p != nil && !owners[p.owner] {
			owners[p.owner] = true
			s.recordAudit(u, p.owner, auditEvent{Action: action, Device: id, Session: sid})
		}
	}
}
func (s *Server) auditPage(u *unit, owner, cursor string, limit int) M {
	var ids []string
	u.get("audit_index", owner, &ids)
	start := 0
	if cursor != "" {
		for start < len(ids) && ids[start] != cursor {
			start++
		}
		if start < len(ids) {
			start++
		}
	}
	items := []auditEvent{}
	out := M{}
	for _, id := range ids[start:] {
		var item auditEvent
		if !u.get("audit:"+owner, id, &item) {
			continue
		}
		if len(items) == limit {
			out["next_cursor"] = items[len(items)-1].ID
			break
		}
		items = append(items, item)
	}
	out["items"] = items
	return out
}

type invitation struct {
	Until        int64
	Spent        bool
	Prefix, Note string `json:",omitempty"`
}

var shortInvite = regexp.MustCompile(`^[A-Z0-9]{6}$`).MatchString

// Sampling uniformly from the six-place base-36 space preserves leading zeros.
// Reject single-class results so an auto-generated code always looks alphanumeric.
func randomRegistrationInvite() (string, error) {
	const space = 36 * 36 * 36 * 36 * 36 * 36
	for {
		n, err := rand.Int(rand.Reader, big.NewInt(space))
		if err != nil {
			return "", err
		}
		code := strings.ToUpper(n.Text(36))
		code = strings.Repeat("0", 6-len(code)) + code
		if strings.ContainsAny(code, "0123456789") && strings.ContainsAny(code, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") {
			return code, nil
		}
	}
}

func (s *Server) configuredInvite(key string) bool {
	for _, code := range s.cfg.InviteCodes {
		if subtle.ConstantTimeCompare([]byte(s.mac("registration:"+code)), []byte(key)) == 1 {
			return true
		}
	}
	return false
}

func (s *Server) invitation(u *unit, code string) (string, invitation, bool) {
	// Legacy invitations are longer and their original spelling is significant.
	if len(code) == 6 {
		code = strings.ToUpper(code)
	}
	key := s.mac("registration:" + code)
	var inv invitation
	if u.get("register_invite", key, &inv) {
		return key, inv, !inv.Spent && (inv.Until == 0 || inv.Until > u.now.Unix())
	}
	return key, inv, s.configuredInvite(key)
}
func (s *Server) accountPassword(ctx context.Context, o call, access string) result {
	select {
	case s.passwordSlots <- struct{}{}:
		defer func() { <-s.passwordSlots }()
	default:
		return fail("RATE_LIMITED")
	}
	register := o.op.ID == "registerAccount"
	email := strings.ToLower(strings.TrimSpace(str(o.data, "email")))
	var original account
	var actor string
	out := good(nil)
	e := s.transaction(ctx, func(u *unit) {
		if !rate(u, "password-ip:"+o.source, 30, time.Minute) {
			out = fail("RATE_LIMITED")
			return
		}
		if register {
			mode := s.registrationMode(u)
			if mode == "closed" {
				out = fail("FORBIDDEN")
				return
			}
			if mode == "invite" {
				if _, _, ok := s.invitation(u, str(o.data, "invite_code")); !ok {
					out = fail("FORBIDDEN")
					return
				}
			}
			return
		}
		f, ok := s.authorize(u, access)
		if !ok {
			out = fail("UNAUTHENTICATED")
			return
		}
		if f.GuestDevice != "" {
			out = fail("FORBIDDEN")
			return
		}
		actor = f.Account
		if !rate(u, "password-account:"+actor, 10, time.Minute) {
			out = fail("RATE_LIMITED")
			return
		}
		if !u.get("account_index", actor, &email) || !u.get("account", email, &original) || original.ID != actor {
			out = fail("UNAUTHENTICATED")
		}
	})
	if e != nil {
		return fail("UNAVAILABLE")
	}
	if out.code != "" {
		return out
	}
	pass := str(o.data, "password")
	if !register {
		if subtle.ConstantTimeCompare(original.Password, derive(str(o.data, "old_password"), original.Salt)) != 1 {
			if err := s.transaction(ctx, func(u *unit) { s.audit(u, actor, "password.change", "UNAUTHENTICATED", "") }); err != nil {
				return fail("UNAVAILABLE")
			}
			return fail("UNAUTHENTICATED")
		}
		pass = str(o.data, "new_password")
	}
	salt := random(16)
	digest := derive(pass, salt)
	e = s.transaction(ctx, func(u *unit) {
		var current account
		exists := u.get("account", email, &current)
		if register {
			mode := s.registrationMode(u)
			if mode == "closed" {
				out = fail("FORBIDDEN")
				return
			}
			var inviteKey string
			var invite invitation
			if mode == "invite" {
				var ok bool
				inviteKey, invite, ok = s.invitation(u, str(o.data, "invite_code"))
				if !ok {
					out = fail("FORBIDDEN")
					return
				}
			}
			if s.cfg.EmailSender != nil && !s.consumeEmailCode(u, email, str(o.data, "email_code")) {
				out = fail("FORBIDDEN")
				return
			}
			if exists {
				out = fail("CONFLICT")
				return
			}
			if inviteKey != "" {
				invite.Spent = true
				u.put("register_invite", inviteKey, invite, invite.Until)
			}
			actor = uuid()

			s.audit(u, actor, "register", "", "")
		} else {
			f, ok := s.authorize(u, access)
			if !ok || !exists || f.Account != actor || current.ID != actor || subtle.ConstantTimeCompare(current.Password, original.Password) != 1 {
				out = fail("UNAUTHENTICATED")
				return
			}
			s.revokeFamilies(u, actor)
			s.audit(u, actor, "password.change", "", "")
			out = good(M{"changed": true})
		}
		u.put("account", email, account{ID: actor, Salt: salt, Password: digest}, 0)
		u.put("account_index", actor, email, 0)
		if register {
			out = newAccountFamily(u, actor, "")
		}
	})
	if e != nil {
		return fail("UNAVAILABLE")
	}
	return out
}

func (s *Server) registrationMode(u *unit) string {
	mode := s.cfg.RegistrationMode
	u.get("settings", "registration_mode", &mode)
	return mode
}

func (s *Server) revokeFamilies(u *unit, owner string) {
	revokeLoginFactors(u, owner)
	for _, id := range u.keys("family") {
		var f family
		if u.get("family", id, &f) && f.Account == owner && !f.Revoked {
			f.Revoked = true
			u.put("family", id, f, f.Until)
			s.kickFamily(u, id)
		}
	}
}
