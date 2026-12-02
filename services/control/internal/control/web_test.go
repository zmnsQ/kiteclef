package control

import (
	"bytes"
	"context"
	"encoding/json"
	"image/png"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func TestWebShellRoutes(t *testing.T) {
	l := newLabWith(t, NewMemory(), Options{AdminToken: "long-secret-test-admin-only"})
	for _, tc := range []struct {
		path   string
		status int
		mime   string
	}{
		{"/", 200, "text/html"}, {"/app/", 200, "text/html"}, {"/app/unknown", 404, ""}, {"/manifest.webmanifest", 200, "application/manifest+json"},
		{"/sw.js", 200, "text/javascript"}, {"/assets/app.js", 200, "text/javascript"},
		{"/apple-touch-icon.png", 200, "image/png"}, {"/assets/icon-192.png", 200, "image/png"},
		{"/assets/icon-512.png", 200, "image/png"}, {"/healthz", 204, ""},
		{"/v1/instance", 200, "application/json"}, {"/v1/devices", 401, "application/json"},
		{"/admin", 401, ""}, {"/v1/unknown", 404, ""}, {"/no-such-page", 404, ""}, {"/assets/no-such.css", 404, ""},
	} {
		t.Run(tc.path, func(t *testing.T) {
			r, err := l.h.Client().Get(l.h.URL + tc.path)
			if err != nil {
				t.Fatal(err)
			}
			defer r.Body.Close()
			b, err := io.ReadAll(r.Body)
			if err != nil {
				t.Fatal(err)
			}
			if r.StatusCode != tc.status || !strings.HasPrefix(r.Header.Get("Content-Type"), tc.mime) {
				t.Fatalf("unexpected response %d %s", r.StatusCode, r.Header.Get("Content-Type"))
			}
			switch tc.path {
			case "/", "/app/":
				for _, s := range []string{"'self'", "frame-ancestors 'none'", "script-src 'self'", "worker-src 'self'", "connect-src 'self' wss://"} {
					if !strings.Contains(r.Header.Get("Content-Security-Policy"), s) {
						t.Fatalf("CSP missing %s", s)
					}
				}
				if strings.Contains(r.Header.Get("Content-Security-Policy"), "unsafe-") || r.Header.Get("Referrer-Policy") != "no-referrer" {
					t.Fatal("unsafe headers")
				}
				markers := []string{"viewport-fit=cover", "/manifest.webmanifest", "/apple-touch-icon.png"}
				if tc.path == "/" {
					markers = append(markers, "手中牵线", "/assets/site.js", "/app/", "SHA256SUMS.txt")
				} else {
					markers = append(markers, "apple-mobile-web-app-capable", "/assets/app.js", "官网下载")
				}
				for _, s := range markers {
					if !bytes.Contains(b, []byte(s)) {
						t.Fatal(s)
					}
				}
			case "/manifest.webmanifest":
				var manifest map[string]any
				if json.Unmarshal(b, &manifest) != nil || manifest["start_url"] != "/app/" || manifest["scope"] != "/" || manifest["id"] != "/" || manifest["display"] != "standalone" || manifest["theme_color"] != "#FFFFFF" || manifest["background_color"] != "#F7F8FA" || manifest["name"] != "筝序 · Kiteclef" {
					t.Fatal("invalid manifest")
				}
			case "/apple-touch-icon.png", "/assets/icon-192.png", "/assets/icon-512.png":
				cfg, e := png.DecodeConfig(bytes.NewReader(b))
				dim := map[string]int{"/apple-touch-icon.png": 180, "/assets/icon-192.png": 192, "/assets/icon-512.png": 512}[tc.path]
				if e != nil || cfg.Width != dim || cfg.Height != dim {
					t.Fatal("invalid icon dimensions")
				}
			case "/sw.js":
				if bytes.Contains(b, []byte("/v1/")) || !bytes.Contains(b, []byte("!paths.has(url.pathname)")) {
					t.Fatal("service worker allows non-shell requests")
				}
			case "/admin":
				if r.Header.Get("WWW-Authenticate") == "" {
					t.Fatal("admin auth missing")
				}
			}
		})
	}
}

func TestCanonicalWebAppRoute(t *testing.T) {
	l := newLab(t, NewMemory())
	client := *l.h.Client()
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	resp, err := client.Get(l.h.URL + "/app?lang=zh")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusPermanentRedirect || resp.Header.Get("Location") != "/app/?lang=zh" {
		t.Fatalf("unexpected redirect %d %s", resp.StatusCode, resp.Header.Get("Location"))
	}
}

func TestWebSignalOriginAndTicket(t *testing.T) {
	l := newLab(t, NewMemory())
	a := l.actor("web@example.test")
	l.register(a)
	ticket := l.ticket(a)
	dial := func(path, origin string, protocols []string, want int) {
		t.Helper()
		d := websocket.Dialer{Subprotocols: protocols, TLSClientConfig: l.h.Client().Transport.(*http.Transport).TLSClientConfig}
		headers := http.Header{}
		if origin != "" {
			headers.Set("Origin", origin)
		}
		c, r, e := d.Dial("wss"+strings.TrimPrefix(l.h.URL, "https")+path, headers)
		if r == nil {
			t.Fatal(e)
		}
		defer r.Body.Close()
		if r.StatusCode != want {
			t.Fatalf("wanted %d got %d", want, r.StatusCode)
		}
		if c != nil {
			defer c.Close()
			if c.Subprotocol() != "rd.v1" {
				t.Fatal("unexpected negotiated protocol")
			}
		}
	}
	ps := []string{"rd.v1", "rd.ticket." + ticket}
	dial("/web/signal", "https://other.example", ps, 403)
	dial("/web/signal", "", ps, 403)
	dial("/web/signal", strings.Replace(l.h.URL, "https:", "http:", 1), ps, 403)
	dial("/web/signal?region=test", l.h.URL, ps, 400)
	dial("/web/signal", l.h.URL, []string{"rd.v1"}, 400)
	dial("/v1/signal", l.h.URL, ps, 403)
	dial("/web/signal", l.h.URL, ps, 101)
	dial("/web/signal", l.h.URL, ps, 401)
	if ds := l.req("GET", "/devices", a.token, nil, "", 200)["devices"].([]any); len(ds) != 0 {
		t.Fatal("authenticated web viewer appeared in the host directory", ds)
	}
	if d := l.req("GET", "/devices/"+a.id, a.token, nil, "", 200); d["public_key"] != pub(a.priv) {
		t.Fatal("signing identity unavailable after web reconnect")
	}
}

func TestHostDirectoryWithExistingWebIdentities(t *testing.T) {
	l := newLab(t, NewMemory())
	a := l.actor("directory@example.test")
	owner, err := l.s.Seed(context.Background(), "directory@example.test", "fixture-password")
	if err != nil {
		t.Fatal(err)
	}
	// Insert the old JSON representation directly. The browser that created
	// the offline record may never log in again after upgrading the service.
	nativeID := uuid()
	err = l.s.transaction(context.Background(), func(u *unit) {
		legacy := device{ID: a.id, Owner: owner, Name: "筝序网页端", Platform: "ios", Key: pub(a.priv), Version: 1}
		u.put("device", a.id, legacy, 0)
		legacy.ID, legacy.Name = nativeID, "我的 iPhone"
		u.put("device", nativeID, legacy, 0)
	})
	if err != nil {
		t.Fatal(err)
	}
	list := func() []any { return l.req("GET", "/devices", a.token, nil, "", 200)["devices"].([]any) }
	if ds := list(); len(ds) != 1 || ds[0].(M)["device_id"] != nativeID || ds[0].(M)["presence"] != "offline" {
		t.Fatal("expected only the offline native iPhone", ds)
	}
	l.req("GET", "/devices/"+a.id, a.token, nil, "", 200)
	l.connect(a)
	if ds := list(); len(ds) != 2 {
		t.Fatal("native signaling must identify a same-named native client", ds)
	}
}

func TestBrowserRegistrationHiddenBeforeSocket(t *testing.T) {
	l := newLab(t, NewMemory())
	register := func(browser bool) *endpoint {
		t.Helper()
		a := l.actor("same-account@example.test")
		ch := l.challenge(a, "register")
		b, err := json.Marshal(M{"device_id": a.id, "display_name": "同名电脑", "platform": "windows", "public_key": pub(a.priv),
			"challenge_id": ch["challenge_id"], "proof": sign(a.priv, "remoteDesktop/v1/device", M{"challenge": ch, "public_key": pub(a.priv)})})
		if err != nil {
			t.Fatal(err)
		}
		req, err := http.NewRequest(http.MethodPost, l.h.URL+"/v1/devices", bytes.NewReader(b))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+a.token)
		req.Header.Set("Idempotency-Key", uuid())
		if browser {
			req.Header.Set("Origin", l.h.URL)
		}
		resp, err := l.h.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusCreated {
			t.Fatal("device registration status", resp.StatusCode)
		}
		return a
	}
	web := register(true)
	host := register(false)
	directory := l.req("GET", "/devices?limit=1", web.token, nil, "", 200)
	ds := directory["devices"].([]any)
	if len(ds) != 1 || ds[0].(M)["device_id"] != host.id || directory["next_cursor"] != nil {
		t.Fatal("only the native host should occupy a page", directory)
	}
	l.req("GET", "/devices/"+web.id, host.token, nil, "", 200)
}
