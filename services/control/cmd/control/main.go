package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"

	"syscall"
	"time"

	"remotedesktop/control/internal/control"
)

func main() {
	if e := run(); e != nil {
		log.Fatal(e)
	}
}
func run() error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	var st control.Store = control.NewMemory()
	var err error
	rawKey := os.Getenv("CONTROL_KEY")
	var key []byte
	if rawKey != "" {
		key, err = base64.RawURLEncoding.Strict().DecodeString(rawKey)
		if err != nil || len(key) != 32 {
			return fmt.Errorf("CONTROL_KEY must encode 32 bytes (base64url without padding)")
		}
	}
	if url := os.Getenv("DATABASE_URL"); url != "" {
		if len(key) == 0 {
			return fmt.Errorf("PostgreSQL mode requires stable CONTROL_KEY")
		}
		st, err = control.OpenPostgres(ctx, url)
		if err != nil {
			return fmt.Errorf("database initialization failed: %w", err)
		}
	}
	defer st.Close()
	opts, e := loadOptions(os.Getenv)
	if e != nil {
		return e
	}
	opts.Key = key
	svc, e := control.New(st, opts)
	if e != nil {
		return e
	}
	defer svc.Close()
	email, password := os.Getenv("SEED_EMAIL"), os.Getenv("SEED_PASSWORD")
	if (email == "") != (password == "") {
		return fmt.Errorf("SEED_EMAIL and SEED_PASSWORD must be configured together")
	}
	if email != "" {
		if _, e = svc.Seed(ctx, email, password); e != nil {
			return e
		}
	}
	addr := os.Getenv("CONTROL_ADDR")
	if addr == "" {
		addr = "127.0.0.1:8080"
	}
	cert, priv := os.Getenv("TLS_CERT"), os.Getenv("TLS_KEY")
	if (cert == "") != (priv == "") {
		return fmt.Errorf("TLS_CERT and TLS_KEY must be configured together")
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return err
	}
	if cert == "" && host != "localhost" && !net.ParseIP(host).IsLoopback() {
		return fmt.Errorf("cleartext listener must bind loopback; configure TLS_CERT and TLS_KEY")
	}
	srv := http.Server{Addr: addr, Handler: svc, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: 45 * time.Second, MaxHeaderBytes: 16 << 10}
	done := make(chan error, 2)
	defer srv.Close()
	if path := os.Getenv("CONTROL_TUNNEL_SOCKET"); path != "" {
		directory, err := os.Stat(filepath.Dir(path))
		if err != nil || !filepath.IsAbs(path) || !directory.IsDir() || directory.Mode().Perm()&0027 != 0 {
			return errors.New("CONTROL_TUNNEL_SOCKET requires an absolute path in a private directory (0750 or stricter)")
		}
		socket, err := net.Listen("unix", path)
		if err != nil {
			return fmt.Errorf("listen on tunnel socket: %w", err)
		}
		defer socket.Close()
		if err := os.Chmod(path, 0660); err != nil {
			return err
		}
		go func() { done <- srv.Serve(socket) }()
	}
	go func() {
		if cert != "" {
			done <- srv.ListenAndServeTLS(cert, priv)
		} else {
			done <- srv.ListenAndServe()
		}
	}()
	log.Printf("control listening on %s", addr)
	select {
	case e = <-done:
	case <-ctx.Done():
		timeout, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		e = srv.Shutdown(timeout)
	}
	if errors.Is(e, http.ErrServerClosed) {
		return nil
	}
	return e
}
