package control

import (
	"bytes"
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
				if json.Unmarshal(b, &manifest) != nil || manifest["start_url"] != "/app/" || manifest["scope"] != "/" || manifest["id"] != "/" || manifest["display"] != "standalone" || manifest["theme_color"] != "#B93F30" || manifest["background_color"] != "#FBF7F2" || manifest["name"] != "筝序 · Kiteclef" {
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
}
