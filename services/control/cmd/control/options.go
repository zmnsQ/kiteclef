package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strconv"
	"strings"

	"remotedesktop/control/internal/control"
)

func csv(s string) []string {
	var out []string
	for _, item := range strings.Split(s, ",") {
		if v := strings.TrimSpace(item); v != "" {
			out = append(out, v)
		}
	}
	return out
}
func loadOptions(get func(string) string) (control.Options, error) {
	c := control.Options{
		RegistrationMode: get("REGISTRATION_MODE"), InviteCodes: csv(get("REGISTRATION_INVITE_CODES")), AdminToken: get("ADMIN_TOKEN"),
		TURNSecret: get("TURN_SECRET"), TURNURLs: csv(get("TURN_URLS")), STUNURLs: csv(get("STUN_URLS")), TrustedProxy: get("TRUSTED_PROXY_IP"),
	}
	for name, dest := range map[string]*control.M{
		"RD_LATEST_RELEASE_JSON":         &c.LatestRelease,
		"RD_LATEST_MACOS_RELEASE_JSON":   &c.LatestMacOSRelease,
		"RD_LATEST_ANDROID_RELEASE_JSON": &c.LatestAndroidRelease,
	} {
		if raw := get(name); raw != "" {
			if len(raw) > 65536 || json.Unmarshal([]byte(raw), dest) != nil || *dest == nil {
				return c, errors.New("invalid " + name)
			}
		}
	}
	if err := emailOptions(&c, get); err != nil {
		return c, err
	}
	if raw := get("RELAY_MONTHLY_QUOTA"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			return c, errors.New("invalid RELAY_MONTHLY_QUOTA")
		}
		c.MonthlyRelayQuota = &n
	}
	raw, path := get("RELAY_NODES_JSON"), get("RELAY_NODES_FILE")
	if raw != "" && path != "" {
		return c, errors.New("configure either RELAY_NODES_JSON or RELAY_NODES_FILE")
	}
	data := []byte(raw)
	const limit = 256 << 10
	if path != "" {
		f, err := os.Open(path)
		if err != nil {
			return c, err
		}
		defer f.Close()
		data, err = io.ReadAll(io.LimitReader(f, limit+1))
		if err != nil {
			return c, err
		}
	}
	if raw == "" && path == "" {
		return c, nil
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if len(data) > limit || dec.Decode(&c.RelayNodes) != nil || len(c.RelayNodes) == 0 || dec.Decode(new(any)) != io.EOF {
		return c, errors.New("invalid regional relay directory")
	}
	return c, nil
}
