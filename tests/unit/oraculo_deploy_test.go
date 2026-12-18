//go:build unit

package unit

import (
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"
)

const oraculoHost = "oraculo.vinny.dev.br"

func oraculoResources(t *testing.T) []map[string]any {
	t.Helper()
	dir := filepath.Join(fortunaArgoDir(t), "manifests", "oraculo")
	paths, err := filepath.Glob(filepath.Join(dir, "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) == 0 {
		t.Fatal("manifests/oraculo has no manifests")
	}
	return loadYAMLDocs(t, paths...)
}

func TestOraculoApplicationIsRestrictedAndAutomated(t *testing.T) {
	t.Parallel()
	app := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "oraculo.yaml")), "Application", "oraculo")
	checks := map[string][2]any{
		"project":     {dig(app, "spec", "project"), "oci-workloads"},
		"revision":    {dig(app, "spec", "source", "targetRevision"), "master"},
		"namespace":   {dig(app, "spec", "destination", "namespace"), "oraculo"},
		"enabled":     {dig(app, "spec", "syncPolicy", "automated", "enabled"), false},
		"prune":       {dig(app, "spec", "syncPolicy", "automated", "prune"), true},
		"selfHeal":    {dig(app, "spec", "syncPolicy", "automated", "selfHeal"), true},
		"psa-enforce": {dig(app, "spec", "syncPolicy", "managedNamespaceMetadata", "labels", "pod-security.kubernetes.io/enforce"), "restricted"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("Application oraculo %s = %v, want %v", name, check[0], check[1])
		}
	}
	opts, _ := dig(app, "spec", "syncPolicy", "syncOptions").([]any)
	if !containsAny(opts, "CreateNamespace=true") {
		t.Errorf("Application oraculo must create its namespace, syncOptions = %v", opts)
	}
}

func TestOraculoDeploymentHonorsRuntimeContract(t *testing.T) {
	t.Parallel()
	docs := oraculoResources(t)
	deploy := findResource(t, docs, "Deployment", "oraculo")
	pod := dig(deploy, "spec", "template", "spec")
	containers, _ := dig(pod, "containers").([]any)
	if len(containers) != 1 {
		t.Fatalf("expected exactly one container, got %d", len(containers))
	}
	c := containers[0]
	image, _ := dig(c, "image").(string)
	if !regexp.MustCompile(`^ghcr\.io/vinny1892/oraculo:v0\.1\.0@sha256:[0-9a-f]{64}$`).MatchString(image) {
		t.Errorf("image %q must be v0.1.0 pinned by digest", image)
	}
	if strings.HasSuffix(image, "@sha256:"+strings.Repeat("0", 64)) {
		app := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "oraculo.yaml")), "Application", "oraculo")
		if dig(app, "spec", "syncPolicy", "automated", "enabled") != false {
			t.Error("placeholder digest is allowed only while automated sync is explicitly disabled")
		}
	}
	checks := map[string][2]any{
		"replicas":                 {dig(deploy, "spec", "replicas"), 1},
		"strategy":                 {dig(deploy, "spec", "strategy", "type"), "Recreate"},
		"node":                     {dig(pod, "nodeSelector", "kubernetes.io/hostname"), "vm-regulus"},
		"automountSAToken":         {dig(pod, "automountServiceAccountToken"), false},
		"runAsNonRoot":             {dig(pod, "securityContext", "runAsNonRoot"), true},
		"runAsUser":                {dig(pod, "securityContext", "runAsUser"), 65532},
		"seccomp":                  {dig(pod, "securityContext", "seccompProfile", "type"), "RuntimeDefault"},
		"allowPrivilegeEscalation": {dig(c, "securityContext", "allowPrivilegeEscalation"), false},
		"readOnlyRootFilesystem":   {dig(c, "securityContext", "readOnlyRootFilesystem"), true},
		"dropCaps":                 {dig(c, "securityContext", "capabilities", "drop", 0), "ALL"},
		"cpuRequest":               {dig(c, "resources", "requests", "cpu"), "100m"},
		"memRequest":               {dig(c, "resources", "requests", "memory"), "128Mi"},
		"cpuLimit":                 {dig(c, "resources", "limits", "cpu"), "500m"},
		"memLimit":                 {dig(c, "resources", "limits", "memory"), "256Mi"},
		"port":                     {dig(c, "ports", 0, "containerPort"), 8000},
		"readiness":                {dig(c, "readinessProbe", "httpGet", "path"), "/up"},
		"readinessPort":            {dig(c, "readinessProbe", "httpGet", "port"), "http"},
		"liveness":                 {dig(c, "livenessProbe", "httpGet", "path"), "/up"},
		"livenessPort":             {dig(c, "livenessProbe", "httpGet", "port"), "http"},
		"startup":                  {dig(c, "startupProbe", "httpGet", "path"), "/up"},
		"startupPort":              {dig(c, "startupProbe", "httpGet", "port"), "http"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("Deployment oraculo %s = %v, want %v", name, check[0], check[1])
		}
	}

	wantEnv := map[string]string{
		"APP_ENV": "production", "APP_DEBUG": "false", "APP_URL": "https://" + oraculoHost,
		"DATABASE_URL": "sqlite:///data/oraculo.sqlite", "SERVER_HOST": "0.0.0.0",
		"SERVER_PORT": "8000", "SERVER_MAX_CONNECTIONS": "256",
	}
	seen := map[string]string{}
	secretRefs := map[string]string{}
	for _, raw := range dig(c, "env").([]any) {
		name, _ := dig(raw, "name").(string)
		if value, ok := dig(raw, "value").(string); ok {
			seen[name] = value
		}
		if key, ok := dig(raw, "valueFrom", "secretKeyRef", "key").(string); ok {
			secretRefs[name] = key
		}
	}
	for name, value := range wantEnv {
		if seen[name] != value {
			t.Errorf("env %s = %q, want %q", name, seen[name], value)
		}
	}
	for name, key := range map[string]string{"APP_KEY": "APP_KEY", "ADMIN_PASSWORD": "ADMIN_PASSWORD", "API_TOKEN": "API_TOKEN"} {
		if secretRefs[name] != key {
			t.Errorf("secret env %s key = %q, want %q", name, secretRefs[name], key)
		}
	}
	if dig(pod, "imagePullSecrets", 0, "name") != "ghcr-oraculo" {
		t.Error("private GHCR image must use ghcr-oraculo imagePullSecret")
	}
}

