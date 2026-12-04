package control

import (
	"crypto/hmac"
	"crypto/sha1" // TURN REST credentials use HMAC-SHA1, as required by coturn.
	"encoding/base64"
	"fmt"
	"strings"
	"time"
)

const invitationWindow = 5 * time.Minute

type pending struct {
	from, mid, ufrag string
	raw              []byte
	expiry           time.Time
}
type session struct {
	usesACL                                           bool
	viewer, host, mode, invite, accept, offer, answer string
	generation                                        int
	expires                                           int64
	requested, granted                                []string
	ice                                               map[string]map[string]string
	pending                                           []pending
}

func (z *session) pruneCandidates(now time.Time) {
	out := z.pending[:0]
	for _, c := range z.pending {
		if c.expiry.After(now) {
			out = append(out, c)
		}
	}
	z.pending = out
}
func cloneSession(old *session) *session {
	z := *old
	z.pending = append([]pending(nil), old.pending...)
	z.ice = map[string]map[string]string{}
	for k, v := range old.ice {
		z.ice[k] = v
	}
	return &z
}
func expiry(s string, now time.Time, max time.Duration) (int64, bool) {
	v, e := time.Parse("2006-01-02T15:04:05Z", s)
	return v.Unix(), e == nil && v.After(now) && !v.After(now.Add(max))
}
func (s *Server) invite(u *unit, p *peer, dest string, f M, sid, digest string) (*session, string) {
	if p.guestUntil != 0 {
		return nil, "FORBIDDEN"
	}
	body := f["payload"].(M)
	// Keep a pending invitation alive long enough for the recipient to review
	// the requested capabilities and complete any OS permission prompts.
	until, ok := expiry(str(body, "expires_at"), u.now, invitationWindow)
	if !ok {
		return nil, "EXPIRED"
	}
	var spent bool
	if u.get("sid", sid, &spent) {
		return nil, "CONFLICT"
	}
	if !rate(u, "invite:"+p.id, 30, time.Minute) {
		return nil, "RATE_LIMITED"
	}
	host, exists := deviceBy(u, dest)
	if !exists || host.Revoked {
		return nil, "FORBIDDEN"
	}
	requested := stringsOf(body["scopes"])
	var guestFamily string
	guestHost := u.get("guest_device", dest, &guestFamily)
	if guestHost && (str(body, "grant_id") == "" || str(body, "mode") != "builtin.rtc" || !includes(requested, "view") || !subset(requested, guestScopes)) {
		return nil, "FORBIDDEN"
	}
	crossAccount := p.owner != host.Owner
	allowed := scopesFor(readACL(u, dest), p.id)
	usesACL := crossAccount && allowed != nil
	var g grant
	if gid := str(body, "grant_id"); gid != "" {
		if !u.get("grant", gid, &g) || g.Spent || g.Until <= u.now.Unix() || g.Viewer != p.id || g.Host != dest || !subset(requested, g.Scopes) {
			return nil, "FORBIDDEN"
		}
		if usesACL && !subset(requested, allowed) {
			return nil, "FORBIDDEN"
		}
	} else if crossAccount {
		// Directory visibility and existing ACLs do not establish fresh consent.
		return nil, "FORBIDDEN"
	}
	if s.peers[dest] == nil {
		return nil, "DEVICE_OFFLINE"
	}
	if guestHost {
		for _, active := range s.sessions {
			if active.host == dest && active.expires > u.now.Unix() {
				return nil, "CONFLICT"
			}
		}
		until = min(until, s.peers[dest].guestUntil)
	}
	if g.ID != "" {
		g.Spent = true
		u.put("grant", g.ID, g, g.Until)
	}
	// Never recycle a live sid, including following a transport disconnect.
	u.put("sid", sid, true, after(u.now, 2*time.Hour))
	return &session{
		usesACL: usesACL,
		viewer:  p.id, host: dest, mode: str(body, "mode"), invite: digest,
		generation: 1, requested: requested, expires: until,
		ice: make(map[string]map[string]string),
	}, ""
}

