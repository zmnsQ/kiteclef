package control

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"remotedesktop/control/internal/contract"
)

// Old grants must not acquire either desktop capability. The exact same signed
// scope set must survive the assistance code, invitation and approval.
func TestDesktopExtensionScopesRequireAnExplicitGrant(t *testing.T) {
	l := newLab(t, NewMemory())
	viewer, host := l.actor("extensions-viewer@test.example"), l.actor("extensions-host@test.example")
	l.register(viewer)
	l.register(host)
	l.connect(viewer)
	l.connect(host)
	raw, err := os.ReadFile(filepath.Join(protocol, "vectors.json"))
	if err != nil {
		t.Fatal(err)
	}
	formats := parse(raw)["signaling"].([]any)[0].(M)["payload"].(M)["formats"]
	for _, scope := range []string{"terminal", "seamless"} {
		issue := func(scopes []string) string {
			code := l.req("POST", "/devices/"+host.id+"/access-codes", host.token, M{"scopes": scopes}, uuid(), 201)
			grant := l.req("POST", "/access-codes/redeem", viewer.token, M{"code": code["code"], "viewer_device_id": viewer.id}, uuid(), 201)
			return str(grant, "grant_id")
		}
		sid := uuid()
		requested := []string{"view", scope}
		payload := M{"mode": "builtin.rtc", "scopes": requested, "formats": formats, "expires_at": stamp(time.Unix(l.now.Load()+50, 0)), "grant_id": issue([]string{"view"})}
		l.send(viewer, host.id, "session.invite", sid, 1, payload)
		l.expectErr(viewer, "FORBIDDEN")
		payload["grant_id"] = issue(requested)
		invite := l.forward(viewer, host, "session.invite", sid, 1, payload)
		accept := M{"mode": "builtin.rtc", "granted": []string{"view", "terminal", "seamless"}, "invite_hash": hash(contract.Bytes(invite)), "expires_at": stamp(time.Unix(l.now.Load()+300, 0))}
		l.send(host, viewer.id, "session.accept", sid, 1, accept)
		l.expectErr(host, "FORBIDDEN")
		accept["granted"] = requested
		l.forward(host, viewer, "session.accept", sid, 1, accept)
		l.forward(viewer, host, "session.close", sid, 1, M{"reason": "user"})
	}
}
