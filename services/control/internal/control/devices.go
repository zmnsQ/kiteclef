package control

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"math/big"
	"sort"
	"time"

	"remotedesktop/control/internal/contract"
)

type device struct {
	ID       string `json:"device_id"`
	Owner    string `json:"account_id"`
	Name     string `json:"display_name"`
	Platform string `json:"platform"`
	Key      string `json:"public_key"`
	Version  int    `json:"key_version"`
	Presence string `json:"presence"`
	Revoked  bool   `json:"revoked"`
}

// Existing device rows decode with an empty GuestFamily. Keep the family
// reference in storage only, and avoid an additional database lookup for
// ordinary devices on the heartbeat and directory paths.
type storedDevice struct {
	device
	GuestFamily string `json:"guest_family,omitempty"`
	Client      string `json:"client,omitempty"`
}

const (
	nativeClient = "native"
	webViewer    = "web_viewer"
)

func (d storedDevice) directoryTarget() bool {
	if d.Client != "" {
		return d.Client != webViewer
	}
	// Early iOS PWAs registered with this fixed name and no client marker.
	// A native socket subsequently identifies even a same-named native iPhone.
	return d.Platform != "ios" || d.Name != "筝序网页端"
}

type challenge struct {
	Wire    M
	Until   int64
	Version int
}
type ticket struct {
	Device, Family string
	Version        int
	Until          int64
}
type entry struct {
	Viewer string   `json:"viewer_device_id"`
	Scopes []string `json:"scopes"`
}
type acl struct {
	Revision int     `json:"revision"`
	Entries  []entry `json:"entries"`
}
type preferences struct {
	Revision int `json:"revision"`
	Prefs    M   `json:"preferences"`
}
type codeIndex struct {
	Host  string
	Until int64
}
type accessCode struct {
	Lookup   string
	Digest   string
	Scopes   []string
	Attempts int
	Until    int64
}
type grant struct {
	ID, Host, Viewer string
	Scopes           []string
	Until            int64
	Spent            bool
}
type wake struct {
	ID      string `json:"wake_id"`
	Target  string `json:"target_device_id"`
	State   string `json:"state"`
	Expires string `json:"expires_at"`
	Error   string `json:"error_code,omitempty"`
}
type job struct {
	Wake         wake
	Owner, Proxy string
	Until        int64
}

