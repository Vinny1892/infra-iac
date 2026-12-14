//go:build unit

package unit

import (
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
)

// Ingress publico da OCI por VM (NSG), nao por subnet (security list).
//
// A security list da subnet publica vale para vm-regulus, danebola e mercurio
// ao mesmo tempo. Estes testes travam o desenho de t_2eae7fd8: a lista so
// libera a VCN; 80/443 da vm-regulus so das faixas da Cloudflare; danebola sem
// nenhum ingress publico; rate limit nos hosts HTTP expostos.

func ociRegionDir(t *testing.T) string {
	t.Helper()
	return filepath.Join(repoRoot(t), "oci", "tenancy", "regulus", "us_ashburn_1")
}

func readText(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return strings.ReplaceAll(string(b), "\r\n", "\n")
}

// stripHCLComments remove linhas e trechos de comentario "#" e "//" (os
// arquivos testados nao tem "#" dentro de strings).
func stripHCLComments(s string) string {
	var out []string
	for _, line := range strings.Split(s, "\n") {
		if i := strings.Index(line, "#"); i >= 0 {
			line = line[:i]
		}
		if i := strings.Index(line, "//"); i >= 0 && !strings.Contains(line[:i], "\"") {
			line = line[:i]
		}
		out = append(out, line)
	}
	return strings.Join(out, "\n")
}

func cloudflareIPv4FromTraefikTest() []string {
	var v4 []string
	for _, r := range cloudflareRanges {
		s := r.(string)
		if !strings.Contains(s, ":") {
			v4 = append(v4, s)
		}
	}
	return v4
}

func nsgUnit(t *testing.T) string {
	t.Helper()
	return stripHCLComments(readText(t, filepath.Join(ociRegionDir(t), "network", "nsg", "terragrunt.hcl")))
}

var quotedCIDR = regexp.MustCompile(`"(\d+\.\d+\.\d+\.\d+/\d+)"`)

// A lista do NSG e a do Traefik (trustedIPs) sao a mesma fonte de verdade: se
// a Cloudflare publicar faixa nova e so uma for atualizada, ou a borda nova
// toma timeout no origin, ou o Traefik passa a apagar o XFF dela.
func TestOCINSGCloudflareRangesMatchTraefik(t *testing.T) {
	t.Parallel()
	src := nsgUnit(t)
	m := regexp.MustCompile(`(?s)cloudflare_ipv4\s*=\s*\[(.*?)\]`).FindStringSubmatch(src)
	if m == nil {
		t.Fatal("network/nsg: local cloudflare_ipv4 not found")
	}
	var got []string
	for _, c := range quotedCIDR.FindAllStringSubmatch(m[1], -1) {
		got = append(got, c[1])
	}
	want := cloudflareIPv4FromTraefikTest()
	if !reflect.DeepEqual(got, want) {
		t.Errorf("network/nsg cloudflare_ipv4 = %v, want the IPv4 part of the Traefik trustedIPs %v", got, want)
	}
}

// 80/443 da vm-regulus: so faixas da Cloudflare, nunca 0.0.0.0/0. As regras
// abertas ao mundo do regulus-public sao so as excecoes nao-HTTP aprovadas.
func TestOCIRegulusHTTPOnlyFromCloudflare(t *testing.T) {
	t.Parallel()
	src := nsgUnit(t)
	block := regexp.MustCompile(`(?s)"regulus-public"\s*=\s*\{(.*?)\n    \}`).FindStringSubmatch(src)
	if block == nil {
		t.Fatal(`network/nsg: "regulus-public" block not found`)
	}
	body := block[1]
	for _, port := range []string{"80", "443"} {
		re := regexp.MustCompile(`for cidr in local\.cloudflare_ipv4 : \{ source = cidr, protocol = "6", port = ` + port + `[ ,]`)
		if !re.MatchString(body) {
			t.Errorf("regulus-public: port %s must be generated from local.cloudflare_ipv4", port)
		}
	}
	world := regexp.MustCompile(`\{ source = "0\.0\.0\.0/0", protocol = "(\d+)", port = (\d+)`)
	allowed := map[string]bool{"6/25565": true, "17/9987": true, "6/30033": true, "6/22": true}
	for _, r := range world.FindAllStringSubmatch(body, -1) {
		key := r[1] + "/" + r[2]
		if !allowed[key] {
			t.Errorf("regulus-public: %s open to 0.0.0.0/0 is not an approved exception", key)
		}
	}
}

