//go:build unit

package unit

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// bifrost (repo Vinny1892/bifrost, ex-hermes-share) em bifrost.vinny.dev.br
// desde t_df68fca2 (ordem do Vinicius, 30/12). O dominio antigo
// airdrop.vinny.dev.br so devolve 301 para o novo ate o Vinicius mandar tirar
// (historico: hermes/leo:decisions/hermes-share-dominio-airdrop.md).
// Aprovacao do PVC 4Gi sem backup: t_29cff611. Rename total para bifrost em
// t_39fdbea1, sem fallback HERMES_*. hermes.vinny.dev.br e reservado para outro
// uso e nao pode aparecer aqui.
const bifrostHost = "bifrost.vinny.dev.br"

const bifrostLegacyHost = "airdrop.vinny.dev.br"

// PV Longhorn que guarda o hermes.db de producao desde t_4d7547d9. O PVC novo
// so pode se ligar a ele: sem volumeName o Argo criaria um volume vazio e o app
// subiria com um banco novo.
const bifrostDataPV = "pvc-e4901394-ab3b-4cd0-b7e0-01e27781b96c"

func bifrostResources(t *testing.T) []map[string]any {
	t.Helper()
	return loadYAMLDocs(t, bifrostResourceFiles(t)...)
}

// Arquivos de recurso do app (tudo menos o kustomization.yaml).
func bifrostResourceFiles(t *testing.T) []string {
	t.Helper()
	dir := filepath.Join(fortunaArgoDir(t), "manifests", "bifrost")
	paths, err := filepath.Glob(filepath.Join(dir, "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, p := range paths {
		if filepath.Base(p) != "kustomization.yaml" {
			out = append(out, p)
		}
	}
	if len(out) == 0 {
		t.Fatal("manifests/bifrost has no manifests")
	}
	return out
}

func bifrostKustomization(t *testing.T) map[string]any {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "bifrost", "kustomization.yaml"))
	if len(docs) != 1 || docs[0]["kind"] != "Kustomization" {
		t.Fatalf("manifests/bifrost/kustomization.yaml must hold exactly one Kustomization")
	}
	return docs[0]
}

// Imagem efetiva do container bifrost depois do Kustomize: o deployment.yaml
// traz so ghcr.io/vinny1892/bifrost:edge e o digest vem de images[] do
// kustomization.yaml, unico campo que o Argo CD Image Updater reescreve
// (t_2e5798aa). Mesma semantica do kustomize v5 (name:newTag@digest).
func bifrostEffectiveImage(t *testing.T, base string) string {
	t.Helper()
	images, _ := dig(bifrostKustomization(t), "images").([]any)
	if len(images) != 1 {
		t.Fatalf("kustomization images must have exactly one entry (the bifrost app), got %d", len(images))
	}
	img := images[0]
	name, _ := dig(img, "name").(string)
	if name != "ghcr.io/vinny1892/bifrost" || dig(img, "newName") != nil {
		t.Fatalf("kustomization image must be ghcr.io/vinny1892/bifrost without newName, got %v", img)
	}
	if !strings.HasPrefix(base, name+":") && base != name {
		t.Fatalf("deployment image %q does not match the kustomization image name %s", base, name)
	}
	tag, _ := dig(img, "newTag").(string)
	digest, _ := dig(img, "digest").(string)
	return name + ":" + tag + "@" + digest
}

func TestBifrostApplicationIsRestricted(t *testing.T) {
	t.Parallel()
	app := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "bifrost.yaml")), "Application", "bifrost")
	checks := map[string][2]any{
		"project":     {dig(app, "spec", "project"), "oci-workloads"},
		"revision":    {dig(app, "spec", "source", "targetRevision"), "master"},
		"path":        {dig(app, "spec", "source", "path"), "oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/bifrost"},
		"namespace":   {dig(app, "spec", "destination", "namespace"), "bifrost"},
		"prune":       {dig(app, "spec", "syncPolicy", "automated", "prune"), true},
		"selfHeal":    {dig(app, "spec", "syncPolicy", "automated", "selfHeal"), true},
		"psa-enforce": {dig(app, "spec", "syncPolicy", "managedNamespaceMetadata", "labels", "pod-security.kubernetes.io/enforce"), "restricted"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("Application bifrost %s = %v, want %v", name, check[0], check[1])
		}
	}
	opts, _ := dig(app, "spec", "syncPolicy", "syncOptions").([]any)
	if !containsAny(opts, "CreateNamespace=true") {
		t.Errorf("Application bifrost must create its namespace, syncOptions = %v", opts)
	}
	// Rename total: nenhuma segunda Application/diretorio com o nome antigo.
	for _, old := range []string{filepath.Join("apps", "hermes-share.yaml"), filepath.Join("manifests", "hermes-share")} {
		if _, err := os.Stat(filepath.Join(fortunaArgoDir(t), old)); err == nil {
			t.Errorf("%s must be gone: the rename to bifrost is total", old)
		}
	}
}

