//go:build unit

package unit

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// Deploy automatico do bifrost (t_2e5798aa, decisao do Vinicius em 31/12):
// Argo CD Image Updater (digest de :edge) + smoke PostSync + Argo CD
// Notifications on-sync-failed via Alertmanager. Sem rollback automatico.

// scripts/smoke.py do Vinny1892/bifrost no merge do bifrost#14 (386e2faf).
// A copia em manifests/bifrost/smoke/smoke.py tem de ser identica: o hook roda
// exatamente o script revisado no repo do app.
const bifrostSmokeSHA256 = "16c4a6c764be1665c2b0d724bf6887da4c8a6ba3878c2cdf8abb759a887b7caf"

// Faixas IPv4 publicadas pela Cloudflare (https://www.cloudflare.com/ips-v4),
// conferidas em 31/12/2026. O smoke sai pela URL publica, como um usuario.
var cloudflareIPv4 = []string{
	"103.21.244.0/22", "103.22.200.0/22", "103.31.4.0/22", "104.16.0.0/13",
	"104.24.0.0/14", "108.162.192.0/18", "131.0.72.0/22", "141.101.64.0/18",
	"162.158.0.0/15", "172.64.0.0/13", "173.245.48.0/20", "188.114.96.0/20",
	"190.93.240.0/20", "197.234.240.0/22", "198.41.128.0/17",
}

// Nenhum arquivo de recurso pode ficar fora do kustomization.yaml: com a
// Application em modo Kustomize, arquivo nao listado simplesmente some do sync.
func TestBifrostKustomizationListsEveryResourceFile(t *testing.T) {
	t.Parallel()
	k := bifrostKustomization(t)
	var listed []string
	for _, r := range dig(k, "resources").([]any) {
		listed = append(listed, r.(string))
	}
	var files []string
	for _, p := range bifrostResourceFiles(t) {
		files = append(files, filepath.Base(p))
	}
	sort.Strings(listed)
	sort.Strings(files)
	if strings.Join(listed, ",") != strings.Join(files, ",") {
		t.Errorf("kustomization resources = %v, files in manifests/bifrost = %v", listed, files)
	}
	// O kustomization nao reescreve namespace/nome de tudo: so gera o
	// ConfigMap do script e fixa o digest.
	for _, forbidden := range []string{"namespace", "namePrefix", "nameSuffix", "patches", "replicas"} {
		if dig(k, forbidden) != nil {
			t.Errorf("kustomization must not set %s", forbidden)
		}
	}
}

func TestBifrostSmokeScriptIsTheReviewedCopy(t *testing.T) {
	t.Parallel()
	k := bifrostKustomization(t)
	gens, _ := dig(k, "configMapGenerator").([]any)
	if len(gens) != 1 || dig(gens[0], "name") != "bifrost-smoke-script" || dig(gens[0], "namespace") != "bifrost" || dig(gens[0], "files", 0) != "smoke/smoke.py" {
		t.Fatalf("configMapGenerator must build bifrost-smoke-script (ns bifrost) from smoke/smoke.py only, got %v", gens)
	}
	raw, err := os.ReadFile(filepath.Join(fortunaArgoDir(t), "manifests", "bifrost", "smoke", "smoke.py"))
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(raw)
	if got := hex.EncodeToString(sum[:]); got != bifrostSmokeSHA256 {
		t.Errorf("smoke.py sha256 = %s, want %s (copy scripts/smoke.py verbatim from the pinned bifrost commit)", got, bifrostSmokeSHA256)
	}
}