func storedDeviceBy(u *unit, id string) (storedDevice, bool) {
	var row storedDevice
	ok := u.get("device", id, &row)
	if ok && row.GuestFamily != "" {
		var f family
		ok = u.get("family", row.GuestFamily, &f) && !f.Revoked && f.Until > u.now.Unix() && f.Account == row.Owner
	}
	return row, ok
}
func deviceBy(u *unit, id string) (device, bool) {
	row, ok := storedDeviceBy(u, id)
	return row.device, ok
}
func readACL(u *unit, id string) acl {
	a := acl{Entries: []entry{}}
	u.get("acl", id, &a)
	return a
}
func scopesFor(a acl, id string) []string {
	for _, v := range a.Entries {
		if v.Viewer == id {
			return v.Scopes
		}
	}
	return nil
}
func (s *Server) visible(u *unit, owner string, d device) bool {
	if d.Owner == owner {
		return true
	}
	if d.Revoked {
		return false
	}
	for _, v := range readACL(u, d.ID).Entries {
		if viewer, ok := deviceBy(u, v.Viewer); ok && !viewer.Revoked && viewer.Owner == owner {
			return true
		}
	}
	for _, k := range u.keys("grant") {
		var g grant
		if u.get("grant", k, &g) && g.Host == d.ID && g.Until > u.now.Unix() {
			viewer, ok := deviceBy(u, g.Viewer)
			if ok && !viewer.Revoked && viewer.Owner == owner {
				return true
			}
		}
	}
	return false
}
func (s *Server) view(d device) device {
	d.Presence = "offline"
	if s.peers[d.ID] != nil {
		d.Presence = "online"
	}
	return d
}
func verify(key, signature, domain string, body M) bool {
	k, e := b64.DecodeString(key)
	if e != nil || len(k) != ed25519.PublicKeySize {
		return false
	}
	sig, e := b64.DecodeString(signature)
	if e != nil || len(sig) != ed25519.SignatureSize {
		return false
	}
	return ed25519.Verify(k, append([]byte(domain+"\x00"), contract.Bytes(body)...), sig)
}
func (s *Server) handle(u *unit, o call) result {
	switch o.op.ID {
	case "startGuest":
		return s.startGuest(u, o)
	case "endGuest":
		return s.endGuest(u, o.auth)
	case "instance":
		return good(s.instance(u, o.platform))
	case "metricsSummary":
		return good(s.metrics(u, o.actor))
	case "listAudit":
		return good(s.auditPage(u, o.actor, o.cursor, o.limit))
	case "reportPath":
		return s.reportPath(u, o)
	case "verifyLoginCode":
		return s.verifyLoginCode(u, o)
	case "logout":
		return s.logoutAccount(u, o)
	case "listTrustedDevices", "removeTrustedDevice":
		return s.manageTrust(u, o)
	case "refresh":
		return s.refresh(u, o)
	case "createChallenge":
		return s.challenge(u, o)
	case "registerDevice":
		return s.prove(u, o, "register")
	case "rotateKey":
		return s.prove(u, o, "rotate")
	case "issueSocketTicket":
		return s.prove(u, o, "socket")
	case "listDevices":
		ids := u.keys("device")
		sort.Strings(ids)
		list := []device{}
		out := M{}
		for _, id := range ids {
			if id <= o.cursor {
				continue
			}
			row, ok := storedDeviceBy(u, id)
			if !ok || !row.directoryTarget() || !s.visible(u, o.actor, row.device) {
				continue
			}
			if len(list) >= o.limit {
				out["next_cursor"] = list[len(list)-1].ID
				break
			}
			list = append(list, s.view(row.device))
		}
		out["devices"] = list
		return good(out)
	case "getConfig", "replaceConfig":
		p := preferences{Prefs: M{}}
		u.get("config", o.actor, &p)
		if o.op.ID == "replaceConfig" {
			if p.Revision != integer(o.data, "expected_revision") {
				return fail("CONFLICT")
			}
			p.Revision++
			p.Prefs = o.data["preferences"].(M)
			u.put("config", o.actor, p, 0)
		}
		return good(p)
	case "redeemAccessCode":
		return s.redeem(u, o)
	case "getWake":
		var j job
		if !u.get("wake", o.wake, &j) || j.Owner != o.actor {
			return fail("NOT_FOUND")
		}
		expireWake(u, &j)
		return good(j.Wake)
	}
	row, ok := storedDeviceBy(u, o.dev)
	d := row.device
	if !ok {
		return fail("NOT_FOUND")
	}
	if o.op.ID == "getDevice" {
		if !s.visible(u, o.actor, d) && !s.sessionPeer(u, o.actor, d) {
			return fail("NOT_FOUND")
		}
		return good(s.view(d))
	}
	if d.Owner != o.actor {
		return fail("NOT_FOUND")
	}
	if o.op.ID == "revokeKey" {
		if u.now.Unix()-o.auth.Login > 300 {
			return fail("FORBIDDEN")
		}
		if !d.Revoked {
			row.Revoked = true
			u.put("device", d.ID, row, 0)
			s.invalidateDeviceCredentials(u, d.ID)
		}
		return good(nil)
	}
	if d.Revoked {
		return fail("FORBIDDEN")
	}
	switch o.op.ID {
	case "getAcl":
		return good(readACL(u, d.ID))
	case "replaceAcl":
		a := readACL(u, d.ID)
		if a.Revision != integer(o.data, "expected_revision") {
			return fail("CONFLICT")
		}
		var entries []entry
		b, _ := json.Marshal(o.data["entries"])
		_ = json.Unmarshal(b, &entries)
		seen := map[string]bool{}
		for _, v := range entries {
			if seen[v.Viewer] || v.Viewer == d.ID {
				return fail("INVALID_MESSAGE")
			}
			seen[v.Viewer] = true
			peer, ok := deviceBy(u, v.Viewer)
			if !ok || peer.Revoked {
				return fail("NOT_FOUND")
			}
			var reservation string
			if u.get("guest_device", v.Viewer, &reservation) {
				return fail("FORBIDDEN")
			}
		}
		updated := acl{a.Revision + 1, entries}
		u.put("acl", d.ID, updated, 0)
		s.restrictACL(u, d.ID, updated)
		return good(updated)
	case "issueAccessCode":
		if !rate(u, "issue:"+d.ID, 10, time.Minute) {
			return fail("RATE_LIMITED")
		}
		var old accessCode
		u.get("code", d.ID, &old)
		// The lookup index contains only a keyed digest. The shared transaction
		// reserves each live eight-digit value for exactly one Host.
		for i := 0; i < 16; i++ {
			n, e := rand.Int(rand.Reader, big.NewInt(100000000))
			if e != nil {
				u.err = e
				return fail("UNAVAILABLE")
			}
			code := fmt.Sprintf("%08d", n)
			lookup := s.mac("assist/v1/" + code)
			var existing codeIndex
			if old.Lookup == lookup || (u.get("code_lookup", lookup, &existing) && existing.Until > u.now.Unix()) {
				continue
			}
			t := u.now.Add(5 * time.Minute)
			if o.auth.GuestDevice != "" && t.Unix() > o.auth.Until {
				t = time.Unix(o.auth.Until, 0)
			}
			s.clearCode(u, d.ID)
			u.put("code", d.ID, accessCode{Digest: s.mac(d.ID + ":" + code), Lookup: lookup, Scopes: stringsOf(o.data["scopes"]), Until: t.Unix()}, t.Unix())
			existing.Host, existing.Until = d.ID, t.Unix()
			u.put("code_lookup", lookup, existing, t.Unix())
			return good(M{"code": code, "expires_at": stamp(t)})
		}
		return fail("UNAVAILABLE")
	case "wakeDevice":
		return s.wake(u, o.actor, d)
	}
	return fail("NOT_FOUND")
}
func (s *Server) challenge(u *unit, o call) result {
	id := str(o.data, "device_id")
	purpose := str(o.data, "purpose")
	var guestFamily string
	if u.get("guest_device", id, &guestFamily) && guestFamily != o.auth.ID {
		return fail("FORBIDDEN")
	}
	d, ok := deviceBy(u, id)
	if purpose == "register" && ok {
		return fail("CONFLICT")
	}
	if purpose != "register" && (!ok || d.Owner != o.actor) {
		return fail("NOT_FOUND")
	}
	if d.Revoked {
		return fail("FORBIDDEN")
	}
	if !rate(u, "ch:"+o.actor, 120, time.Minute) {
		return fail("RATE_LIMITED")
	}
	chID := uuid()
	until := u.now.Add(time.Minute)
	wire := M{"purpose": purpose, "account_id": o.actor, "device_id": id, "challenge_id": chID, "nonce": token(), "expires_at": stamp(until)}
	u.put("challenge", chID, challenge{wire, until.Unix(), d.Version}, until.Unix())
	return good(wire)
}
func (s *Server) prove(u *unit, o call, purpose string) result {
	id := o.dev
	if purpose == "register" {
		id = str(o.data, "device_id")
	}
	var guestFamily string
	if u.get("guest_device", id, &guestFamily) && guestFamily != o.auth.ID {
		return fail("FORBIDDEN")
	}
	chID := str(o.data, "challenge_id")
	var c challenge
	if !u.get("challenge", chID, &c) || c.Until <= u.now.Unix() {
		return fail("EXPIRED")
	}
	if str(c.Wire, "purpose") != purpose || str(c.Wire, "account_id") != o.actor || str(c.Wire, "device_id") != id {
		return fail("UNAUTHENTICATED")
	}
	row, ok := storedDeviceBy(u, id)
	d := row.device
	if purpose == "register" {
		if ok {
			return fail("CONFLICT")
		}
		d = device{ID: id, Owner: o.actor, Name: str(o.data, "display_name"), Platform: str(o.data, "platform"), Key: str(o.data, "public_key"), Version: 1}
		row.Client = o.client
	} else if !ok || d.Owner != o.actor || d.Revoked || d.Version != c.Version {
		return fail("UNAUTHENTICATED")
	}
	body := M{"challenge": c.Wire, "public_key": d.Key}
	proof := str(o.data, "proof")
	newKey := str(o.data, "new_public_key")
	if purpose == "rotate" {
		body["new_public_key"] = newKey
		proof = str(o.data, "old_proof")
		if newKey == d.Key || !verify(newKey, str(o.data, "new_proof"), "remoteDesktop/v1/device", body) {
			return fail("UNAUTHENTICATED")
		}
	}
	if !verify(d.Key, proof, "remoteDesktop/v1/device", body) {
		return fail("UNAUTHENTICATED")
	}
	u.del("challenge", chID)
	if purpose == "socket" {
		t := token()
		until := u.now.Add(30 * time.Second)
		u.put("socket", keyHash(t), ticket{id, o.auth.ID, d.Version, until.Unix()}, until.Unix())
		return good(M{"ticket": t, "expires_at": stamp(until)})
	}
	if purpose == "rotate" {
		d.Version++
		d.Key = newKey
		s.invalidateDeviceCredentials(u, id)
	}
	var expires int64
	if o.auth.GuestDevice != "" {
		expires = o.auth.Until
	}
	row.device, row.GuestFamily = d, guestFamily
	u.put("device", id, row, expires)
	v := s.view(d)
	if purpose == "rotate" {
		v.Presence = "offline"
	}
	return good(v)
}

