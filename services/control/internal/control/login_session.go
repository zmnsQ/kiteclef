package control

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"fmt"
	"math/big"
	"net/http"
	"sort"
	"strings"
	"time"
)

const sessionTTL = 30 * 24 * time.Hour

func newAccountFamily(u *unit, owner, trust string) result {
	f := family{ID: uuid(), Account: owner, TrustID: trust, Login: u.now.Unix(), Until: after(u.now, sessionTTL)}
	u.put("family", f.ID, f, f.Until)
	return issue(u, f)
}

type trustedLogin struct {
	ID, Owner, Digest, Name    string
	Created, LastUsed, Expires int64
}

func forgetTrust(u *unit, t trustedLogin) {
	u.del("trusted_login_devices", t.ID)
	u.del("login_trust_digest", t.Digest)
}

func trustByToken(u *unit, raw string) (trustedLogin, bool) {
	var t trustedLogin
	var id string
	ok := raw != "" && u.get("login_trust_digest", keyHash(raw), &id) && u.get("trusted_login_devices", id, &t) && t.Expires > u.now.Unix()
	return t, ok
}

func (s *Server) loginTrust(u *unit, owner string, tokens ...string) trustedLogin {
	for _, raw := range tokens {
		t, ok := trustByToken(u, raw)
		if !ok || t.Owner != owner {
			continue
		}
		t.LastUsed = u.now.Unix()
		u.put("trusted_login_devices", t.ID, t, t.Expires)
		return t
	}
	return trustedLogin{}
}

func (s *Server) manageTrust(u *unit, o call) result {
	if o.op.ID == "removeTrustedDevice" {
		var t trustedLogin
		if !u.get("trusted_login_devices", o.trustID, &t) || t.Owner != o.actor || t.Expires <= u.now.Unix() {
			return fail("NOT_FOUND")
		}
		forgetTrust(u, t)
		s.audit(u, o.actor, "login.device_forget", "", "")
		return good(nil)
	}
	list := []M{}
	for _, id := range u.keys("trusted_login_devices") {
		var t trustedLogin
		if u.get("trusted_login_devices", id, &t) && t.Owner == o.actor && t.Expires > u.now.Unix() {
			list = append(list, M{"id": id, "name": t.Name, "created_at": stamp(time.Unix(t.Created, 0)), "last_used_at": stamp(time.Unix(t.LastUsed, 0)), "expires_at": stamp(time.Unix(t.Expires, 0)), "current": id == o.auth.TrustID})
		}
	}
	sort.Slice(list, func(i, j int) bool { return str(list[i], "last_used_at") > str(list[j], "last_used_at") })
	return good(M{"devices": list})
}

func revokeLoginFactors(u *unit, owner string) {
	for _, id := range u.keys("trusted_login_devices") {
		var t trustedLogin
		if u.get("trusted_login_devices", id, &t) && t.Owner == owner {
			forgetTrust(u, t)
		}
	}
	var id string
	if u.get("account_login_challenge", owner, &id) {
		u.del("login_challenge", id)
		u.del("account_login_challenge", owner)
	}
}

type loginChallenge struct {
	Owner, Email, Device, Nonce, Digest, Pending string
	Until, Retry                                 int64
	Attempts                                     int
}

func throttled(seconds int64) result {
	return result{code: "RATE_LIMITED", body: M{"code": "RATE_LIMITED", "request_id": uuid(), "retry_after": max(1, seconds)}}
}

func challengeReply(id string, c loginChallenge, now int64) result {
	local, domain, _ := strings.Cut(c.Email, "@")
	masked := "***@" + domain
	if chars := []rune(local); len(chars) > 0 {
		masked = string(chars[0]) + masked
	}
	return result{status: 202, body: M{"challenge_id": id, "masked_email": masked, "mfa_required": true, "expires_in": max(1, c.Until-now), "retry_after": max(0, c.Retry-now)}}
}

func (s *Server) beginLoginChallenge(u *unit, o call, a account, email string) result {
	var id string
	var c loginChallenge
	if u.get("account_login_challenge", a.ID, &id) && u.get("login_challenge", id, &c) && c.Until > u.now.Unix() {
		if c.Pending != "" && c.Retry > u.now.Unix() {
			return throttled(c.Retry - u.now.Unix())
		}
		if c.Attempts < 5 && c.Digest != "" && c.Retry > u.now.Unix() {
			return challengeReply(id, c, u.now.Unix())
		}
	}
	var next int64
	if u.get("login_mail_cooldown", a.ID, &next) && next > u.now.Unix() {
		return throttled(next - u.now.Unix())
	}
	if id != "" {
		u.del("login_challenge", id)
	}
	id = uuid()
	c = loginChallenge{Pending: "reserved", Retry: after(u.now, codeCooldown), Owner: a.ID, Email: email, Device: str(o.data, "device_name"), Until: after(u.now, codeLifetime)}
	u.put("account_login_challenge", a.ID, id, c.Until)
	u.put("login_challenge", id, c, c.Until)
	return result{status: 202, body: M{"challenge_id": id}}
}