func TestBifrostSmokeHookJob(t *testing.T) {
	t.Parallel()
	docs := bifrostResources(t)
	job := findResource(t, docs, "Job", "bifrost-smoke")
	checks := map[string][2]any{
		"hook":                     {dig(job, "metadata", "annotations", "argocd.argoproj.io/hook"), "PostSync"},
		"deletePolicy":             {dig(job, "metadata", "annotations", "argocd.argoproj.io/hook-delete-policy"), "BeforeHookCreation"},
		"backoffLimit":             {dig(job, "spec", "backoffLimit"), 0},
		"activeDeadlineSeconds":    {dig(job, "spec", "activeDeadlineSeconds"), 600},
		"restartPolicy":            {dig(job, "spec", "template", "spec", "restartPolicy"), "Never"},
		"automountSAToken":         {dig(job, "spec", "template", "spec", "automountServiceAccountToken"), false},
		"podLabel":                 {dig(job, "spec", "template", "metadata", "labels", "app"), "bifrost-smoke"},
		"runAsNonRoot":             {dig(job, "spec", "template", "spec", "securityContext", "runAsNonRoot"), true},
		"seccomp":                  {dig(job, "spec", "template", "spec", "securityContext", "seccompProfile", "type"), "RuntimeDefault"},
		"node":                     {dig(job, "spec", "template", "spec", "affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms", 0, "matchExpressions", 0, "values", 0), "vm-regulus-vnic"},
		"readOnlyRootFilesystem":   {dig(job, "spec", "template", "spec", "containers", 0, "securityContext", "readOnlyRootFilesystem"), true},
		"allowPrivilegeEscalation": {dig(job, "spec", "template", "spec", "containers", 0, "securityContext", "allowPrivilegeEscalation"), false},
		"dropCaps":                 {dig(job, "spec", "template", "spec", "containers", 0, "securityContext", "capabilities", "drop", 0), "ALL"},
		"memLimit":                 {dig(job, "spec", "template", "spec", "containers", 0, "resources", "limits", "memory"), "256Mi"},
		"secret":                   {dig(job, "spec", "template", "spec", "containers", 0, "envFrom", 0, "secretRef", "name"), "bifrost-smoke"},
		"scriptVolume":             {dig(job, "spec", "template", "spec", "volumes", 0, "configMap", "name"), "bifrost-smoke-script"},
		"command":                  {strings.Join(flatten(dig(job, "spec", "template", "spec", "containers", 0, "command")), " "), "python3 -I /smoke/smoke.py"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("Job bifrost-smoke %s = %v, want %v", name, check[0], check[1])
		}
	}
	if uid, _ := dig(job, "spec", "template", "spec", "securityContext", "runAsUser").(int); uid == 0 {
		t.Error("smoke Job must run as a non-root UID")
	}
	image, _ := dig(job, "spec", "template", "spec", "containers", 0, "image").(string)
	if !regexp.MustCompile(`^python:3\.13-alpine@sha256:[0-9a-f]{64}$`).MatchString(image) {
		t.Errorf("smoke image %q must be python:3.13-alpine pinned by digest", image)
	}
	baseURL := ""
	for _, e := range dig(job, "spec", "template", "spec", "containers", 0, "env").([]any) {
		name, _ := dig(e, "name").(string)
		if strings.Contains(name, "PASSWORD") || strings.Contains(name, "EMAIL") {
			t.Errorf("env %s must come from Secret bifrost-smoke (envFrom), never inline", name)
		}
		if name == "SMOKE_BASE_URL" {
			baseURL, _ = dig(e, "value").(string)
		}
	}
	// DRILL t_2e5798aa: aceita a URL invalida da falha forcada; revertido no PR seguinte.
	if baseURL != "https://"+bifrostHost && baseURL != "https://smoke-drill.invalid" {
		t.Errorf("SMOKE_BASE_URL = %q, want https://%s (public URL, through Cloudflare)", baseURL, bifrostHost)
	}

	es := findResource(t, docs, "ExternalSecret", "bifrost-smoke")
	if dig(es, "spec", "secretStoreRef", "name") != "onepassword" || dig(es, "spec", "target", "name") != "bifrost-smoke" {
		t.Error("ExternalSecret bifrost-smoke must use the onepassword store and target Secret bifrost-smoke")
	}
	want := map[string]string{"SMOKE_EMAIL": "Bifrost Smoke/username", "SMOKE_PASSWORD": "Bifrost Smoke/password"}
	for _, raw := range dig(es, "spec", "data").([]any) {
		key, _ := dig(raw, "secretKey").(string)
		if want[key] != dig(raw, "remoteRef", "key") {
			t.Errorf("ExternalSecret bifrost-smoke %s = %v, want %s", key, dig(raw, "remoteRef", "key"), want[key])
		}
		delete(want, key)
	}
	if len(want) != 0 {
		t.Errorf("ExternalSecret bifrost-smoke missing %v", want)
	}
}

