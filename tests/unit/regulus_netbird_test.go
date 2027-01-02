//go:build unit

package unit

import (
	"encoding/json"
	"os"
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
	// Format-only validation: "All"/"Bad-ID!"/short values are rejected because of
	// their shape, not because they are the All group. The real All group ID is a
	// lowercase xid and passes this check (asserted below); exclusivity is proven
	// only by the runbook read-back (one peer per group, by ID).
	for _, args := range [][]string{{"policy", "samepeer", "samepeer"}, {"policy", "All", "examplereg"}, {"policy", "Bad-ID!", "examplereg"}, {"policy", "short", "examplereg"}} {
		if _, err := netbirdRender(t, args...); err == nil {
			t.Errorf("accepted malformed or equal group IDs: %v", args)
		}
	}
	if out, err := netbirdRender(t, "policy", "cq5b3o2k3nfc73f4h0kg", "examplereg"); err != nil {
		t.Fatalf("xid-shaped ID (as the All group has) must pass format check; render is not an All-group guard: %v: %s", err, out)
	}
}

func netbirdFile(t *testing.T, parts ...string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(append([]string{"..", ".."}, parts...)...))
	if err != nil {
		t.Fatalf("cannot read %v: %v", parts, err)
	}
	return string(b)
}

// B1 (t_e846fcac): NetBird 0.86.1 defaults state to /var/lib/netbird and imports
// legacy /etc/netbird/config.json (and /etc/wiretrustee via handleRebrand) on
// first start; the unit and runbook must isolate state and refuse legacy leftovers.
func TestRegulusNetbirdStateIsolation(t *testing.T) {
	unit := netbirdFile(t, "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "compute", "vm", "netbird", "netbird-regulus.service")
	service := unit[strings.Index(unit, "[Service]"):]
	for _, line := range []string{
		"Environment=NB_STATE_DIR=/var/lib/netbird-regulus NB_RUNTIME_DIR=/run/netbird-regulus",
		"StateDirectory=netbird-regulus",
		"RuntimeDirectory=netbird-regulus",
		"--config /var/lib/netbird-regulus/default.json",
		"--daemon-addr unix:///run/netbird-regulus/control.sock",
	} {
		if !strings.Contains(service, "\n"+line) && !strings.Contains(service, " "+line) {
			t.Errorf("unit [Service] missing %q", line)
		}
	}
	for _, line := range []string{"AssertPathExists=!/etc/netbird/config.json", "AssertPathExists=!/etc/wiretrustee/config.json"} {
		if !strings.Contains(unit[:strings.Index(unit, "[Service]")], "\n"+line+"\n") {
			t.Errorf("unit [Unit] missing %q", line)
		}
	}
	for _, l := range strings.Split(unit, "\n") {
		if strings.HasPrefix(l, "Environment") && strings.Contains(l, "NB_DNS_STATE_FILE") {
			t.Error("NB_DNS_STATE_FILE would move state.json out of NB_STATE_DIR")
		}
	}
	doc := netbirdFile(t, "docs", "NETBIRD-REGULUS.md")
	start := strings.Index(doc, "# na Regulus, como root")
	if start < 0 {
		t.Fatal("install block not found in runbook")
	}
	block := doc[start:]
	block = block[:strings.Index(block, "```")]
	precheck := strings.Index(block, "for p in ")
	install := strings.Index(block, "install ")
	if precheck < 0 || install < 0 || precheck > install {
		t.Fatal("legacy-state precheck must run before any install step")
	}
	for _, p := range []string{"/etc/netbird ", "/etc/wiretrustee ", "/var/lib/netbird ", "/var/run/netbird ", "/run/netbird ", "/var/lib/netbird-regulus "} {
		if !strings.Contains(block[precheck:install], p) {
			t.Errorf("install precheck does not abort on %s", strings.TrimSpace(p))
		}
	}
	if !strings.Contains(block[precheck:install], "exit 1") {
		t.Error("install precheck must abort")
	}
}