// A security list e da subnet: qualquer 0.0.0.0/0 nela abriria a porta na
// danebola e no mercurio tambem.
func TestOCISecurityListHasNoWorldIngress(t *testing.T) {
	t.Parallel()
	src := stripHCLComments(readText(t, filepath.Join(ociRegionDir(t), "network", "vcn", "terragrunt.hcl")))
	if strings.Contains(src, "0.0.0.0/0") || strings.Contains(src, "::/0") {
		t.Error("network/vcn: security list must not have any ingress from 0.0.0.0/0 or ::/0; use a per-VNIC NSG (network/nsg)")
	}
}

// Quem recebe NSG e qual. danebola nao recebe nenhum: so trafego da VCN.
func TestOCINSGAttachments(t *testing.T) {
	t.Parallel()
	compute := filepath.Join(ociRegionDir(t), "applications", "compute")
	want := map[string]string{"vm": "regulus-public", "mercurio": "mercurio-public"}
	for unit, nsg := range want {
		src := stripHCLComments(readText(t, filepath.Join(compute, unit, "terragrunt.hcl")))
		if !strings.Contains(src, `nsg_ids = [dependency.nsg.outputs.nsg_ids["`+nsg+`"]]`) {
			t.Errorf("compute/%s must attach NSG %s", unit, nsg)
		}
	}
	danebola := stripHCLComments(readText(t, filepath.Join(compute, "danebola", "terragrunt.hcl")))
	if strings.Contains(danebola, "nsg_ids") {
		t.Error("compute/danebola must not attach any NSG: it has no public ingress by design")
	}
}

// Hosts HTTP expostos com rate limit por IP de cliente (XFF depth 1).
func TestOCIRateLimitOnExposedHosts(t *testing.T) {
	t.Parallel()
	argo := fortunaArgoDir(t)
	for _, ns := range []string{"ai-memory", "monitoring", "mcp"} {
		docs := loadYAMLDocs(t, filepath.Join(argo, "manifests", ns, "middleware-rate-limit.yaml"))
		if len(docs) != 1 || dig(docs[0], "kind") != "Middleware" || dig(docs[0], "metadata", "namespace") != ns {
			t.Errorf("manifests/%s/middleware-rate-limit.yaml: want one Middleware in namespace %s", ns, ns)
			continue
		}
		if dig(docs[0], "spec", "rateLimit", "sourceCriterion", "ipStrategy", "depth") != 1 {
			t.Errorf("%s rate-limit: ipStrategy.depth must be 1 (client IP set by Cloudflare)", ns)
		}
	}

	const key = "traefik.ingress.kubernetes.io/router.middlewares"
	var aiIngress map[string]any
	for _, d := range loadYAMLDocs(t, filepath.Join(argo, "manifests", "ai-memory", "network.yaml")) {
		if dig(d, "kind") == "Ingress" {
			aiIngress = d
		}
	}
	if got, _ := dig(aiIngress, "metadata", "annotations", key).(string); !strings.Contains(got, "ai-memory-rate-limit@kubernetescrd") {
		t.Errorf("ai-memory Ingress %s = %q, want ai-memory-rate-limit@kubernetescrd", key, got)
	}

	vm := loadYAMLDocs(t, filepath.Join(argo, "values", "victoria-metrics.yaml"))
	if got, _ := dig(vm[0], "grafana", "ingress", "annotations", key).(string); !strings.Contains(got, "monitoring-rate-limit@kubernetescrd") {
		t.Errorf("grafana ingress %s = %q, want monitoring-rate-limit@kubernetescrd", key, got)
	}
}
