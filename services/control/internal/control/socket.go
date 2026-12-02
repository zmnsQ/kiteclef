package control

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"time"

	"github.com/gorilla/websocket"
	"remotedesktop/control/internal/contract"
)

type peer struct {
	id, owner, family, region string
	guestUntil                int64
	version                   int
	c                         *websocket.Conn
	out                       chan []byte
	done                      chan struct{}
	closeCode                 int
	closeReason               string
	wake                      map[string]bool
	last, window              time.Time
	count                     int
}
type receipt struct {
	ticketUntil int64
	digest      string
	until       int64
	reply       []byte
	sid         string
}

func (s *Server) socket(w http.ResponseWriter, r *http.Request) {
	if !websocket.IsWebSocketUpgrade(r) || !includes(websocket.Subprotocols(r), "rd.v1") {
		s.sendHTTP(w, fail("VERSION_UNSUPPORTED"))
		return
	}
	// Native device sockets carry a bearer ticket. Browser origins are outside rd.v1.
	if r.Header.Get("Origin") != "" {
		s.sendHTTP(w, fail("FORBIDDEN"))
		return
	}
	s.authorizedSocket(w, r, bearer(r), nativeClient)
}

func (s *Server) authorizedSocket(w http.ResponseWriter, r *http.Request, t, client string) {
	var p *peer
	var denied string
	upgraded := false
	up := websocket.Upgrader{Subprotocols: []string{"rd.v1"}, HandshakeTimeout: 3 * time.Second}
	query := r.URL.Query()
	region := query.Get("region")
	if len(query) > 0 && (len(query) != 1 || len(query["region"]) != 1 || !regionName.MatchString(region)) {
		s.sendHTTP(w, fail("INVALID_MESSAGE"))
		return
	}
	err := s.transaction(r.Context(), func(u *unit) {
		if s.closing {
			denied = "UNAVAILABLE"
			return
		}
		var k ticket
		var f family
		if t == "" || !u.get("socket", keyHash(t), &k) || k.Until <= u.now.Unix() {
			denied = "UNAUTHENTICATED"
			return
		}
		row, ok := storedDeviceBy(u, k.Device)
		d := row.device
		if !ok || d.Revoked || d.Version != k.Version || !u.get("family", k.Family, &f) || !s.familyActive(u, f) || d.Owner != f.Account || (f.GuestDevice != "" && f.GuestDevice != d.ID) {
			denied = "UNAUTHENTICATED"
			return
		}
		c, e := up.Upgrade(w, r, nil)
		upgraded = true
		if e != nil {
			return
		}
		p = &peer{region: region, id: d.ID, owner: d.Owner, family: f.ID, version: d.Version, c: c, out: make(chan []byte, 128), done: make(chan struct{}), wake: map[string]bool{}, last: u.now}
		if f.GuestDevice != "" {
			p.guestUntil = f.Until
		} else if row.Client != client {
			// The authenticated signaling endpoint identifies the client even for
			// old registrations and browsers that omitted Origin on the POST.
			row.Client = client
			u.put("device", d.ID, row, 0)
		}
		u.del("socket", keyHash(t))
		for _, k := range u.keys("wake") {
			var j job
			if u.get("wake", k, &j) && j.Wake.Target == p.id {
				expireWake(u, &j)
				if j.Wake.State == "queued" || j.Wake.State == "sent" {
					j.Wake.State = "online"
					j.Wake.Error = ""
					u.put("wake", k, j, j.Until+86400)
				}
			}
		}
		viewers := s.audience(u, d)
		if prev := s.peers[p.id]; prev != nil {
			s.auditDetached(u, prev)
		}
		u.onCommit(func() {
			if prev := s.peers[p.id]; prev != nil {
				s.detach(prev, 1001)
			}
			s.peers[p.id] = p
			s.notifyPresence(d.ID, "online", viewers, u.now)
			s.wg.Add(2)
			go s.writer(p)
		})
	})
	if err != nil {
		if p != nil {
			p.c.Close()
		}
		if !upgraded {
			s.sendHTTP(w, fail("UNAVAILABLE"))
		}
		return
	}
	if denied != "" {
		s.sendHTTP(w, fail(denied))
		return
	}
	if p == nil {
		return
	}
	p.c.SetReadLimit(256 << 10)
	defer s.wg.Done()
	defer s.lost(p)
	for {
		kind, raw, e := p.c.ReadMessage()
		if e != nil {
			return
		}
		if kind != websocket.TextMessage {
			_ = s.transaction(context.Background(), func(u *unit) { s.disconnect(u, p, 1003) })
			return
		}
		s.receive(p, raw)
	}
}
func (s *Server) audience(u *unit, d device) []string {
	var ids []string
	for id, p := range s.peers {
		if p.guestUntil != 0 && p.id != d.ID {
			continue
		}
		if s.visible(u, p.owner, d) {
			ids = append(ids, id)
		}
	}
	return ids
}
func (s *Server) notifyPresence(id, status string, ids []string, t time.Time) {
	for _, dst := range ids {
		if p := s.peers[dst]; p != nil {
			s.emit(p, "presence", M{"device_id": id, "state": status, "observed_at": stamp(t)}, "", 0)
		}
	}
}
func (s *Server) lost(p *peer) {
	_ = s.transaction(context.Background(), func(u *unit) {
		if s.peers[p.id] != p {
			return
		}
		s.disconnect(u, p, 1001)
	})
}
func (s *Server) writer(p *peer) {
	defer s.wg.Done()
	defer p.c.Close()
	for {
		select {
		case <-p.done:
			p.c.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(p.closeCode, p.closeReason), time.Now().Add(time.Second))
			return
		case data := <-p.out:
			select {
			case <-p.done:
				continue
			default:
			}
			p.c.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if p.c.WriteMessage(websocket.TextMessage, data) != nil {
				return
			}
		}
	}
}
func (s *Server) detach(p *peer, code int) {
	if s.peers[p.id] != p {
		return
	}
	delete(s.peers, p.id)
	p.closeCode = code
	close(p.done)
	for id, z := range s.sessions {
		if z.viewer == p.id || z.host == p.id {
			delete(s.sessions, id)
		}
	}
}
func (s *Server) auditDetached(u *unit, p *peer) {
	for sid, z := range s.sessions {
		if p.id != z.viewer && p.id != z.host {
			continue
		}
		// Revoking both endpoints or expiring both heartbeats in the same
		// transaction ends this session once.
		if u.auditedEnd == nil {
			u.auditedEnd = map[string]bool{}
		}
		if !u.auditedEnd[sid] {
			s.auditSession(u, sid, z, "session.disconnected")
			u.auditedEnd[sid] = true
		}
	}
}
func (s *Server) disconnect(u *unit, p *peer, code int) {
	s.auditDetached(u, p)
	d, _ := deviceBy(u, p.id)
	ids := s.audience(u, d)
	u.onCommit(func() {
		if s.peers[p.id] == p {
			s.detach(p, code)
			s.notifyPresence(p.id, "offline", ids, u.now)
		}
	})
}
func (s *Server) invalidate(u *unit, id string) {
	targets := map[string]bool{id: true}
	for _, z := range s.sessions {
		if z.viewer == id || z.host == id {
			targets[z.viewer] = true
			targets[z.host] = true
		}
	}
	for id := range targets {
		if p := s.peers[id]; p != nil {
			s.disconnect(u, p, 1008)
		}
	}
}
func (s *Server) restrictACL(u *unit, id string, updated acl) {
	targets := map[string]bool{}
	for _, z := range s.sessions {
		if z.host != id || !z.usesACL {
			continue
		}
		allowed := z.granted
		if z.accept == "" {
			allowed = z.requested
		}
		if !subset(allowed, scopesFor(updated, z.viewer)) {
			targets[z.viewer] = true
			targets[z.host] = true
		}
	}
	for id := range targets {
		if p := s.peers[id]; p != nil {
			s.disconnect(u, p, 1008)
		}
	}
}
func (s *Server) kickFamily(u *unit, id string) {
	for _, p := range s.peers {
		if p.family == id {
			s.invalidate(u, p.id)
		}
	}
}
func (s *Server) enqueue(p *peer, data []byte) {
	if p == nil || s.peers[p.id] != p {
		return
	}
	select {
	case p.out <- data:
	default:
		_ = p.c.Close() // The reader publishes offline after the socket closes.
	}
}
func (s *Server) emit(p *peer, typ string, body M, sid string, gen int) []byte {
	f := M{"v": 1, "id": uuid(), "from": "server", "to": p.id, "type": typ, "payload": body}
	if sid != "" {
		f["sid"] = sid
		f["generation"] = gen
	}
	b, _ := json.Marshal(f)
	s.enqueue(p, b)
	return b
}
func (s *Server) signalErr(p *peer, request, code string) {
	s.emit(p, "error", M{"request_id": request, "code": code}, "", 0)
}
func (s *Server) receive(p *peer, raw []byte) {
	f, canonical, e := contract.Decode(raw)
	id := str(f, "id")
	if !validID(id) {
		id = uuid()
	}
	code := ""
	if e != nil {
		code = "INVALID_MESSAGE"
	} else if integer(f, "v") != 1 {
		code = "VERSION_UNSUPPORTED"
	} else if s.wire.Signal.Validate(f) != nil {
		code = "INVALID_MESSAGE"
	}
	err := s.transaction(context.Background(), func(u *unit) {
		if s.peers[p.id] != p {
			return
		}
		if u.now.Sub(p.window) >= time.Second {
			p.count = 0
			p.window = u.now
		}
		p.count++
		if p.count > 150 {
			code = "RATE_LIMITED"
		}
		d, found := deviceBy(u, p.id)
		var fam family
		if !found || d.Revoked || d.Version != p.version || !u.get("family", p.family, &fam) || !s.familyActive(u, fam) {
			s.invalidate(u, p.id)
			return
		}
		if code == "" && str(f, "from") != p.id {
			code = "FORBIDDEN"
		}
		if code == "" && str(f, "to") != "server" {
			unsigned := M{}
			for k, v := range f {
				if k != "sig" {
					unsigned[k] = v
				}
			}
			if integer(f, "key_version") != d.Version || !verify(d.Key, str(f, "sig"), "remoteDesktop/v1/signal", unsigned) {
				code = "UNAUTHENTICATED"
			}
		}
		key := p.id + "/" + id
		digest := hash(canonical)
		if code == "" {
			if old, ok := s.seen[key]; ok && old.until > u.now.Unix() {
				if old.digest != digest {
					code = "CONFLICT"
				} else if str(f, "type") == "relay.request" && (s.sessions[old.sid] == nil || s.sessions[old.sid].expires <= u.now.Unix() || old.ticketUntil <= u.now.Unix()) {
					code = "EXPIRED"
				} else if z := s.sessions[old.sid]; z != nil && z.generation != integer(f, "generation") {
					code = "STALE_GENERATION"
				} else {
					u.onCommit(func() { s.enqueue(p, old.reply) })
					return
				}
			}
		}
		var response func() []byte
		if code == "" {
			switch str(f, "to") {
			case "server":
				code, response = s.administrative(u, p, f)
			default:
				code = s.relayPeer(u, p, f, bytes.Clone(raw), digest)
			}
		}
		if code != "" {
			u.onCommit(func() { s.signalErr(p, id, code) })
			return
		}
		u.onCommit(func() {
			var reply []byte
			if response != nil {
				reply = response()
			} else {
				reply = s.emit(p, "ack", M{"request_id": id}, "", 0)
			}
			ttl := after(u.now, 2*time.Minute)
			if sid := str(f, "sid"); sid != "" {
				ttl = after(u.now, 2*time.Hour)
			}
			var ticketUntil int64
			if str(f, "type") == "relay.request" {
				ticketUntil = min(after(u.now, 10*time.Minute), s.sessions[str(f, "sid")].expires)
			}
			s.seen[key] = receipt{ticketUntil: ticketUntil, digest: digest, until: ttl, reply: reply, sid: str(f, "sid")}
		})
	})
	if err != nil {
		s.mu.Lock()
		s.signalErr(p, id, "UNAVAILABLE")
		s.mu.Unlock()
	}
}
func (s *Server) maintenance() {
	defer s.wg.Done()
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-s.stop:
			return
		case <-ticker.C:
			_ = s.transaction(context.Background(), func(u *unit) {
				u.err = u.r.Prune(u.now.Unix())
				for _, p := range s.peers {
					if p.guestUntil != 0 && u.now.Unix() >= p.guestUntil {
						s.invalidate(u, p.id)
					} else if u.now.Sub(p.last) >= 45*time.Second {
						s.disconnect(u, p, 1001)
					}
				}
				for sid, z := range s.sessions {
					if z.expires <= u.now.Unix() && !u.auditedEnd[sid] {
						s.auditSession(u, sid, z, "session.expired")
					}
				}
				u.onCommit(func() {
					for k, r := range s.seen {
						if r.until <= u.now.Unix() {
							delete(s.seen, k)
						}
					}
					for k, z := range s.sessions {
						if z.expires <= u.now.Unix() {
							delete(s.sessions, k)
						} else {
							z.pruneCandidates(u.now)
						}
					}
				})
			})
		}
	}
}
