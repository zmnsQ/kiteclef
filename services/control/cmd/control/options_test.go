package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestRegionalOptions(t *testing.T) {
	cfg := map[string]string{"REGISTRATION_MODE": "invite", "REGISTRATION_INVITE_CODES": "a-long-invite, second-invite", "RELAY_MONTHLY_QUOTA": "0", "TRUSTED_PROXY_IP": "127.0.0.1"}
	get := func(k string) string { return cfg[k] }
	raw := `[{"id":"primary","region":"local","probe_addr":"127.0.0.1:3478","urls":["turn:localhost"],"secret":"regional-node-secret"}]`
	f := filepath.Join(t.TempDir(), "nodes.json")
	if err := os.WriteFile(f, []byte(raw), 0600); err != nil {
		t.Fatal(err)
	}
	cfg["RELAY_NODES_FILE"] = f
	c, err := loadOptions(get)
	if err != nil || len(c.RelayNodes) != 1 || c.RelayNodes[0].ID != "primary" || len(c.InviteCodes) != 2 || c.MonthlyRelayQuota == nil || *c.MonthlyRelayQuota != 0 {
		t.Fatal("failed to load regional options", err)
	}
	cfg["RELAY_NODES_JSON"] = raw
	if _, err = loadOptions(get); err == nil {
		t.Fatal("conflicting relay sources accepted")
	}
	delete(cfg, "RELAY_NODES_FILE")
	for _, invalid := range []string{"{}", raw + "false", `[{"secret_typo":"unsafe"}]`, "null", "[]"} {
		cfg["RELAY_NODES_JSON"] = invalid
		if _, err = loadOptions(get); err == nil {
			t.Fatalf("accepted invalid relay directory %q", invalid)
		}
	}
}
