//go:build unit

package unit

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// hermes-share (repo Vinny1892/hermes) em airdrop.vinny.dev.br. Aprovacoes:
// PVC 4Gi sem backup (t_29cff611) e dominio airdrop
// (hermes/leo:decisions/hermes-share-dominio-airdrop.md). hermes.vinny.dev.br
// e reservado para outro uso e nao pode aparecer aqui.
const hermesShareHost = "airdrop.vinny.dev.br"

func hermesShareResources(t *testing.T) []map[string]any {
	t.Helper()
	dir := filepath.Join(fortunaArgoDir(t), "manifests", "hermes-share")
	paths, err := filepath.Glob(filepath.Join(dir, "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) == 0 {
		t.Fatal("manifests/hermes-share has no manifests")
	}
	return loadYAMLDocs(t, paths...)
}

func TestHermesShareApplicationIsRestricted(t *testing.T) {
	t.Parallel()
	app := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "hermes-share.yaml")), "Application", "hermes-share")
	checks := map[string][2]any{
		"project":     {dig(app, "spec", "project"), "oci-workloads"},
		"revision":    {dig(app, "spec", "source", "targetRevision"), "master"},
		"path":        {dig(app, "spec", "source", "path"), "oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/hermes-share"},
		"namespace":   {dig(app, "spec", "destination", "namespace"), "hermes-share"},
		"prune":       {dig(app, "spec", "syncPolicy", "automated", "prune"), true},
		"selfHeal":    {dig(app, "spec", "syncPolicy", "automated", "selfHeal"), true},
		"psa-enforce": {dig(app, "spec", "syncPolicy", "managedNamespaceMetadata", "labels", "pod-security.kubernetes.io/enforce"), "restricted"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("Application hermes-share %s = %v, want %v", name, check[0], check[1])
		}
	}
	opts, _ := dig(app, "spec", "syncPolicy", "syncOptions").([]any)
	if !containsAny(opts, "CreateNamespace=true") {
		t.Errorf("Application hermes-share must create its namespace, syncOptions = %v", opts)
	}
}

func TestHermesShareDeploymentHonorsRuntimeContract(t *testing.T) {
	t.Parallel()
	docs := hermesShareResources(t)
	deploy := findResource(t, docs, "Deployment", "hermes-share")
	pod := dig(deploy, "spec", "template", "spec")
	containers, _ := dig(pod, "containers").([]any)
	if len(containers) != 1 {
		t.Fatalf("expected exactly one container, got %d", len(containers))
	}
	c := containers[0]
	image, _ := dig(c, "image").(string)
	if !regexp.MustCompile(`^ghcr\.io/vinny1892/hermes:v0\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$`).MatchString(image) {
		t.Errorf("image %q must be a v0.x release pinned by digest", image)
	}
	if strings.HasSuffix(image, "@sha256:"+strings.Repeat("0", 64)) {
		t.Error("placeholder digest: pin the real multi-arch index digest of the release")
	}
	checks := map[string][2]any{
		// 0 durante a migracao para bifrost (t_39fdbea1): o volume precisa desanexar.
		"replicas":                 {dig(deploy, "spec", "replicas"), 0},
		"strategy":                 {dig(deploy, "spec", "strategy", "type"), "Recreate"},
		"automountSAToken":         {dig(pod, "automountServiceAccountToken"), false},
		"runAsNonRoot":             {dig(pod, "securityContext", "runAsNonRoot"), true},
		"runAsUser":                {dig(pod, "securityContext", "runAsUser"), 999},
		"runAsGroup":               {dig(pod, "securityContext", "runAsGroup"), 999},
		"fsGroup":                  {dig(pod, "securityContext", "fsGroup"), 999},
		"seccomp":                  {dig(pod, "securityContext", "seccompProfile", "type"), "RuntimeDefault"},
		"allowPrivilegeEscalation": {dig(c, "securityContext", "allowPrivilegeEscalation"), false},
		"dropCaps":                 {dig(c, "securityContext", "capabilities", "drop", 0), "ALL"},
		"cpuRequest":               {dig(c, "resources", "requests", "cpu"), "50m"},
		"memRequest":               {dig(c, "resources", "requests", "memory"), "96Mi"},
		"cpuLimit":                 {dig(c, "resources", "limits", "cpu"), "500m"},
		"memLimit":                 {dig(c, "resources", "limits", "memory"), "256Mi"},
		"port":                     {dig(c, "ports", 0, "containerPort"), 8080},
		"readiness":                {dig(c, "readinessProbe", "httpGet", "path"), "/healthz"},
		"liveness":                 {dig(c, "livenessProbe", "httpGet", "path"), "/healthz"},
		"startup":                  {dig(c, "startupProbe", "httpGet", "path"), "/healthz"},
		"nodeAffinityKey":          {dig(pod, "affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms", 0, "matchExpressions", 0, "key"), "kubernetes.io/hostname"},
		"nodeAffinityNode":         {dig(pod, "affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms", 0, "matchExpressions", 0, "values", 0), "vm-regulus-vnic"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("Deployment hermes-share %s = %v, want %v", name, check[0], check[1])
		}
	}

	wantSecrets := map[string]bool{"HERMES_DB_KEY": true, "ADMIN_EMAIL": true, "ADMIN_PASSWORD": true}
	config := ""
	for _, raw := range dig(c, "env").([]any) {
		name, _ := dig(raw, "name").(string)
		if name == "HERMES_CONFIG" {
			config, _ = dig(raw, "value").(string)
		}
		if wantSecrets[name] {
			if dig(raw, "value") != nil || dig(raw, "valueFrom", "secretKeyRef", "name") != "hermes-share" || dig(raw, "valueFrom", "secretKeyRef", "key") != name {
				t.Errorf("secret env %s must come from Secret hermes-share key %s", name, name)
			}
			delete(wantSecrets, name)
		}
	}
	if len(wantSecrets) != 0 {
		t.Errorf("missing secret envs: %v", wantSecrets)
	}
	if config != "/etc/hermes/hermes.toml" {
		t.Errorf("HERMES_CONFIG = %q, want /etc/hermes/hermes.toml", config)
	}
}

