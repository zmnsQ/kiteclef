package control

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"mime"
	"mime/quotedprintable"
	"net"
	"net/smtp"
	"strconv"
	"strings"
	"time"
)

type SMTPMailer struct {
	host, address, username, password, from string
	roots                                   *x509.CertPool
}

func NewSMTPMailer(host, port, username, password, from string) (*SMTPMailer, error) {
	if port == "" {
		port = "465"
	}
	n, err := strconv.Atoi(port)
	if err != nil || n < 1 || n > 65535 || host == "" || strings.ContainsAny(host, "\r\n /") ||
		username == "" || password == "" || strings.ContainsAny(username+password, "\r\n\x00") || !mailbox(from) {
		return nil, errors.New("invalid registration SMTP settings")
	}
	return &SMTPMailer{host: host, address: net.JoinHostPort(host, port), username: username, password: password, from: from}, nil
}

// TrustPEM configures an explicit trust store only for the SMTP connection.
func (m *SMTPMailer) TrustPEM(bundle []byte) error {
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(bundle) {
		return errors.New("invalid RD_SMTP_CA_FILE")
	}
	m.roots = roots
	return nil
}

func (m *SMTPMailer) SendCode(ctx context.Context, to, code string) error {
	return m.send(ctx, to, code, "注册")
}

type LoginMailer struct{ Mailer *SMTPMailer }

func (m LoginMailer) SendCode(ctx context.Context, to, code string) error {
	return m.Mailer.send(ctx, to, code, "登录")
}
func (m *SMTPMailer) send(ctx context.Context, to, code, purpose string) error {
	if !mailbox(to) || len(code) != 6 || strings.Trim(code, "0123456789") != "" {
		return errors.New("invalid verification email")
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	d := tls.Dialer{Config: &tls.Config{ServerName: m.host, MinVersion: tls.VersionTLS12, RootCAs: m.roots}}
	conn, err := d.DialContext(ctx, "tcp", m.address)
	if err != nil {
		return err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	deadline, _ := ctx.Deadline()
	if err := conn.SetDeadline(deadline); err != nil {
		return err
	}
	c, err := smtp.NewClient(conn, m.host)
	if err != nil {
		return err
	}
	defer c.Close()
	_, mechs := c.Extension("AUTH")
	var auth smtp.Auth
	switch list := strings.Fields(strings.ToUpper(mechs)); {
	case includes(list, "PLAIN"):
		auth = smtp.PlainAuth("", m.username, m.password, m.host)
	case includes(list, "LOGIN"):
		auth = &smtpLogin{m: m}
	default:
		return errors.New("SMTP server does not offer supported authentication")
	}
	if err := c.Auth(auth); err != nil {
		return err
	}
	if err := c.Mail(m.from); err != nil {
		return err
	}
	if err := c.Rcpt(to); err != nil {
		return err
	}
	w, err := c.Data()
	if err != nil {
		return err
	}
	subject := mime.QEncoding.Encode("UTF-8", "筝序"+purpose+"验证码")
	headers := []string{
		"From: Kiteclef <" + m.from + ">", "To: <" + to + ">",
		"Date: " + time.Now().UTC().Format(time.RFC1123Z),
		fmt.Sprintf("Message-ID: <%s@%s>", uuid(), m.host), "Subject: " + subject,
		"MIME-Version: 1.0", "Content-Type: text/plain; charset=utf-8",
		"Content-Transfer-Encoding: quoted-printable", "", "",
	}
	if _, err := io.WriteString(w, strings.Join(headers, "\r\n")); err != nil {
		return err
	}
	body := quotedprintable.NewWriter(w)
	if _, err := fmt.Fprintf(body, "筝序 · Kiteclef\r\n\r\n%s验证码\r\n%s\r\n\r\n请在 10 分钟内填写验证码。如果并非你本人操作，可以忽略此邮件。\r\n", purpose, code); err != nil {
		return err
	}
	if err := body.Close(); err != nil {
		return err
	}
	if err := w.Close(); err != nil {
		return err
	} // DATA 250 is the delivery acknowledgement.
	_ = c.Quit()
	return nil
}

// Some submission servers advertise LOGIN without PLAIN. Only answer the
// expected challenges after verifying the TLS peer and advertised method.
type smtpLogin struct {
	m    *SMTPMailer
	step int
}

func (a *smtpLogin) Start(server *smtp.ServerInfo) (string, []byte, error) {
	if !server.TLS || server.Name != a.m.host {
		return "", nil, errors.New("authenticated TLS required")
	}
	return "LOGIN", nil, nil
}
func (a *smtpLogin) Next(challenge []byte, more bool) ([]byte, error) {
	if !more {
		return nil, nil
	}
	prompt := strings.ToLower(strings.TrimRight(strings.TrimSpace(string(challenge)), ":"))
	switch {
	case a.step == 0 && prompt == "username":
		a.step++
		return []byte(a.m.username), nil
	case a.step == 1 && prompt == "password":
		a.step++
		return []byte(a.m.password), nil
	default:
		return nil, errors.New("unexpected SMTP LOGIN challenge")
	}
}