func TestOraculoHasExactlyOneGiPersistentVolumeAndNoRemoteBackup(t *testing.T) {
	t.Parallel()
	docs := oraculoResources(t)
	pvcCount := 0
	for _, doc := range docs {
		switch doc["kind"] {
		case "PersistentVolumeClaim":
			pvcCount++
			if dig(doc, "metadata", "name") != "oraculo-data" || dig(doc, "spec", "storageClassName") != "longhorn" || dig(doc, "spec", "resources", "requests", "storage") != "1Gi" {
				t.Errorf("Oraculo PVC must be oraculo-data, longhorn, exactly 1Gi: %v", doc)
			}
			if dig(doc, "spec", "accessModes", 0) != "ReadWriteOnce" {
				t.Errorf("Oraculo PVC access mode = %v, want ReadWriteOnce", dig(doc, "spec", "accessModes"))
			}
			if labels, _ := dig(doc, "metadata", "labels").(map[string]any); labels != nil {
				for key := range labels {
					if strings.HasPrefix(key, "recurring-job") {
						t.Errorf("Oraculo PVC must not opt into Longhorn recurring backup: %s", key)
					}
				}
			}
		case "RecurringJob":
			t.Error("Oraculo must not add a Longhorn RecurringJob: conservative projection exceeds 57k requests/month")
		}
	}
	if pvcCount != 1 {
		t.Errorf("expected exactly one PVC, got %d", pvcCount)
	}
	deploy := findResource(t, docs, "Deployment", "oraculo")
	pod := dig(deploy, "spec", "template", "spec")
	if dig(pod, "volumes", 0, "name") != "data" || dig(pod, "volumes", 0, "persistentVolumeClaim", "claimName") != "oraculo-data" {
		t.Error("Deployment data volume must reference PVC oraculo-data")
	}
	mounts := dig(pod, "containers", 0, "volumeMounts").([]any)
	foundData := false
	for _, mount := range mounts {
		if dig(mount, "name") == "data" && dig(mount, "mountPath") == "/data" {
			foundData = true
		}
	}
	if !foundData {
		t.Error("oraculo-data must be mounted at /data")
	}
}