// Reserve before SMTP and publish only after delivery. A concurrent verification
// or administrative revocation can consume the challenge while mail is in flight.
func (s *Server) sendLoginCode(ctx context.Context, o call, initial bool) result {
	if s.cfg.LoginEmailSender == nil {
		return fail("UNAUTHENTICATED")
	}
	id := str(o.data, "challenge_id")
	nonce := token()
	var challenge loginChallenge
	out := good(nil)
	err := s.transaction(ctx, func(u *unit) {
		if !u.get("login_challenge", id, &challenge) || challenge.Until <= u.now.Unix() || challenge.Attempts >= 5 {
			out = fail("UNAUTHENTICATED")
			return
		}
		var next int64
		u.get("login_mail_cooldown", challenge.Owner, &next)
		if next > u.now.Unix() {
			out = throttled(next - u.now.Unix())
			return
		}
		retry := rateWait(u, "login-code-ip:"+o.source, 20, 10*time.Minute)
		if retry == 0 {
			retry = rateWait(u, "login-code-email:"+challenge.Owner, 10, time.Hour)
		}
		if retry == 0 {
			retry = rateWait(u, "login-code-global", 120, 10*time.Minute)
		}
		if retry > 0 {
			out = throttled(retry)
			return
		}
		challenge.Pending = nonce
		next = after(u.now, codeCooldown)
		challenge.Retry = next
		u.put("login_mail_cooldown", challenge.Owner, next, next)
		u.put("login_challenge", id, challenge, challenge.Until)
	})
	if err != nil {
		return fail("UNAVAILABLE")
	}
	if out.code != "" {
		return out
	}
	n, err := rand.Int(rand.Reader, big.NewInt(1000000))
	var code string
	if err == nil {
		code = fmt.Sprintf("%06d", n.Int64())
		mailCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		err = s.cfg.LoginEmailSender.SendCode(mailCtx, challenge.Email, code)
		cancel()
	}
	finish, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
	defer cancel()
	if dbErr := s.transaction(finish, func(u *unit) {
		var c loginChallenge
		if !u.get("login_challenge", id, &c) || c.Pending != nonce || c.Until <= u.now.Unix() || c.Attempts >= 5 {
			out = fail("UNAUTHENTICATED")
			return
		}
		c.Pending = ""
		if err != nil {
			u.del("login_mail_cooldown", c.Owner)
			u.put("login_challenge", id, c, c.Until)
			out = fail("UNAVAILABLE")
			return
		}
		c.Nonce = nonce
		c.Digest = s.emailDigest("login:"+nonce, c.Email, code)
		c.Until = after(u.now, codeLifetime)
		c.Retry = after(u.now, codeCooldown)
		u.put("login_mail_cooldown", c.Owner, c.Retry, c.Retry)
		u.put("login_challenge", id, c, c.Until)
		u.put("account_login_challenge", c.Owner, id, c.Until)
		if initial {
			out = challengeReply(id, c, u.now.Unix())
		} else {
			out = result{status: 202, body: M{"retry_after": 60, "expires_in": 600}}
		}
	}); dbErr != nil {
		return fail("UNAVAILABLE")
	}
	return out
}

