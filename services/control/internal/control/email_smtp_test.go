package control

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"fmt"
	"net"
	"net/http/httptest"
	"net/textproto"
	"strings"
	"testing"
	"time"
)

func TestSMTPImplicitTLSSendsVerifiedMail(t *testing.T) {
	// httptest provides an ephemeral test CA/certificate valid for loopback.
	template := httptest.NewTLSServer(nil)
	cert := template.TLS.Certificates[0]
	ca := template.Certificate()
	template.Close()
	for _, mech := range []string{"PLAIN", "LOGIN"} {
		t.Run(mech, func(t *testing.T) {
			listener, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12})
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			port := fmt.Sprint(listener.Addr().(*net.TCPAddr).Port)
			m, err := NewSMTPMailer("127.0.0.1", port, "sender@example.test", "fixture-auth", "sender@example.test")
			if err != nil {
				t.Fatal(err)
			}
			delivered := make(chan error, 1)
			go func() {
				c, err := listener.Accept()
				if err != nil {
					delivered <- err
					return
				}
				defer c.Close()
				_ = c.SetDeadline(time.Now().Add(4 * time.Second))
				rd := textproto.NewReader(bufio.NewReader(c))
				write := func(s string) error { _, e := fmt.Fprint(c, s+"\r\n"); return e }
				expect := func(prefix string) error {
					line, err := rd.ReadLine()
					if err != nil {
						return err
					}
					if !strings.HasPrefix(line, prefix) {
						return fmt.Errorf("unexpected SMTP command")
					}
					return nil
				}
				run := func() error {
					if err := write("220 localhost test mail"); err != nil {
						return err
					}
					if err := expect("EHLO "); err != nil {
						return err
					}
					if err := write("250-localhost\r\n250 AUTH " + mech); err != nil {
						return err
					}
					if mech == "PLAIN" {
						auth := base64.StdEncoding.EncodeToString([]byte("\x00sender@example.test\x00fixture-auth"))
						if err := expect("AUTH PLAIN " + auth); err != nil {
							return err
						}
					} else {
						if err := expect("AUTH LOGIN"); err != nil {
							return err
						}
						for _, field := range [][2]string{{"Username:", "sender@example.test"}, {"Password:", "fixture-auth"}} {
							if err := write("334 " + base64.StdEncoding.EncodeToString([]byte(field[0]))); err != nil {
								return err
							}
							if err := expect(base64.StdEncoding.EncodeToString([]byte(field[1]))); err != nil {
								return err
							}
						}
					}
					if err := write("235 accepted"); err != nil {
						return err
					}
					for _, step := range [][2]string{{"MAIL FROM:<sender@example.test>", "250 OK"}, {"RCPT TO:<target@example.test>", "250 OK"}, {"DATA", "354 go ahead"}} {
						if err := expect(step[0]); err != nil {
							return err
						}
						if err := write(step[1]); err != nil {
							return err
						}
					}
					lines, err := rd.ReadDotLines()
					if err != nil {
						return err
					}
					body := strings.Join(lines, "\n")
					if !strings.Contains(body, "\n007028\n") || strings.Contains(body, "fixture-auth") {
						return fmt.Errorf("incorrect email body")
					}
					if err := write("250 received"); err != nil {
						return err
					}
					if err := expect("QUIT"); err != nil {
						return err
					}
					return write("221 bye")
				}
				delivered <- run()
			}()
			m.roots = x509.NewCertPool()
			m.roots.AddCert(ca)
			if err := m.SendCode(t.Context(), "target@example.test", "007028"); err != nil {
				t.Fatal(err)
			}
			if err := <-delivered; err != nil {
				t.Fatal(err)
			}
		})
	}
	// Trust-store and hostname verification must both precede SMTP credentials.
	server := httptest.NewTLSServer(nil)
	defer server.Close()
	_, port, _ := net.SplitHostPort(server.Listener.Addr().String())
	m, _ := NewSMTPMailer("127.0.0.1", port, "sender@example.test", "fixture", "sender@example.test")
	if err := m.SendCode(t.Context(), "target@example.test", "100001"); err == nil {
		t.Fatal("trusted an unknown certificate")
	}
	m.roots = x509.NewCertPool()
	m.roots.AddCert(server.Certificate())
	m.host = "wrong.example.test"
	if err := m.SendCode(t.Context(), "target@example.test", "100001"); err == nil {
		t.Fatal("trusted a different hostname")
	}
}

func TestSMTPCancelDuringTLSHandshake(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	_, port, _ := net.SplitHostPort(listener.Addr().String())
	m, _ := NewSMTPMailer("127.0.0.1", port, "sender@example.test", "fixture", "sender@example.test")
	ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer cancel()
	start := time.Now()
	if err := m.SendCode(ctx, "target@example.test", "001234"); err == nil || time.Since(start) > 2*time.Second {
		t.Fatal("SMTP did not respect cancellation")
	}
}