func TestOraculoExternalSecretsUseOnlyApprovedItems(t *testing.T) {
	t.Parallel()
	docs := oraculoResources(t)
	app := findResource(t, docs, "ExternalSecret", "oraculo")
	if dig(app, "spec", "secretStoreRef", "name") != "onepassword" || dig(app, "spec", "secretStoreRef", "kind") != "ClusterSecretStore" || dig(app, "spec", "target", "name") != "oraculo" {
		t.Error("Oraculo app ExternalSecret must use ClusterSecretStore onepassword and target Secret oraculo")
	}
	want := map[string]string{"APP_KEY": "Oraculo App/app-key", "ADMIN_PASSWORD": "Oraculo App/admin-password", "API_TOKEN": "Oraculo App/api-token"}
	for _, raw := range dig(app, "spec", "data").([]any) {
		key, _ := dig(raw, "secretKey").(string)
		if want[key] != dig(raw, "remoteRef", "key") {
			t.Errorf("ExternalSecret mapping %s = %v, want %s", key, dig(raw, "remoteRef", "key"), want[key])
		}
		delete(want, key)
	}
	if len(want) != 0 {
		t.Errorf("missing app secret mappings: %v", want)
	}
	pull := findResource(t, docs, "ExternalSecret", "ghcr-oraculo")
	if dig(pull, "spec", "secretStoreRef", "name") != "onepassword" || dig(pull, "spec", "secretStoreRef", "kind") != "ClusterSecretStore" {
		t.Error("ghcr-oraculo must use ClusterSecretStore onepassword")
	}
	if dig(pull, "spec", "target", "template", "type") != "kubernetes.io/dockerconfigjson" {
		t.Error("ghcr-oraculo must template a kubernetes.io/dockerconfigjson Secret")
	}
	for _, raw := range dig(pull, "spec", "data").([]any) {
		ref, _ := dig(raw, "remoteRef", "key").(string)
		if ref != "Github/username" && ref != "Github/credential" {
			t.Errorf("GHCR pull secret references unapproved item field %q", ref)
		}
	}
	store := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "external-secrets", "cluster-secret-store.yaml")), "ClusterSecretStore", "onepassword")
	allowed := dig(store, "spec", "conditions", 0, "namespaces").([]any)
	if !containsAny(allowed, "oraculo") {
		t.Errorf("ClusterSecretStore onepassword must explicitly allow oraculo, got %v", allowed)
	}
}

func TestOraculoIngressHasTLSRedirectAndStrictCloudflareOrigin(t *testing.T) {
	t.Parallel()
	docs := oraculoResources(t)
	cert := findResource(t, docs, "Certificate", "oraculo-vinny-dev-br")
	if dig(cert, "spec", "issuerRef", "name") != "letsencrypt-prod" || dig(cert, "spec", "dnsNames", 0) != oraculoHost {
		t.Errorf("Certificate must use letsencrypt-prod for %s", oraculoHost)
	}
	ing := findResource(t, docs, "Ingress", "oraculo")
	if dig(ing, "spec", "ingressClassName") != "traefik" || dig(ing, "spec", "rules", 0, "host") != oraculoHost || dig(ing, "spec", "tls", 0, "secretName") != "oraculo-tls" {
		t.Errorf("Ingress must publish %s through Traefik with oraculo-tls", oraculoHost)
	}
	if dig(ing, "metadata", "annotations", "traefik.ingress.kubernetes.io/router.middlewares") != "oraculo-redirect-https@kubernetescrd" {
		t.Error("Ingress must redirect HTTP through oraculo-redirect-https")
	}
	if dig(ing, "metadata", "annotations", "external-dns.alpha.kubernetes.io/hostname") != oraculoHost {
		t.Errorf("Ingress external-dns hostname must be %s", oraculoHost)
	}
	mw := findResource(t, docs, "Middleware", "redirect-https")
	if dig(mw, "spec", "redirectScheme", "scheme") != "https" || dig(mw, "spec", "redirectScheme", "permanent") != true {
		t.Error("redirect-https middleware must permanently redirect to HTTPS")
	}

	_, filename, _, _ := runtimeCallerForOraculo()
	repoRoot := filepath.Dir(filepath.Dir(filepath.Dir(filename)))
	raw, err := os.ReadFile(filepath.Join(repoRoot, "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "dns", "terragrunt.hcl"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `\"`+oraculoHost+`\"`) {
		t.Errorf("k3s-origin-full-strict must include %s", oraculoHost)
	}
}

func runtimeCallerForOraculo() (uintptr, string, int, bool) {
	return runtime.Caller(0)
}