func (s *Server) verifyLoginCode(u *unit, o call) result {
	id := str(o.data, "challenge_id")
	var c loginChallenge
	var a account
	if s.cfg.LoginEmailSender == nil || !u.get("login_challenge", id, &c) || c.Until <= u.now.Unix() || c.Attempts >= 5 || c.Digest == "" || !u.get("account", c.Email, &a) || a.Disabled || a.ID != c.Owner {
		return fail("UNAUTHENTICATED")
	}
	if !hmac.Equal([]byte(c.Digest), []byte(s.emailDigest("login:"+c.Nonce, c.Email, str(o.data, "email_code")))) {
		c.Attempts++
		u.put("login_challenge", id, c, c.Until)
		return fail("UNAUTHENTICATED")
	}
	u.del("login_challenge", id)
	u.del("account_login_challenge", c.Owner)
	u.del("login_mail_cooldown", c.Owner)
	var raw, trustID string
	if remember, _ := o.data["remember_device"].(bool); remember {
		name := strings.TrimSpace(str(o.data, "device_name"))
		if name == "" {
			name = c.Device
		}
		if name == "" {
			name = "已信任设备"
		}
		raw = token()
		trustID = uuid()
		t := trustedLogin{ID: trustID, Owner: c.Owner, Name: name, Digest: keyHash(raw), Created: u.now.Unix(), LastUsed: u.now.Unix(), Expires: after(u.now, sessionTTL)}
		u.put("trusted_login_devices", trustID, t, t.Expires)
		u.put("login_trust_digest", t.Digest, trustID, t.Expires)
	}
	out := newAccountFamily(u, c.Owner, trustID)
	if raw != "" {
		out.body.(M)["trust_token"] = raw
	}
	s.audit(u, c.Owner, "login", "", "")
	return out
}

func (s *Server) logoutAccount(u *unit, o call) result {
	var c credential
	var f family
	if raw := str(o.data, "refresh_token"); raw != "" && u.get("refresh", keyHash(raw), &c) && u.get("family", c.Family, &f) {
		f.Revoked = true
		u.put("family", f.ID, f, f.Until)
		s.kickFamily(u, f.ID)
	}
	if forget, _ := o.data["forget_device"].(bool); forget {
		t, ok := trustByToken(u, str(o.data, "trust_token"))
		if !ok && f.TrustID != "" {
			ok = u.get("trusted_login_devices", f.TrustID, &t)
		}
		if ok && (f.Account == "" || f.Account == t.Owner) {
			forgetTrust(u, t)
		}
	}
	return good(nil)
}

func (s *Server) readSessionCookies(w http.ResponseWriter, r *http.Request, o *call) bool {
	switch o.op.ID {
	case "login", "registerAccount", "verifyLoginCode", "refresh", "logout":
	default:
		return true
	}
	if !s.adminOrigin(r) {
		s.sendHTTP(w, fail("FORBIDDEN"))
		return false
	}
	if cookie, e := r.Cookie("kc_device_trust"); e == nil {
		o.trustCookie = cookie.Value
	}
	if o.op.ID != "refresh" && o.op.ID != "logout" {
		return true
	}
	// Native clients can supply explicit credentials. Never mix an unguarded
	// body credential with an ambient browser credential on logout.
	_, explicitRefresh := o.data["refresh_token"]
	_, explicitTrust := o.data["trust_token"]
	refreshCookie, err := r.Cookie("kc_refresh")
	needsRefreshCookie := !explicitRefresh && err == nil
	needsTrustCookie := o.op.ID == "logout" && o.data["forget_device"] == true && !explicitTrust && o.trustCookie != ""
	if needsRefreshCookie || needsTrustCookie {
		if len(r.Header.Values("X-Kiteclef-Auth")) != 1 || r.Header.Get("X-Kiteclef-Auth") != "1" || r.Header.Get("Origin") == "" {
			s.sendHTTP(w, fail("FORBIDDEN"))
			return false
		}
		if needsRefreshCookie {
			o.data["refresh_token"] = refreshCookie.Value
		}
		if needsTrustCookie {
			o.data["trust_token"] = o.trustCookie
		}
	}
	return true
}

func (s *Server) writeSessionCookies(w http.ResponseWriter, r *http.Request, o call, out result) {
	set := func(name, value string) {
		age := int(sessionTTL.Seconds())
		if value == "" {
			age = -1
		}
		http.SetCookie(w, &http.Cookie{Name: name, Value: value, Path: "/", HttpOnly: true, Secure: s.secureWeb(r), SameSite: http.SameSiteStrictMode, MaxAge: age})
	}
	switch o.op.ID {
	case "refresh", "registerAccount", "login", "verifyLoginCode":
		body, _ := out.body.(M)
		if raw := str(body, "refresh_token"); out.code == "" && raw != "" && body["user"] != nil {
			set("kc_refresh", raw)
		}
		if raw := str(body, "trust_token"); out.code == "" && raw != "" {
			set("kc_device_trust", raw)
		}
		if o.op.ID == "refresh" && out.code == "UNAUTHENTICATED" {
			set("kc_refresh", "")
		}
	case "logout":
		if out.code == "" {
			set("kc_refresh", "")
			if o.data["forget_device"] == true {
				set("kc_device_trust", "")
			}
		}
	}
}
