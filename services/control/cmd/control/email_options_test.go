package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestSMTPSecretFilesAndFailClosed(t *testing.T) {
	file := filepath.Join(t.TempDir(), "password")
	if err := os.WriteFile(file, []byte("example-secret\n"), 0600); err != nil {
		t.Fatal(err)
	}
	m := map[string]string{"RD_REGISTRATION_EMAIL_VERIFICATION": "true", "RD_SMTP_USERNAME": "sender@example.test", "RD_SMTP_PASSWORD_FILE": file}
	get := func(k string) string { return m[k] }
	o, err := loadOptions(get)
	if err != nil || o.EmailSender == nil {
		t.Fatal(err)
	}
	m["RD_SMTP_PASSWORD"] = "another"
	if _, err = loadOptions(get); err == nil {
		t.Fatal("ambiguous secret source")
	}
	delete(m, "RD_SMTP_PASSWORD_FILE")
	delete(m, "RD_SMTP_PASSWORD")
	if _, err = loadOptions(get); err == nil {
		t.Fatal("no authentication secret")
	}
	m["RD_REGISTRATION_EMAIL_VERIFICATION"] = "false"
	o, err = loadOptions(get)
	if err != nil || o.EmailSender != nil {
		t.Fatal("disabled mode")
	}
}

func TestIndependentLoginMailAndReleaseMetadata(t *testing.T) {
	env := map[string]string{"RD_LOGIN_EMAIL_2FA": "true", "RD_SMTP_USERNAME": "sender@example.test", "RD_SMTP_PASSWORD": "fixture"}
	get := func(k string) string { return env[k] }
	options, err := loadOptions(get)
	if err != nil || options.LoginEmailSender == nil || options.EmailSender != nil || options.LatestRelease != nil {
		t.Fatal("independent mail policy", err)
	}
	env["RD_LOGIN_EMAIL_2FA"] = "invalid"
	if _, err := loadOptions(get); err == nil {
		t.Fatal("invalid flag")
	}
	delete(env, "RD_LOGIN_EMAIL_2FA")
	env["RD_LATEST_RELEASE_JSON"] = "{"
	if _, err := loadOptions(get); err == nil {
		t.Fatal("invalid release JSON")
	}
	delete(env, "RD_LATEST_RELEASE_JSON")
	env["RD_LATEST_MACOS_RELEASE_JSON"] = "null"
	if _, err := loadOptions(get); err == nil {
		t.Fatal("invalid macOS release JSON")
	}
	env["RD_LATEST_MACOS_RELEASE_JSON"] = `{"tag":"v1.0.1"}`
	options, err = loadOptions(get)
	if err != nil || options.LatestMacOSRelease["tag"] != "v1.0.1" || options.LatestRelease != nil {
		t.Fatal("independent macOS release", err)
	}
}