// O hook so fala com o DNS do cluster e com a Cloudflare em 443.
func TestBifrostSmokeNetworkPolicyEgressOnlyCloudflare(t *testing.T) {
	t.Parallel()
	np := findResource(t, bifrostResources(t), "NetworkPolicy", "bifrost-smoke")
	if dig(np, "spec", "podSelector", "matchLabels", "app") != "bifrost-smoke" {
		t.Fatal("NetworkPolicy bifrost-smoke must select app=bifrost-smoke")
	}
	if ing, _ := dig(np, "spec", "ingress").([]any); len(ing) != 0 {
		t.Errorf("smoke pod takes no ingress, got %v", ing)
	}
	egress, _ := dig(np, "spec", "egress").([]any)
	if len(egress) != 2 {
		t.Fatalf("expected 2 egress rules (DNS, Cloudflare 443), got %d", len(egress))
	}
	dns := egress[0]
	if dig(dns, "to", 0, "podSelector", "matchLabels", "k8s-app") != "kube-dns" || dig(dns, "to", 0, "namespaceSelector", "matchLabels", "kubernetes.io/metadata.name") != "kube-system" {
		t.Error("first egress rule must target kube-dns in kube-system")
	}
	for _, p := range dig(dns, "ports").([]any) {
		if dig(p, "port") != 53 {
			t.Errorf("DNS rule port = %v, want 53", dig(p, "port"))
		}
	}
	cf := egress[1]
	ports, _ := dig(cf, "ports").([]any)
	if len(ports) != 1 || dig(ports[0], "port") != 443 || dig(ports[0], "protocol") != "TCP" {
		t.Errorf("Cloudflare rule must allow only TCP 443, got %v", ports)
	}
	var cidrs []string
	for _, to := range dig(cf, "to").([]any) {
		cidr, _ := dig(to, "ipBlock", "cidr").(string)
		if dig(to, "ipBlock", "except") != nil || dig(to, "podSelector") != nil || dig(to, "namespaceSelector") != nil {
			t.Errorf("Cloudflare rule entries must be plain ipBlocks, got %v", to)
		}
		cidrs = append(cidrs, cidr)
	}
	sort.Strings(cidrs)
	want := append([]string(nil), cloudflareIPv4...)
	sort.Strings(want)
	if strings.Join(cidrs, ",") != strings.Join(want, ",") {
		t.Errorf("smoke egress CIDRs = %v, want exactly the Cloudflare IPv4 ranges %v", cidrs, want)
	}
}

// Sync falho do bifrost (inclusive o hook) vira alerta no Alertmanager, que a
// ponte k3s-alert-bridge-telegram entrega; nenhum token de Telegram no cluster.
func TestBifrostSyncFailureNotifiesThroughAlertmanager(t *testing.T) {
	t.Parallel()
	app := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "bifrost.yaml")), "Application", "bifrost")
	if v, ok := dig(app, "metadata", "annotations", "notifications.argoproj.io/subscribe.on-sync-failed.alertmanager").(string); !ok || v != "" {
		t.Error("Application bifrost must subscribe on-sync-failed to the alertmanager webhook")
	}
	values := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "values", "argocd.yaml"))[0]
	svc, _ := dig(values, "notifications", "notifiers", "service.webhook.alertmanager").(string)
	if !strings.Contains(svc, "url: http://vmalertmanager-vmks.monitoring.svc:9093") {
		t.Errorf("alertmanager webhook must point to the in-cluster Alertmanager, got %q", svc)
	}
	for _, k := range []string{"telegram", "slack"} {
		for key := range dig(values, "notifications", "notifiers").(map[string]any) {
			if strings.Contains(key, k) {
				t.Errorf("notifier %s: delivery to Telegram goes through the Alertmanager bridge, no chat token in the cluster", key)
			}
		}
	}
	trigger, _ := dig(values, "notifications", "triggers", "trigger.on-sync-failed").(string)
	for _, want := range []string{"phase in ['Error', 'Failed']", "app-sync-failed-alertmanager", "oncePer: app.status.operationState?.syncResult?.revision"} {
		if !strings.Contains(trigger, want) {
			t.Errorf("trigger.on-sync-failed must contain %q", want)
		}
	}
	tmpl, _ := dig(values, "notifications", "templates", "template.app-sync-failed-alertmanager").(string)
	for _, want := range []string{"path: /api/v2/alerts", `"alertname":"ArgoCDSyncFailed"`, `"severity":"warning"`, `"endsAt":`} {
		if !strings.Contains(tmpl, want) {
			t.Errorf("template.app-sync-failed-alertmanager must contain %q", want)
		}
	}
}
