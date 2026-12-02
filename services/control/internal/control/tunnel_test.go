package control

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func TestTunnelVisitorLimitsOnlyTrustPrivateSocket(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Linux origin and Unix file permissions")
	}
	server, err := New(NewMemory(), Options{AdminToken: "test-private-admin-password"})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	tcp := httptest.NewServer(server)
	defer tcp.Close()
	dir, err := os.MkdirTemp("", "rd-cf-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	path := filepath.Join(dir, "origin.sock")
	sock, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	tunnel := httptest.NewUnstartedServer(server)
	tunnel.Listener.Close()
	tunnel.Listener = sock
	tunnel.Start()
	defer tunnel.Close()
	tr := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", path)
	}}
	defer tr.CloseIdleConnections()
	private := &http.Client{Transport: tr}
	public, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(M{"public_key": b64.EncodeToString(public)})
	guest := func(c *http.Client, base, ip string, want int) {
		t.Helper()
		r, _ := http.NewRequest("POST", base+"/v1/auth/guest", bytes.NewReader(body))
		r.Header.Set("CF-Connecting-IP", ip)
		r.Header.Set("X-Real-IP", "192.0.2.33")
		r.Header.Set("X-Forwarded-For", "198.51.100.42")
		res, err := c.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != want {
			t.Fatalf("expected %d, got %d", want, res.StatusCode)
		}
	}
	for i := 0; i < 6; i++ {
		guest(tcp.Client(), tcp.URL, "203.0.113.1", 201)
	}
	guest(tcp.Client(), tcp.URL, "203.0.113.2", 429)
	for i := 0; i < 6; i++ {
		guest(private, "http://origin", "203.0.113.1", 201)
	}
	guest(private, "http://origin", "203.0.113.1", 429)
	guest(private, "http://origin", "203.0.113.2", 201)
	admin := func(c *http.Client, base string, secure bool) {
		t.Helper()
		r, _ := http.NewRequest("GET", base+"/admin", nil)
		r.SetBasicAuth("admin", "test-private-admin-password")
		r.Header.Set("X-Forwarded-Proto", "https")
		res, e := c.Do(r)
		if e != nil {
			t.Fatal(e)
		}
		defer res.Body.Close()
		if res.StatusCode != 200 || len(res.Cookies()) != 1 || res.Cookies()[0].Secure != secure {
			t.Fatal("incorrect admin cookie transport")
		}
	}
	admin(private, "http://origin", true)
	admin(tcp.Client(), tcp.URL, false)
}
