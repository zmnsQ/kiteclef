package control

import (
	"crypto/ed25519"
	"time"
)

var guestScopes = []string{"view", "audio", "input"}

// A guest has no account record, login address, password or directory rights.
// The synthetic owner and device IDs are assigned by the server. The family
// cannot claim another identity or change the key selected at bootstrap.
func (s *Server) startGuest(u *unit, o call) result {
	key := str(o.data, "public_key")
	b, err := b64.Strict().DecodeString(key)
	if err != nil || len(b) != ed25519.PublicKeySize {
		return fail("INVALID_MESSAGE")
	}
	// Bound surviving anonymous reservations across all source addresses and
	// rate-limit repeat callers without relying on untrusted proxy headers.
	if !rate(u, "guest-attempts", 600, time.Minute) ||
		!rate(u, "guest-ip:"+o.source, 6, time.Hour) ||
		!rate(u, "guest-created", 240, time.Hour) {
		return fail("RATE_LIMITED")
	}
	f := family{ID: uuid(), Account: uuid(), GuestDevice: uuid(), GuestKey: key,
		Login: u.now.Unix(), Until: after(u.now, time.Hour)}
	u.put("family", f.ID, f, f.Until)
	u.put("guest_device", f.GuestDevice, f.ID, f.Until)
	out := issue(u, f)
	out.body.(M)["device_id"] = f.GuestDevice
	return out
}

func (s *Server) endGuest(u *unit, f family) result {
	if f.GuestDevice == "" {
		return fail("FORBIDDEN")
	}
	f.Revoked = true
	u.put("family", f.ID, f, f.Until)
	s.invalidateDeviceCredentials(u, f.GuestDevice)
	u.del("device", f.GuestDevice)
	// Keep the reservation until its original expiry. Stale grants and
	// challenges can never be rebound to an ordinary account's new device.
	return good(nil)
}

// All newly added authenticated routes default to denied for guests.
func (s *Server) guestAccess(u *unit, o call) bool {
	id := o.auth.GuestDevice
	switch o.op.ID {
	case "endGuest":
		return true
	case "createChallenge":
		purpose := str(o.data, "purpose")
		return str(o.data, "device_id") == id && (purpose == "register" || purpose == "socket")
	case "registerDevice":
		return str(o.data, "device_id") == id && str(o.data, "public_key") == o.auth.GuestKey
	case "issueSocketTicket":
		return o.dev == id
	case "issueAccessCode":
		scopes := stringsOf(o.data["scopes"])
		return o.dev == id && includes(scopes, "view") && subset(scopes, guestScopes)
	case "getDevice":
		if o.dev == id {
			return true
		}
		// Only expose the authenticated sender of a live invitation to this
		// guest. Unrelated accounts, even if present in an ACL, stay private.
		for _, z := range s.sessions {
			if z.host == id && z.viewer == o.dev && z.expires > u.now.Unix() {
				return true
			}
		}
	}
	return false
}