// 4Gi aprovado, sem backup remoto por decisao (cache TTL 7d).
func TestHermesShareHasOneApprovedVolumeAndNoRemoteBackup(t *testing.T) {
	t.Parallel()
	docs := hermesShareResources(t)
	pvcs := 0
	for _, doc := range docs {
		switch doc["kind"] {
		case "PersistentVolumeClaim":
			pvcs++
			if dig(doc, "metadata", "name") != "hermes-data" || dig(doc, "spec", "storageClassName") != "longhorn" || dig(doc, "spec", "resources", "requests", "storage") != "4Gi" || dig(doc, "spec", "accessModes", 0) != "ReadWriteOnce" {
				t.Errorf("PVC must be hermes-data, longhorn, RWO, exactly 4Gi: %v", doc)
			}
			if labels, _ := dig(doc, "metadata", "labels").(map[string]any); labels != nil {
				for key := range labels {
					if strings.HasPrefix(key, "recurring-job") {
						t.Errorf("hermes-data must not opt into Longhorn recurring jobs (backup=none): %s", key)
					}
				}
			}
		case "RecurringJob":
			t.Error("hermes-share must not add a Longhorn RecurringJob (backup=none approved)")
		case "Service":
			if dig(doc, "spec", "type") != "ClusterIP" {
				t.Errorf("Service %v must be ClusterIP", dig(doc, "metadata", "name"))
			}
		}
	}
	if pvcs != 1 {
		t.Errorf("expected exactly one PVC, got %d", pvcs)
	}
	pod := dig(findResource(t, docs, "Deployment", "hermes-share"), "spec", "template", "spec")
	mounted := false
	for _, m := range dig(pod, "containers", 0, "volumeMounts").([]any) {
		if dig(m, "name") == "data" && dig(m, "mountPath") == "/var/lib/hermes" {
			mounted = true
		}
	}
	if !mounted || dig(pod, "volumes", 0, "persistentVolumeClaim", "claimName") != "hermes-data" {
		t.Error("PVC hermes-data must be mounted at /var/lib/hermes")
	}
}

func TestHermesShareConfigHasNoS3AndApprovedLimits(t *testing.T) {
	t.Parallel()
	cm := findResource(t, hermesShareResources(t), "ConfigMap", "hermes-config")
	toml, _ := dig(cm, "data", "hermes.toml").(string)
	for _, want := range []string{
		`base_url        = "https://` + hermesShareHost + `"`,
		`url = "sqlite:/var/lib/hermes/hermes.db"`,
		`path = "/var/lib/hermes/uploads"`,
		`default_quota       = "3GB"`,
		`max_upload_size = "100MB"`,
	} {
		if !strings.Contains(toml, want) {
			t.Errorf("hermes.toml must contain %q", want)
		}
	}
	if strings.Contains(toml, "[storage.s3]") || strings.Contains(toml, "[turn]") {
		t.Error("R2/S3 and TURN stay off without cost consent")
	}
}