func TestBifrostResourcesLiveInBifrostNamespace(t *testing.T) {
	t.Parallel()
	for _, doc := range bifrostResources(t) {
		if ns := dig(doc, "metadata", "namespace"); ns != "bifrost" {
			t.Errorf("%v %v namespace = %v, want bifrost", doc["kind"], dig(doc, "metadata", "name"), ns)
		}
		if name, _ := dig(doc, "metadata", "name").(string); strings.Contains(name, "hermes") {
			t.Errorf("%v %s still carries the old name", doc["kind"], name)
		}
	}
}

func TestBifrostDeploymentHonorsRuntimeContract(t *testing.T) {
	t.Parallel()
	docs := bifrostResources(t)
	deploy := findResource(t, docs, "Deployment", "bifrost")
	pod := dig(deploy, "spec", "template", "spec")
	containers, _ := dig(pod, "containers").([]any)
	if len(containers) != 1 {
		t.Fatalf("expected exactly one container, got %d", len(containers))
	}
	c := containers[0]
	base, _ := dig(c, "image").(string)
	if base != "ghcr.io/vinny1892/bifrost:edge" {
		t.Errorf("deployment image = %q, want ghcr.io/vinny1892/bifrost:edge (digest lives only in kustomization.yaml)", base)
	}
	image := bifrostEffectiveImage(t, base)
	if !regexp.MustCompile(`^ghcr\.io/vinny1892/bifrost:(v0\.[0-9]+\.[0-9]+|edge)@sha256:[0-9a-f]{64}$`).MatchString(image) {
		t.Errorf("image %q must be a ghcr.io/vinny1892/bifrost v0.x release or edge, pinned by digest", image)
	}
	// Gate fail-closed: o PR nasce com digest zerado e so fica verde quando o
	// digest real do index multi-arch for pinado (fase 2 do t_39fdbea1).
	if strings.HasSuffix(image, "@sha256:"+strings.Repeat("0", 64)) {
		t.Error("placeholder digest: pin the real multi-arch index digest of the release")
	}
	checks := map[string][2]any{
		"replicas":                 {dig(deploy, "spec", "replicas"), 1},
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
			t.Errorf("Deployment bifrost %s = %v, want %v", name, check[0], check[1])
		}
	}

	wantSecrets := map[string]bool{"BIFROST_DB_KEY": true, "ADMIN_EMAIL": true, "ADMIN_PASSWORD": true}
	// O binario le BIFROST_CONFIG (caminho mantido, decisao Leo 30/12) e env
	// ganha do toml. A imagem traz DATABASE_URL=.../bifrost.db por ENV: sem o
	// override explicito o app abriria um banco vazio em vez do hermes.db.
	wantValues := map[string]string{
		"BIFROST_CONFIG": "/etc/hermes/hermes.toml",
		"DATABASE_URL":   "sqlite:/var/lib/bifrost/hermes.db",
		"STORAGE_DIR":    "/var/lib/bifrost/uploads",
	}
	for _, raw := range dig(c, "env").([]any) {
		name, _ := dig(raw, "name").(string)
		if strings.HasPrefix(name, "HERMES_") {
			t.Errorf("env %s: the bifrost binary does not read HERMES_* (no fallback)", name)
		}
		if want, ok := wantValues[name]; ok {
			if got, _ := dig(raw, "value").(string); got != want {
				t.Errorf("env %s = %q, want %q", name, got, want)
			}
			delete(wantValues, name)
		}
		if wantSecrets[name] {
			if dig(raw, "value") != nil || dig(raw, "valueFrom", "secretKeyRef", "name") != "bifrost" || dig(raw, "valueFrom", "secretKeyRef", "key") != name {
				t.Errorf("secret env %s must come from Secret bifrost key %s", name, name)
			}
			delete(wantSecrets, name)
		}
	}
	if len(wantSecrets) != 0 {
		t.Errorf("missing secret envs: %v", wantSecrets)
	}
	if len(wantValues) != 0 {
		t.Errorf("missing envs: %v", wantValues)
	}

	configMounted := false
	for _, m := range dig(c, "volumeMounts").([]any) {
		if dig(m, "name") == "config" && dig(m, "mountPath") == "/etc/hermes" && dig(m, "readOnly") == true {
			configMounted = true
		}
	}
	if !configMounted {
		t.Error("ConfigMap must stay mounted read-only at /etc/hermes (BIFROST_CONFIG points there)")
	}
	configVolume := false
	for _, v := range dig(pod, "volumes").([]any) {
		if dig(v, "name") == "config" && dig(v, "configMap", "name") == "bifrost-config" {
			configVolume = true
		}
	}
	if !configVolume {
		t.Error("config volume must use ConfigMap bifrost-config")
	}
}

