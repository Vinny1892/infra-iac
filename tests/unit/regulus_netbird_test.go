//go:build unit

package unit

import (
	"encoding/json"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func netbirdRender(t *testing.T, args ...string) ([]byte, error) {
	t.Helper()
	path := filepath.Join("..", "..", "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "compute", "vm", "netbird", "render.py")
	return exec.Command("python3", append([]string{path}, args...)...).CombinedOutput()
}

func TestRegulusNetbirdGuard(t *testing.T) {
	closed, err := netbirdRender(t, "closed")
	if err != nil {
		t.Fatalf("cannot render closed guard: %v: %s", err, closed)
	}
	for _, rule := range []string{`iifname "nb-regulus" counter drop`, `oifname "nb-regulus" counter drop`, "hook input", "hook output", "hook forward"} {
		if !strings.Contains(string(closed), rule) {
			t.Errorf("missing closed guard rule: %s", rule)
		}
	}
	if strings.Contains(string(closed), "tcp dport") || strings.Contains(string(closed), "flush ruleset") {
		t.Fatal("closed guard has an opening or global flush")
	}
	opened, err := netbirdRender(t, "open", "100.64.0.2", "100.64.0.3")
	if err != nil {
		t.Fatalf("cannot render open guard: %v: %s", err, opened)
	}
	for _, rule := range []string{`iifname "nb-regulus" ip saddr 100.64.0.2 ip daddr 100.64.0.3 tcp dport 6443 tcp flags & (fin|syn|rst|ack) == syn ct direction original ct state new`, `oifname "nb-regulus" ip saddr 100.64.0.3 ip daddr 100.64.0.2 tcp sport 6443 ct direction reply ct state established`, "ct status dnat counter drop"} {
		if !strings.Contains(string(opened), rule) {
			t.Errorf("missing narrow guard rule: %s", rule)
		}
	}
	if strings.Index(string(opened), "ct status dnat") > strings.Index(string(opened), "tcp dport 6443") {
		t.Error("DNAT drop must precede the 6443 accept")
	}
	if strings.Count(string(closed), "accept") != strings.Count(string(closed), "policy accept") {
		t.Error("closed guard contains an accept rule")
	}
	for _, pair := range [][]string{{"10.42.0.2", "100.64.0.3"}, {"100.64.0.2/32", "100.64.0.3"}, {"100.64.0.2", "100.64.0.2"}, {"::1", "100.64.0.3"}, {"100.64.0.2;flush ruleset", "100.64.0.3"}} {
		if out, err := netbirdRender(t, append([]string{"open"}, pair...)...); err == nil || strings.Contains(string(out), "table inet") {
			t.Errorf("accepted invalid pair: %v", pair)
		}
	}
}

func TestRegulusNetbirdACL(t *testing.T) {
	for _, tc := range []struct {
		args    []string
		enabled bool
	}{{[]string{"policy", "examplepc", "examplereg"}, false}, {[]string{"policy", "examplepc", "examplereg", "--enable"}, true}} {
		out, err := netbirdRender(t, tc.args...)
		if err != nil {
			t.Fatalf("cannot render policy: %v: %s", err, out)
		}
		// Check explicit wire fields as well as their decoded values.
		var raw struct {
			Enabled *bool
			Rules   []struct {
				Enabled, Bidirectional       *bool
				Protocol, Action             string
				Ports, Sources, Destinations []string
			}
		}
		if err := json.Unmarshal(out, &raw); err != nil || raw.Enabled == nil || *raw.Enabled != tc.enabled || len(raw.Rules) != 1 {
			t.Fatalf("unexpected policy: %s (%v)", out, err)
		}
		r := raw.Rules[0]
		if r.Enabled == nil || *r.Enabled != tc.enabled || r.Bidirectional == nil || *r.Bidirectional || r.Protocol != "tcp" || r.Action != "accept" || strings.Join(r.Ports, ",") != "6443" || strings.Join(r.Sources, ",") != "examplepc" || strings.Join(r.Destinations, ",") != "examplereg" {
			t.Fatalf("unexpected rule: %+v", r)
		}
	}
	for _, args := range [][]string{{"policy", "samepeer", "samepeer"}, {"policy", "All", "examplereg"}} {
		if _, err := netbirdRender(t, args...); err == nil {
			t.Errorf("accepted invalid groups: %v", args)
		}
	}
}
