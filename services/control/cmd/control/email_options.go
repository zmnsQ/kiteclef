package main

import (
	"errors"
	"io"
	"os"
	"strconv"
	"strings"

	"remotedesktop/control/internal/control"
)

func emailOptions(c *control.Options, get func(string) string) error {
	flag := func(name string) (bool, error) {
		raw := get(name)
		if raw == "" {
			return false, nil
		}
		enabled, err := strconv.ParseBool(raw)
		if err != nil {
			return false, errors.New("invalid " + name)
		}
		return enabled, nil
	}
	registration, err := flag("RD_REGISTRATION_EMAIL_VERIFICATION")
	if err != nil {
		return err
	}
	login, err := flag("RD_LOGIN_EMAIL_2FA")
	if err != nil {
		return err
	}
	if !registration && !login {
		return nil
	}
	secret := func(name string) (string, error) {
		value, path := get(name), get(name+"_FILE")
		if path == "" {
			return value, nil
		}
		if value != "" {
			return "", errors.New("set only one of " + name + " or " + name + "_FILE")
		}
		f, e := os.Open(path)
		if e != nil {
			return "", errors.New("cannot read " + name + "_FILE")
		}
		defer f.Close()
		const limit = 4096
		b, e := io.ReadAll(io.LimitReader(f, limit+1))
		if e != nil || len(b) > limit {
			return "", errors.New("invalid secret file for " + name)
		}
		value = strings.TrimSuffix(strings.TrimSuffix(string(b), "\n"), "\r")
		if value == "" {
			return "", errors.New("empty secret file for " + name)
		}
		return value, nil
	}
	password, err := secret("RD_SMTP_PASSWORD")
	if err != nil {
		return err
	}
	key, err := secret("RD_EMAIL_CODE_SECRET")
	if err != nil {
		return err
	}
	c.EmailCodeKey = []byte(key)
	host, username, from := get("RD_SMTP_HOST"), get("RD_SMTP_USERNAME"), get("RD_SMTP_FROM")
	if host == "" {
		host = "smtp.qq.com"
	}
	if from == "" {
		from = username
	}
	mailer, err := control.NewSMTPMailer(host, get("RD_SMTP_PORT"), username, password, from)
	if err != nil {
		return err
	}
	if path := get("RD_SMTP_CA_FILE"); path != "" {
		ca, err := os.ReadFile(path)
		if err != nil {
			return errors.New("cannot read RD_SMTP_CA_FILE")
		}
		if err := mailer.TrustPEM(ca); err != nil {
			return err
		}
	}
	if registration {
		c.EmailSender = mailer
	}
	if login {
		c.LoginEmailSender = control.LoginMailer{Mailer: mailer}
	}
	return nil
}