// 4Gi aprovado, sem backup remoto por decisao (cache TTL 7d).
func TestBifrostHasOneApprovedVolumeAndNoRemoteBackup(t *testing.T) {
	t.Parallel()
	docs := bifrostResources(t)
	pvcs := 0
	for _, doc := range docs {
		switch doc["kind"] {
		case "PersistentVolumeClaim":
			pvcs++
			if dig(doc, "metadata", "name") != "bifrost-data" || dig(doc, "spec", "storageClassName") != "longhorn" || dig(doc, "spec", "resources", "requests", "storage") != "4Gi" || dig(doc, "spec", "accessModes", 0) != "ReadWriteOnce" {
				t.Errorf("PVC must be bifrost-data, longhorn, RWO, exactly 4Gi: %v", doc)
			}
			if dig(doc, "spec", "volumeName") != bifrostDataPV {
				t.Errorf("PVC bifrost-data must bind only to the existing PV %s (keeps hermes.db), got %v", bifrostDataPV, dig(doc, "spec", "volumeName"))
			}
			if labels, _ := dig(doc, "metadata", "labels").(map[string]any); labels != nil {
				for key := range labels {
					if strings.HasPrefix(key, "recurring-job") {
						t.Errorf("bifrost-data must not opt into Longhorn recurring jobs (backup=none): %s", key)
					}
				}
			}
		case "RecurringJob":
			t.Error("bifrost must not add a Longhorn RecurringJob (backup=none approved)")
		case "Service":
			if dig(doc, "spec", "type") != "ClusterIP" {
				t.Errorf("Service %v must be ClusterIP", dig(doc, "metadata", "name"))
			}
		}
	}
	if pvcs != 1 {
		t.Errorf("expected exactly one PVC, got %d", pvcs)
	}
	pod := dig(findResource(t, docs, "Deployment", "bifrost"), "spec", "template", "spec")
	mounted := false
	for _, m := range dig(pod, "containers", 0, "volumeMounts").([]any) {
		if dig(m, "name") == "data" && dig(m, "mountPath") == "/var/lib/bifrost" {
			mounted = true
		}
	}
	if !mounted || dig(pod, "volumes", 0, "persistentVolumeClaim", "claimName") != "bifrost-data" {
		t.Error("PVC bifrost-data must be mounted at /var/lib/bifrost")
	}
}