// Expired indices may have been reassigned to a different Host.
func (s *Server) clearCode(u *unit, host string) {
	var c accessCode
	if u.get("code", host, &c) && c.Lookup != "" {
		var index codeIndex
		if u.get("code_lookup", c.Lookup, &index) && index.Host == host {
			u.del("code_lookup", c.Lookup)
		}
	}
	u.del("code", host)
}

// During an approved or pending invitation each participant must be able
// to verify the other endpoint's registered key, including across accounts.
func (s *Server) sessionPeer(u *unit, actor string, target device) bool {
	if !target.Revoked {
		for _, z := range s.sessions {
			if z.expires <= u.now.Unix() {
				continue
			}
			var other string
			switch target.ID {
			case z.host:
				other = z.viewer
			case z.viewer:
				other = z.host
			default:
				continue
			}
			if d, ok := deviceBy(u, other); ok && !d.Revoked && d.Owner == actor {
				return true
			}
		}
	}
	return false
}
func (s *Server) redeem(u *unit, o call) result {
	host := str(o.data, "host_device_id")
	viewer := str(o.data, "viewer_device_id")
	if !rate(u, "redeem-ip:"+o.source, 40, time.Minute) || !rate(u, "redeem-account:"+o.actor, 20, time.Minute) {
		return fail("RATE_LIMITED")
	}
	d, ok := deviceBy(u, viewer)
	if !ok || d.Owner != o.actor || d.Revoked || host == viewer {
		return fail("FORBIDDEN")
	}
	if host == "" {
		if !rate(u, "redeem-by-code:"+viewer, 5, time.Minute) {
			return fail("RATE_LIMITED")
		}
		var lookup codeIndex
		if !u.get("code_lookup", s.mac("assist/v1/"+str(o.data, "code")), &lookup) || lookup.Until <= u.now.Unix() {
			return fail("FORBIDDEN")
		}
		host = lookup.Host
	}
	if host == viewer {
		return fail("FORBIDDEN")
	}
	if !rate(u, "redeem-host:"+host, 30, time.Minute) {
		return fail("RATE_LIMITED")
	}
	d, ok = deviceBy(u, host)
	if !ok || d.Revoked {
		return fail("FORBIDDEN")
	}
	var c accessCode
	if !u.get("code", host, &c) || c.Until <= u.now.Unix() {
		return fail("FORBIDDEN")
	}
	if subtle.ConstantTimeCompare([]byte(c.Digest), []byte(s.mac(host+":"+str(o.data, "code")))) != 1 {
		c.Attempts++
		if c.Attempts >= 5 {
			s.clearCode(u, host)
		} else {
			u.put("code", host, c, c.Until)
		}
		return fail("FORBIDDEN")
	}
	s.clearCode(u, host)
	g := grant{ID: uuid(), Host: host, Viewer: viewer, Scopes: c.Scopes, Until: after(u.now, time.Minute)}
	var guestFamily string
	if u.get("guest_device", host, &guestFamily) {
		var f family
		if !u.get("family", guestFamily, &f) || f.Revoked || f.Until <= u.now.Unix() {
			return fail("FORBIDDEN")
		}
		g.Until = min(g.Until, f.Until)
	}
	u.put("grant", g.ID, g, g.Until)
	return good(M{"grant_id": g.ID, "host_device_id": host, "viewer_device_id": viewer, "scopes": g.Scopes, "expires_at": stamp(time.Unix(g.Until, 0))})
}
func expireWake(u *unit, j *job) {
	if (j.Wake.State == "queued" || j.Wake.State == "sent") && j.Until <= u.now.Unix() {
		j.Wake.State = "expired"
		j.Wake.Error = "EXPIRED"
		u.put("wake", j.Wake.ID, j, j.Until+86400)
	}
}
func (s *Server) wake(u *unit, owner string, d device) result {
	t := u.now.Add(time.Minute)
	j := job{Owner: owner, Until: t.Unix(), Wake: wake{ID: uuid(), Target: d.ID, State: "online", Expires: stamp(t)}}
	if s.peers[d.ID] == nil {
		var agents []string
		for id, p := range s.peers {
			if p.owner == owner && p.wake[d.ID] {
				agents = append(agents, id)
			}
		}
		sort.Strings(agents)
		if len(agents) == 0 {
			return fail("DEVICE_OFFLINE")
		}
		if !rate(u, "wake:"+d.ID, 6, time.Minute) {
			return fail("RATE_LIMITED")
		}
		j.Proxy = agents[0]
		j.Wake.State = "queued"
		p := s.peers[j.Proxy]
		u.onCommit(func() {
			s.emit(p, "wol.dispatch", M{"wake_id": j.Wake.ID, "target_device_id": d.ID, "expires_at": j.Wake.Expires}, "", 0)
		})
	}
	u.put("wake", j.Wake.ID, j, j.Until+86400)
	return good(j.Wake)
}

func (s *Server) invalidateDeviceCredentials(u *unit, id string) {
	s.clearCode(u, id)
	for _, k := range u.keys("grant") {
		var g grant
		if u.get("grant", k, &g) && (g.Host == id || g.Viewer == id) {
			u.del("grant", k)
		}
	}
	s.invalidate(u, id)
}