// sdpICE checks BUNDLE, SHA-256 transport identity and ICE ufrags for every active MID.
// The endpoints also verify the presented DTLS certificate before opening any capability.
func sdpICE(text, fp string) (map[string]string, bool) {
	type section struct {
		mid, fp, uf string
		active      bool
	}
	var media []section
	global := section{}
	curr := &global
	group := map[string]bool{}
	for _, line := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		if strings.HasPrefix(line, "m=") {
			f := strings.Fields(line)
			if len(f) < 4 {
				return nil, false
			}
			active := f[1] != "0"
			if active && !strings.Contains(f[2], "TLS") {
				return nil, false
			}
			media = append(media, section{active: active})
			curr = &media[len(media)-1]
			continue
		}
		switch {
		case strings.HasPrefix(line, "a=group:BUNDLE "):
			for _, m := range strings.Fields(strings.TrimPrefix(line, "a=group:BUNDLE ")) {
				group[m] = true
			}
		case strings.HasPrefix(line, "a=mid:"):
			curr.mid = strings.TrimPrefix(line, "a=mid:")
		case strings.HasPrefix(line, "a=ice-ufrag:"):
			curr.uf = strings.TrimPrefix(line, "a=ice-ufrag:")
		case strings.HasPrefix(line, "a=fingerprint:"):
			v := strings.Fields(strings.TrimPrefix(line, "a=fingerprint:"))
			if len(v) != 2 || !strings.EqualFold(v[0], "sha-256") || strings.ToLower(strings.ReplaceAll(v[1], ":", "")) != fp {
				return nil, false
			}
			curr.fp = fp
		}
	}
	out := map[string]string{}
	for _, m := range media {
		if !m.active {
			continue
		}
		if m.fp == "" {
			m.fp = global.fp
		}
		if m.uf == "" {
			m.uf = global.uf
		}
		if !group[m.mid] || m.mid == "" || m.fp != fp || m.uf == "" || out[m.mid] != "" {
			return nil, false
		}
		out[m.mid] = m.uf
	}
	return out, len(out) > 0
}
func (s *Server) relayPeer(u *unit, p *peer, f M, raw []byte, digest string) string {
	typ, sid, dest := str(f, "type"), str(f, "sid"), str(f, "to")
	gen := integer(f, "generation")
	b := f["payload"].(M)
	dst := s.peers[dest]
	if dest == p.id {
		return "FORBIDDEN"
	}
	if typ == "session.invite" {
		z, code := s.invite(u, p, dest, f, sid, digest)
		if code != "" {
			return code
		}
		s.auditSession(u, sid, z, typ)
		u.onCommit(func() { s.sessions[sid] = z; s.enqueue(dst, raw) })
		return ""
	}
	old := s.sessions[sid]
	if old == nil || old.expires <= u.now.Unix() {
		return "EXPIRED"
	}
	if !(p.id == old.viewer && dest == old.host || p.id == old.host && dest == old.viewer) {
		return "FORBIDDEN"
	}
	if dst == nil {
		return "DEVICE_OFFLINE"
	}
	restart := typ == "rtc.offer" && gen == old.generation+1 && p.id == old.viewer && old.answer != ""
	if gen != old.generation && !restart {
		return "STALE_GENERATION"
	}
	z := cloneSession(old)
	z.pruneCandidates(u.now)
	forward := true
	closing := false
	var flush [][]byte
	switch typ {
	case "session.reject", "session.accept":
		if p.id != z.host || z.accept != "" || str(b, "invite_hash") != z.invite {
			return "CONFLICT"
		}
		if typ == "session.reject" {
			s.auditSession(u, sid, z, typ)
			closing = true
			break
		}
		g := stringsOf(b["granted"])
		if !subset(g, z.requested) || str(b, "mode") != z.mode {
			return "FORBIDDEN"
		}
		until, ok := expiry(str(b, "expires_at"), u.now, time.Hour)
		if !ok {
			return "EXPIRED"
		}
		if p.guestUntil != 0 {
			until = min(until, p.guestUntil)
		}
		z.expires = until
		z.granted = g
		z.accept = digest
		s.auditSession(u, sid, z, typ)
	case "session.close":
		s.auditSession(u, sid, z, typ)
		closing = true
	case "rtc.offer", "rtc.answer":
		if z.accept == "" {
			return "CONFLICT"
		}
		if typ == "rtc.offer" {
			if p.id != z.viewer || str(b, "accept_hash") != z.accept {
				return "FORBIDDEN"
			}
			if restart {
				z.generation = gen
				z.ice = map[string]map[string]string{}
				z.pending = nil
				z.offer = ""
				z.answer = ""
			}
			if z.offer != "" {
				return "CONFLICT"
			}
			z.offer = digest
		} else {
			if p.id != z.host || z.offer == "" || str(b, "offer_hash") != z.offer || z.answer != "" {
				return "CONFLICT"
			}
			z.answer = digest
		}
		mids, ok := sdpICE(str(b, "sdp"), str(b, "fingerprint_sha256"))
		if !ok {
			return "INVALID_MESSAGE"
		}
		z.ice[p.id] = mids
		keep := z.pending[:0]
		for _, q := range z.pending {
			if q.from != p.id {
				keep = append(keep, q)
			} else if mids[q.mid] == q.ufrag {
				flush = append(flush, q.raw)
			}
		}
		z.pending = keep
	case "ice.candidate", "ice.end":
		if z.accept == "" {
			return "CONFLICT"
		}
		mid, uf := str(b, "mid"), str(b, "ufrag")
		if mids := z.ice[p.id]; mids != nil {
			if mids[mid] != uf {
				return "STALE_GENERATION"
			}
		} else {
			count := 0
			for _, q := range z.pending {
				if q.from == p.id {
					count++
				}
			}
			if count >= 64 {
				return "RATE_LIMITED"
			}
			z.pending = append(z.pending, pending{p.id, mid, uf, raw, u.now.Add(3 * time.Second)})
			forward = false
		}
	case "rtc.restart_request":
		if p.id != z.host || z.answer == "" {
			return "CONFLICT"
		}
	default:
		return "INVALID_MESSAGE"
	}
	u.onCommit(func() {
		if closing {
			delete(s.sessions, sid)
		} else {
			s.sessions[sid] = z
		}
		if forward {
			s.enqueue(dst, raw)
		}
		for _, b := range flush {
			s.enqueue(dst, b)
		}
	})
	return ""
}
func (s *Server) administrative(u *unit, p *peer, f M) (string, func() []byte) {
	b := f["payload"].(M)
	id := str(f, "id")
	switch str(f, "type") {
	case "heartbeat":
		targets := map[string]bool{}
		if p.guestUntil != 0 && len(stringsOf(b["wake_targets"])) != 0 {
			return "FORBIDDEN", nil
		}
		for _, target := range stringsOf(b["wake_targets"]) {
			d, ok := deviceBy(u, target)
			if ok && !d.Revoked && p.owner == d.Owner && p.id != target {
				targets[target] = true
			}
		}
		u.onCommit(func() { p.wake = targets; p.last = u.now })
		return "", nil
	case "relay.request":
		sid := str(f, "sid")
		z := s.sessions[sid]
		if z == nil || z.expires <= u.now.Unix() {
			return "EXPIRED", nil
		}
		if p.id != z.viewer && p.id != z.host || z.accept == "" {
			return "FORBIDDEN", nil
		}
		if integer(f, "generation") != z.generation {
			return "STALE_GENERATION", nil
		}
		node, ok := s.selectRelay(u, p.region)
		if !ok {
			return "RELAY_UNAVAILABLE", nil
		}
		payer := p.owner
		if p.guestUntil != 0 {
			viewer := s.peers[z.viewer]
			if p.id != z.host || viewer == nil || viewer.guestUntil != 0 {
				return "FORBIDDEN", nil
			}
			// Recreating an anonymous Host must not reset the authenticated
			// Viewer's monthly TURN budget.
			payer = viewer.owner
			if !rate(u, "guest-turn:"+p.family, 16, time.Hour) {
				return "RATE_LIMITED", nil
			}
		}
		if !rate(u, "turn-session:"+sid+":"+p.id, 4, time.Minute) || !rate(u, "turn-owner:"+payer, 30, time.Minute) {
			return "RATE_LIMITED", nil
		}
		if !s.chargeRelay(u, payer, node.ID) {
			s.audit(u, p.owner, "relay.ticket", "RATE_LIMITED", p.id)
			return "RATE_LIMITED", nil
		}
		s.audit(u, p.owner, "relay.ticket", "", p.id)
		until := min(after(u.now, 10*time.Minute), z.expires)
		user := fmt.Sprintf("%d:%s:%s", until, p.id, sid)
		mac := hmac.New(sha1.New, []byte(node.Secret))
		mac.Write([]byte(user))
		ans := M{"request_id": id, "urls": node.URLs, "username": user, "credential": base64.StdEncoding.EncodeToString(mac.Sum(nil)), "expires_at": stamp(time.Unix(until, 0))}
		return "", func() []byte { return s.emit(p, "relay.ticket", ans, sid, z.generation) }
	case "wol.result":
		if p.guestUntil != 0 {
			return "FORBIDDEN", nil
		}
		k := str(b, "wake_id")
		var j job
		if !u.get("wake", k, &j) || j.Proxy != p.id || j.Owner != p.owner {
			return "FORBIDDEN", nil
		}
		expireWake(u, &j)
		if j.Wake.State == "expired" {
			return "EXPIRED", nil
		}
		if j.Wake.State != "queued" {
			return "CONFLICT", nil
		}
		j.Wake.State = str(b, "state")
		if j.Wake.State == "failed" {
			j.Wake.Error = str(b, "error_code")
			if j.Wake.Error == "" {
				j.Wake.Error = "UNAVAILABLE"
			}
		}
		u.put("wake", k, j, j.Until+86400)
		return "", nil
	default:
		return "FORBIDDEN", nil
	}
}