func TestBifrostConfigHasNoS3AndApprovedLimits(t *testing.T) {
	t.Parallel()
	cm := findResource(t, bifrostResources(t), "ConfigMap", "bifrost-config")
	toml, _ := dig(cm, "data", "hermes.toml").(string)
	for _, want := range []string{
		`base_url        = "https://` + bifrostHost + `"`,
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

func TestBifrostExternalSecretUsesOnlyItsItem(t *testing.T) {
	t.Parallel()
	es := findResource(t, bifrostResources(t), "ExternalSecret", "bifrost")
	if dig(es, "spec", "secretStoreRef", "name") != "onepassword" || dig(es, "spec", "secretStoreRef", "kind") != "ClusterSecretStore" || dig(es, "spec", "target", "name") != "bifrost" {
		t.Error("ExternalSecret must use ClusterSecretStore onepassword and target Secret bifrost")
	}
	// A chave do SQLCipher nunca pode sumir junto com um prune.
	if dig(es, "spec", "target", "deletionPolicy") != "Retain" {
		t.Error("ExternalSecret bifrost must keep deletionPolicy Retain (BIFROST_DB_KEY)")
	}
	want := map[string]string{
		"BIFROST_DB_KEY": "Bifrost Share/db-key",
		"ADMIN_EMAIL":    "Bifrost Share/admin-email",
		"ADMIN_PASSWORD": "Bifrost Share/admin-password",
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

func TestBifrostIngressTLSRateLimitAndStreaming(t *testing.T) {
	t.Parallel()
	docs := bifrostResources(t)
	cert := findResource(t, docs, "Certificate", "bifrost-vinny-dev-br")
	if dig(cert, "spec", "issuerRef", "name") != "letsencrypt-prod" || dig(cert, "spec", "dnsNames", 0) != bifrostHost || dig(cert, "spec", "secretName") != "bifrost-vinny-dev-br-tls" {
		t.Errorf("Certificate must use letsencrypt-prod for %s into bifrost-vinny-dev-br-tls", bifrostHost)
	}
	ing := findResource(t, docs, "Ingress", "bifrost")
	if dig(ing, "spec", "ingressClassName") != "traefik" || dig(ing, "spec", "rules", 0, "host") != bifrostHost || dig(ing, "spec", "tls", 0, "hosts", 0) != bifrostHost || dig(ing, "spec", "tls", 0, "secretName") != "bifrost-vinny-dev-br-tls" {
		t.Errorf("Ingress must publish %s through Traefik with bifrost-vinny-dev-br-tls", bifrostHost)
	}
	if dig(ing, "spec", "rules", 0, "http", "paths", 0, "backend", "service", "name") != "bifrost" {
		t.Error("Ingress must route to Service bifrost")
	}
	if dig(ing, "metadata", "annotations", "external-dns.alpha.kubernetes.io/hostname") != bifrostHost {
		t.Errorf("Ingress external-dns hostname must be %s", bifrostHost)
	}
	mws, _ := dig(ing, "metadata", "annotations", "traefik.ingress.kubernetes.io/router.middlewares").(string)
	if mws != "bifrost-redirect-https@kubernetescrd,bifrost-rate-limit@kubernetescrd" {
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
	np := findResource(t, docs, "NetworkPolicy", "bifrost")
	if dig(np, "spec", "ingress", 0, "ports", 0, "port") != 8080 || dig(np, "spec", "podSelector", "matchLabels", "app") != "bifrost" {
		t.Error("NetworkPolicy bifrost must admit Traefik on 8080 for app=bifrost")
	}

	raw, err := os.ReadFile(filepath.Join(fortunaArgoDir(t), "..", "dns", "terragrunt.hcl"))
	if err != nil {
		t.Fatal(err)
	}
	dns := string(raw)
	strict := regexp.MustCompile(`expression  = "\(http\.host in \{([^}]*)\}\)"\s+ref         = "k3s-origin-full-strict"`).FindStringSubmatch(dns)
	rocket := regexp.MustCompile(`expression  = "\(http\.host in \{([^}]*)\}\)"\s+ref         = "airdrop-no-rocket-loader"`).FindStringSubmatch(dns)
	if strict == nil || rocket == nil {
		t.Fatal("dns must keep the k3s-origin-full-strict and airdrop-no-rocket-loader rules as http.host in {...}")
	}
	for _, host := range []string{bifrostHost, bifrostLegacyHost} {
		if !strings.Contains(strict[1], `\"`+host+`\"`) {
			t.Errorf("dns must put %s in k3s-origin-full-strict (valid cert on the origin)", host)
		}
		if !strings.Contains(rocket[1], `\"`+host+`\"`) {
			t.Errorf("dns must disable Rocket Loader for %s (WASM bootstrap)", host)
		}
	}
	for _, doc := range docs {
		if strings.Contains(strings.ToLower(strings.Join(flatten(doc), " ")), "hermes.vinny.dev.br") {
			t.Error("hermes.vinny.dev.br is reserved for another use and must not be created")
		}
	}
}

// airdrop.vinny.dev.br vira 301 para bifrost.vinny.dev.br (path e query
// preservados) ate o Vinicius mandar tirar (t_df68fca2). O host antigo segue
// com registro DNS e TLS valido no origin, mas nunca chega ao app.
func TestBifrostLegacyAirdropHostRedirects(t *testing.T) {
	t.Parallel()
	docs := bifrostResources(t)
	cert := findResource(t, docs, "Certificate", "airdrop-vinny-dev-br")
	if dig(cert, "spec", "issuerRef", "name") != "letsencrypt-prod" || dig(cert, "spec", "dnsNames", 0) != bifrostLegacyHost || dig(cert, "spec", "secretName") != "bifrost-tls" {
		t.Errorf("legacy Certificate must keep %s in bifrost-tls (no reissue on the switch)", bifrostLegacyHost)
	}
	ing := findResource(t, docs, "Ingress", "bifrost-airdrop-redirect")
	if dig(ing, "spec", "rules", 0, "host") != bifrostLegacyHost || dig(ing, "spec", "tls", 0, "hosts", 0) != bifrostLegacyHost || dig(ing, "spec", "tls", 0, "secretName") != "bifrost-tls" {
		t.Errorf("redirect Ingress must serve %s with bifrost-tls", bifrostLegacyHost)
	}
	if dig(ing, "metadata", "annotations", "external-dns.alpha.kubernetes.io/hostname") != bifrostLegacyHost {
		t.Errorf("redirect Ingress must keep the %s DNS record via external-dns", bifrostLegacyHost)
	}
	mws, _ := dig(ing, "metadata", "annotations", "traefik.ingress.kubernetes.io/router.middlewares").(string)
	if !strings.Contains(mws, "bifrost-redirect-to-bifrost@kubernetescrd") {
		t.Errorf("redirect Ingress middlewares = %q, must include bifrost-redirect-to-bifrost", mws)
	}
	mw := findResource(t, docs, "Middleware", "redirect-to-bifrost")
	regex, _ := dig(mw, "spec", "redirectRegex", "regex").(string)
	replacement, _ := dig(mw, "spec", "redirectRegex", "replacement").(string)
	if dig(mw, "spec", "redirectRegex", "permanent") != true || replacement != "https://"+bifrostHost+"/${1}" {
		t.Errorf("redirect-to-bifrost must be permanent to https://%s/${1}", bifrostHost)
	}
	re, err := regexp.Compile(regex)
	if err != nil {
		t.Fatalf("redirect-to-bifrost regex: %v", err)
	}
	cases := map[string]string{
		"https://airdrop.vinny.dev.br/f/abc?x=1": "https://bifrost.vinny.dev.br/f/abc?x=1",
		"http://airdrop.vinny.dev.br/":           "https://bifrost.vinny.dev.br/",
	}
	goReplacement := strings.ReplaceAll(replacement, "${1}", "$1")
	for in, want := range cases {
		if got := re.ReplaceAllString(in, goReplacement); got != want {
			t.Errorf("redirect %s -> %s, want %s", in, got, want)
		}
	}
	if re.MatchString("https://bifrost.vinny.dev.br/f/abc") {
		t.Error("redirect-to-bifrost must not match the new host (loop)")
	}
}

// O app le o ConfigMap so no boot; a annotation de revisao faz o Argo
// reiniciar o pod quando base_url muda.
func TestBifrostConfigChangeRollsThePod(t *testing.T) {
	t.Parallel()
	deploy := findResource(t, bifrostResources(t), "Deployment", "bifrost")
	if rev, _ := dig(deploy, "spec", "template", "metadata", "annotations", "bifrost.vinny.dev.br/config-rev").(string); rev == "" {
		t.Error("Deployment bifrost needs the bifrost.vinny.dev.br/config-rev pod annotation")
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
