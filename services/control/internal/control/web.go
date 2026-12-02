package control

import (
	"embed"
	"encoding/base64"
	"net"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"strconv"
	"strings"

	"github.com/gorilla/websocket"
)

//go:embed web
var webFiles embed.FS

// Only literal DNS/IP host characters may appear in a CSP source expression.
var webHost = regexp.MustCompile(`^[a-zA-Z0-9.\[\]:-]+$`)

func (s *Server) secureWeb(r *http.Request) bool {
	remote, _, _ := net.SplitHostPort(r.RemoteAddr)
	proxied := fromTunnelSocket(r) || (s.cfg.TrustedProxy != "" && remote == s.cfg.TrustedProxy)
	return r.TLS != nil || (proxied && r.Header.Get("X-Forwarded-Proto") == "https")
}

func (s *Server) installWeb() {
	s.mux.HandleFunc("GET /app", func(w http.ResponseWriter, r *http.Request) {
		dest := *r.URL
		dest.Path = "/app/"
		http.Redirect(w, r, dest.RequestURI(), http.StatusPermanentRedirect)
	})
	for route, file := range map[string]string{
		"/{$}": "index.html", "/app/{$}": "app.html", "/manifest.webmanifest": "manifest.webmanifest",
		"/sw.js": "sw.js", "/apple-touch-icon.png": "assets/apple-touch-icon.png",
		"/assets/{name}": "",
	} {
		s.mux.HandleFunc("GET "+route, func(w http.ResponseWriter, r *http.Request) {
			name := file
			if name == "" {
				part := r.PathValue("name")
				if part == "." || part == ".." || strings.ContainsAny(part, "/\\") {
					http.NotFound(w, r)
					return
				}
				name = "assets/" + part
			}
			contents, err := webFiles.ReadFile("web/" + name)
			if err != nil {
				http.NotFound(w, r)
				return
			}
			types := map[string]string{".html": "text/html; charset=utf-8", ".webmanifest": "application/manifest+json", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8", ".png": "image/png", ".jpg": "image/jpeg", ".svg": "image/svg+xml"}
			mime := types[path.Ext(name)]
			if mime == "" {
				mime = "text/plain; charset=utf-8"
			}
			h := w.Header()
			h.Set("Content-Type", mime)
			connect := "'self'"
			if webHost.MatchString(r.Host) {
				scheme := "ws://"
				if s.secureWeb(r) {
					scheme = "wss://"
				}
				connect += " " + scheme + r.Host
			}
			h.Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; media-src 'self' blob:; connect-src "+connect+"; manifest-src 'self'; worker-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'; form-action 'self'")
			h.Set("Referrer-Policy", "no-referrer")
			h.Set("X-Content-Type-Options", "nosniff")
			h.Set("Permissions-Policy", "camera=(), microphone=(), geolocation=()")
			h.Set("Cache-Control", "no-cache")
			h.Set("Content-Length", strconv.Itoa(len(contents)))
			if r.Method != http.MethodHead {
				_, _ = w.Write(contents)
			}
		})
	}
	s.mux.HandleFunc("GET /web/signal", s.webSocket)
}

// Browser WebSocket constructors cannot attach an Authorization header. Accept
// exactly one single-use device ticket in the offered subprotocols, never in
// a URL or cookie. Only rd.v1 is negotiated and returned to the client.
func (s *Server) webSocket(w http.ResponseWriter, r *http.Request) {
	origin, err := url.Parse(r.Header.Get("Origin"))
	secure := s.secureWeb(r)
	if err != nil || len(r.Header.Values("Origin")) != 1 || origin.User != nil || origin.Path != "" || origin.RawQuery != "" || origin.Fragment != "" || !strings.EqualFold(origin.Host, r.Host) ||
		!(origin.Scheme == "https" && secure || origin.Scheme == "http" && !secure && (origin.Hostname() == "localhost" || net.ParseIP(origin.Hostname()).IsLoopback())) {
		s.sendHTTP(w, fail("FORBIDDEN"))
		return
	}
	ps := websocket.Subprotocols(r)
	if !websocket.IsWebSocketUpgrade(r) || len(ps) != 2 || ps[0] != "rd.v1" || !strings.HasPrefix(ps[1], "rd.ticket.") || r.URL.RawQuery != "" {
		s.sendHTTP(w, fail("INVALID_MESSAGE"))
		return
	}
	t := strings.TrimPrefix(ps[1], "rd.ticket.")
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(t)
	if err != nil || len(decoded) != 32 {
		s.sendHTTP(w, fail("UNAUTHENTICATED"))
		return
	}
	s.authorizedSocket(w, r, t, webViewer)
}