func TestHermesShareExternalSecretUsesOnlyItsItem(t *testing.T) {
	t.Parallel()
	es := findResource(t, hermesShareResources(t), "ExternalSecret", "hermes-share")
	if dig(es, "spec", "secretStoreRef", "name") != "onepassword" || dig(es, "spec", "secretStoreRef", "kind") != "ClusterSecretStore" || dig(es, "spec", "target", "name") != "hermes-share" {
		t.Error("ExternalSecret must use ClusterSecretStore onepassword and target Secret hermes-share")
	}
	// A chave do SQLCipher nunca pode sumir junto com um prune.
	if dig(es, "spec", "target", "deletionPolicy") != "Retain" {
		t.Error("ExternalSecret hermes-share must keep deletionPolicy Retain (HERMES_DB_KEY)")
	}
	want := map[string]string{
		"HERMES_DB_KEY":  "Hermes Share/db-key",
		"ADMIN_EMAIL":    "Hermes Share/admin-email",
		"ADMIN_PASSWORD": "Hermes Share/admin-password",
	}
	for _, raw := range dig(es, "spec", "data").([]any) {
		key, _ := dig(raw, "secretKey").(string)
		if want[key] != dig(raw, "remoteRef", "key") {
			t.Errorf("ExternalSecret mapping %s = %v, want %s", key, dig(raw, "remoteRef", "key"), want[key])
		}
		delete(want, key)
	}
	if len(want) != 0 {
		t.Errorf("missing secret mappings: %v", want)
	}
}

func TestHermesShareIngressTLSRateLimitAndStreaming(t *testing.T) {
	t.Parallel()
	docs := hermesShareResources(t)
	cert := findResource(t, docs, "Certificate", "airdrop-vinny-dev-br")
	if dig(cert, "spec", "issuerRef", "name") != "letsencrypt-prod" || dig(cert, "spec", "dnsNames", 0) != hermesShareHost {
		t.Errorf("Certificate must use letsencrypt-prod for %s", hermesShareHost)
	}
	ing := findResource(t, docs, "Ingress", "hermes-share")
	if dig(ing, "spec", "ingressClassName") != "traefik" || dig(ing, "spec", "rules", 0, "host") != hermesShareHost || dig(ing, "spec", "tls", 0, "secretName") != "hermes-share-tls" {
		t.Errorf("Ingress must publish %s through Traefik with hermes-share-tls", hermesShareHost)
	}
	if dig(ing, "metadata", "annotations", "external-dns.alpha.kubernetes.io/hostname") != hermesShareHost {
		t.Errorf("Ingress external-dns hostname must be %s", hermesShareHost)
	}
	mws, _ := dig(ing, "metadata", "annotations", "traefik.ingress.kubernetes.io/router.middlewares").(string)
	if mws != "hermes-share-redirect-https@kubernetescrd,hermes-share-rate-limit@kubernetescrd" {
		t.Errorf("Ingress middlewares = %q", mws)
	}
	rl := findResource(t, docs, "Middleware", "rate-limit")
	if dig(rl, "spec", "rateLimit", "average") != 20 || dig(rl, "spec", "rateLimit", "burst") != 50 || dig(rl, "spec", "rateLimit", "sourceCriterion", "ipStrategy", "depth") != 1 {
		t.Error("rate-limit must be average 20, burst 50, per client IP (ipStrategy.depth 1)")
	}
	redirect := findResource(t, docs, "Middleware", "redirect-https")
	if dig(redirect, "spec", "redirectScheme", "scheme") != "https" || dig(redirect, "spec", "redirectScheme", "permanent") != true {
		t.Error("redirect-https must permanently redirect to HTTPS")
	}
	// 100 MB em streaming: nenhum Middleware buffering.
	for _, doc := range docs {
		if doc["kind"] == "Middleware" && dig(doc, "spec", "buffering") != nil {
			t.Errorf("Middleware %v must not buffer/limit request bodies", dig(doc, "metadata", "name"))
		}
	}
	np := findResource(t, docs, "NetworkPolicy", "hermes-share")
	if dig(np, "spec", "ingress", 0, "ports", 0, "port") != 8080 {
		t.Error("NetworkPolicy must admit Traefik on 8080")
	}

	raw, err := os.ReadFile(filepath.Join(fortunaArgoDir(t), "..", "dns", "terragrunt.hcl"))
	if err != nil {
		t.Fatal(err)
	}
	dns := string(raw)
	if !strings.Contains(dns, `\"`+hermesShareHost+`\"`) || !strings.Contains(dns, `ref         = "airdrop-no-rocket-loader"`) {
		t.Errorf("dns must put %s in k3s-origin-full-strict and disable Rocket Loader for it", hermesShareHost)
	}
	for _, doc := range docs {
		if strings.Contains(strings.ToLower(strings.Join(flatten(doc), " ")), "hermes.vinny.dev.br") {
			t.Error("hermes.vinny.dev.br is reserved for another use and must not be created")
		}
	}
}

func flatten(v any) []string {
	switch x := v.(type) {
	case map[string]any:
		var out []string
		for _, val := range x {
			out = append(out, flatten(val)...)
		}
		return out
	case []any:
		var out []string
		for _, val := range x {
			out = append(out, flatten(val)...)
		}
		return out
	case string:
		return []string{x}
	}
	return nil
}
