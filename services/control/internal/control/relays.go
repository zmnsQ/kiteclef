package control

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Each regional entry is a coturn credential realm. ProbeAddr is the UDP
// STUN binding endpoint reachable from control (which may use a private IP).
type RelayNode struct {
	ID        string   `json:"id"`
	Region    string   `json:"region"`
	URLs      []string `json:"urls"`
	ProbeAddr string   `json:"probe_addr"`
	Secret    string   `json:"secret"`
}
type nodeHealth struct {
	Checked time.Time
	Healthy bool
	RTT     time.Duration
}

var dnsLabel = regexp.MustCompile(`^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$`)
var regionName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$`)

func validICE(raw string, turn bool) bool {
	scheme, rest, ok := strings.Cut(raw, ":")
	if !ok || (turn && scheme != "turn" && scheme != "turns") || (!turn && scheme != "stun" && scheme != "stuns") {
		return false
	}
	addr, q, found := strings.Cut(rest, "?")
	if len(raw) > 512 || addr == "" || strings.ContainsAny(addr, "/ @#\t\r\n") || (found && (!turn || q != "transport=udp" && q != "transport=tcp")) {
		return false
	}
	if strings.HasPrefix(addr, "[") && strings.HasSuffix(addr, "]") {
		return net.ParseIP(addr[1:len(addr)-1]) != nil
	}
	if strings.Contains(addr, ":") {
		h, p, err := net.SplitHostPort(addr)
		if err != nil || h == "" {
			return false
		}
		n, err := strconv.Atoi(p)
		if err != nil || n < 1 || n > 65535 {
			return false
		}
		addr = h
	}
	if net.ParseIP(addr) != nil {
		return true
	}
	if len(addr) > 253 {
		return false
	}
	for _, part := range strings.Split(strings.TrimSuffix(addr, "."), ".") {
		if !dnsLabel.MatchString(part) {
			return false
		}
	}
	return true
}
func validateProductionOptions(c *Options) error {
	if c.RegistrationMode == "" {
		c.RegistrationMode = "closed"
	}
	if c.RegistrationMode != "closed" && c.RegistrationMode != "open" && c.RegistrationMode != "invite" {
		return errors.New("invalid registration mode")
	}
	if len(c.InviteCodes) > 128 {
		return errors.New("too many registration invites")
	}
	for _, code := range c.InviteCodes {
		if !shortInvite(code) && (len(code) < 12 || len(code) > 128) {
			return errors.New("registration invites must be six uppercase letters or digits, or a legacy code of 12 to 128 bytes")
		}
	}
	if len(c.TURNURLs) > 8 {
		return errors.New("too many legacy TURN URLs")
	}
	if (len(c.TURNURLs) > 0 && c.TURNSecret == "") || (len(c.TURNURLs) == 0 && len(c.RelayNodes) == 0 && c.TURNSecret != "") {
		return errors.New("TURN_URLS and TURN_SECRET must be configured together")
	}
	for _, raw := range c.TURNURLs {
		if !validICE(raw, true) {
			return errors.New("invalid TURN_URLS")
		}
	}
	if c.AdminToken != "" && len(c.AdminToken) < 20 {
		return errors.New("admin credential must contain at least 20 characters")
	}
	if c.MonthlyRelayQuota != nil && (*c.MonthlyRelayQuota < 0 || *c.MonthlyRelayQuota > 100000000) {
		return errors.New("invalid monthly TURN ticket quota")
	}
	if len(c.RelayNodes) > 64 || len(c.STUNURLs) > 128 {
		return errors.New("too many ICE endpoints")
	}
	seen := map[string]bool{}
	for i := range c.RelayNodes {
		n := &c.RelayNodes[i]
		if n.Secret == "" {
			n.Secret = c.TURNSecret
		}
		if !regionName.MatchString(n.ID) || !regionName.MatchString(n.Region) || seen[n.ID] || len(n.Secret) < 16 || len(n.URLs) == 0 || len(n.URLs) > 8 {
			return fmt.Errorf("invalid relay entry %d", i)
		}
		host, port, splitErr := net.SplitHostPort(n.ProbeAddr)
		portNumber, portErr := strconv.Atoi(port)
		if splitErr != nil || host == "" || portErr != nil || portNumber < 1 || portNumber > 65535 {
			return fmt.Errorf("relay %s requires probe_addr host:port", n.ID)
		}
		for _, url := range n.URLs {
			if !validICE(url, true) {
				return fmt.Errorf("invalid relay URL for %s", n.ID)
			}
		}
		seen[n.ID] = true
	}
	for _, url := range c.STUNURLs {
		if !validICE(url, false) {
			return errors.New("invalid STUN URL")
		}
	}
	if c.TrustedProxy != "" && net.ParseIP(c.TrustedProxy) == nil {
		return errors.New("trusted proxy must be one IP address")
	}
	return nil
}
func binding(ctx context.Context, addr string) error {
	c, err := (&net.Dialer{Timeout: 2 * time.Second}).DialContext(ctx, "udp", addr)
	if err != nil {
		return err
	}
	defer c.Close()
	deadline := time.Now().Add(2 * time.Second)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}
	if err = c.SetDeadline(deadline); err != nil {
		return err
	}
	var request [20]byte
	binary.BigEndian.PutUint16(request[:2], 1)
	binary.BigEndian.PutUint32(request[4:8], 0x2112a442)
	copy(request[8:], random(12))
	if _, err = c.Write(request[:]); err != nil {
		return err
	}
	var reply [1500]byte
	size, err := c.Read(reply[:])
	if err != nil {
		return err
	}
	if size < 20 || binary.BigEndian.Uint16(reply[:2]) != 0x0101 || int(binary.BigEndian.Uint16(reply[2:4])) != size-20 || string(request[4:]) != string(reply[4:20]) {
		return errors.New("invalid STUN binding response")
	}
	for i := 20; i+4 <= size; {
		typ := binary.BigEndian.Uint16(reply[i : i+2])
		n := int(binary.BigEndian.Uint16(reply[i+2 : i+4]))
		i += 4
		if i+n > size {
			break
		}
		if (typ == 1 || typ == 0x20) && ((n == 8 && reply[i+1] == 1) || (n == 20 && reply[i+1] == 2)) {
			return nil
		}
		i += (n + 3) &^ 3
	}
	return errors.New("missing mapped address in STUN response")
}
func (s *Server) monitorRelays() {
	defer s.wg.Done()
	tick := time.NewTicker(20 * time.Second)
	defer tick.Stop()
	for {
		var group sync.WaitGroup
		for _, n := range s.cfg.RelayNodes {
			group.Add(1)
			go func() {
				defer group.Done()
				ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
				defer cancel()
				start := time.Now()
				err := binding(ctx, n.ProbeAddr)
				h := nodeHealth{Checked: s.cfg.Now().UTC(), Healthy: err == nil, RTT: time.Since(start)}
				s.mu.Lock()
				s.relayHealth[n.ID] = h
				s.mu.Unlock()
			}()
		}
		group.Wait()
		select {
		case <-s.stop:
			return
		case <-tick.C:
		}
	}
}
func (s *Server) healthy(id string, now time.Time) bool {
	h := s.relayHealth[id]
	return h.Healthy && !h.Checked.IsZero() && now.Sub(h.Checked) < time.Minute
}
func (s *Server) regions(now time.Time) []M {
	regions := []M{}
	for _, n := range s.cfg.RelayNodes {
		h := s.relayHealth[n.ID]
		v := M{"id": n.ID, "region": n.Region, "healthy": s.healthy(n.ID, now)}
		if !h.Checked.IsZero() {
			v["health_checked_at"] = stamp(h.Checked)
			if h.Healthy {
				v["rtt_ms"] = h.RTT.Milliseconds()
			}
		}
		regions = append(regions, v)
	}
	return regions
}
func (s *Server) instance(u *unit, platform string) M {
	v := M{"registration_mode": s.registrationMode(u), "version": "v1", "max_invite_ttl_seconds": int(invitationWindow / time.Second), "stun_urls": append([]string{}, s.cfg.STUNURLs...), "relay_regions": s.regions(u.now)}
	if s.cfg.EmailSender != nil {
		v["registration_email_verification"] = true
	}
	if s.cfg.LoginEmailSender != nil {
		v["login_email_2fa"] = true
	}
	release := s.cfg.LatestRelease
	if platform == "macos" && s.cfg.LatestMacOSRelease != nil {
		release = s.cfg.LatestMacOSRelease
	} else if platform == "android" && s.cfg.LatestAndroidRelease != nil {
		release = s.cfg.LatestAndroidRelease
	}
	if release != nil {
		v["latest_release"] = release
	}
	return v
}
func period(t time.Time) string          { return t.UTC().Format("2006-01") }
func quotaKey(id string, u *unit) string { return period(u.now) + ":" + id }
func resetAfter(t time.Time) int64 {
	return time.Date(t.Year(), t.Month()+2, 1, 0, 0, 0, 0, time.UTC).Unix()
}
func (s *Server) quota(u *unit, owner string) int {
	var n int
	if u.get("quota", owner, &n) {
		return n
	}
	if s.cfg.MonthlyRelayQuota != nil {
		return *s.cfg.MonthlyRelayQuota
	}
	return 1000
}
func usage(u *unit, bucket, id string) int { var n int; u.get(bucket, quotaKey(id, u), &n); return n }
func incUsage(u *unit, bucket, id string, delta int) {
	n := usage(u, bucket, id)
	u.put(bucket, quotaKey(id, u), n+delta, resetAfter(u.now))
}
func (s *Server) chargeRelay(u *unit, owner, node string) bool {
	if usage(u, "tickets", owner) >= s.quota(u, owner) {
		return false
	}
	incUsage(u, "tickets", owner, 1)
	incUsage(u, "node_tickets", node, 1)
	return true
}
func (s *Server) selectRelay(u *unit, region string) (RelayNode, bool) {
	if len(s.cfg.RelayNodes) == 0 {
		return RelayNode{ID: "legacy", URLs: s.cfg.TURNURLs, Secret: s.cfg.TURNSecret}, len(s.cfg.TURNURLs) > 0 && s.cfg.TURNSecret != ""
	}
	var selected RelayNode
	var bestUsage int
	for _, n := range s.cfg.RelayNodes {
		if !s.healthy(n.ID, u.now) {
			continue
		}
		preferred, bestPreferred := n.Region == region, selected.Region == region
		if selected.ID != "" && bestPreferred && !preferred {
			continue
		}
		count := usage(u, "node_tickets", n.ID)
		if selected.ID == "" || preferred && !bestPreferred || count < bestUsage ||
			(count == bestUsage && s.relayHealth[n.ID].RTT < s.relayHealth[selected.ID].RTT) {
			selected, bestUsage = n, count
		}
	}
	return selected, selected.ID != ""
}
func (s *Server) reportPath(u *unit, o call) result {
	z := s.sessions[o.sid]
	if z == nil || z.expires <= u.now.Unix() {
		return fail("EXPIRED")
	}
	p := s.peers[z.viewer]
	if p == nil || p.id != str(o.data, "device_id") || p.owner != o.actor || p.family != o.auth.ID {
		return fail("FORBIDDEN")
	}
	if z.generation != integer(o.data, "generation") {
		return fail("STALE_GENERATION")
	}
	if z.answer == "" {
		return fail("CONFLICT")
	}
	kind := "p2p"
	if str(o.data, "path") == "RELAY" {
		kind = "relay"
	}
	if !rate(u, "path:"+p.id, 120, time.Minute) {
		return fail("RATE_LIMITED")
	}
	// The signed invitation hash identifies this session even after an old sid tombstone expires.
	k := quotaKey(z.invite, u)
	var last string
	u.get("path", k, &last)
	if last != kind {
		owners := map[string]bool{p.owner: true}
		if host, ok := deviceBy(u, z.host); ok {
			owners[host.Owner] = true
		}
		for owner := range owners {
			if last != "" {
				incUsage(u, "sessions_"+last, owner, -1)
			}
			incUsage(u, "sessions_"+kind, owner, 1)
		}
		if last != "" {
			incUsage(u, "global_sessions", last, -1)
		}
		incUsage(u, "global_sessions", kind, 1)
		u.put("path", k, kind, resetAfter(u.now))
	}
	return good(M{"recorded": true})
}
func (s *Server) metrics(u *unit, owner string) M {
	unknown := 0
	for _, z := range s.sessions {
		if z.answer == "" || z.expires <= u.now.Unix() {
			continue
		}
		p, q := s.peers[z.viewer], s.peers[z.host]
		if owner != "" && (p == nil || p.owner != owner) && (q == nil || q.owner != owner) {
			continue
		}
		var r string
		if !u.get("path", quotaKey(z.invite, u), &r) {
			unknown++
		}
	}
	return M{"scope": "account", "period": period(u.now), "p2p_sessions": usage(u, "sessions_p2p", owner), "relay_sessions": usage(u, "sessions_relay", owner), "unreported_active_sessions": unknown, "relay_tickets": usage(u, "tickets", owner), "relay_quota": s.quota(u, owner), "relay_regions": s.regions(u.now)}
}
