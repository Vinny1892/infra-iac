//go:build unit

package unit

import (
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"
)

const renderHost = "render.vinny.dev.br"

func renderResources(t *testing.T) []map[string]any {
	t.Helper()
	dir := filepath.Join(fortunaArgoDir(t), "manifests", "render")
	paths, err := filepath.Glob(filepath.Join(dir, "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var files []string
	for _, p := range paths {
		if filepath.Base(p) != "kustomization.yaml" {
			files = append(files, p)
		}
	}
	if len(files) == 0 {
		t.Fatal("manifests/render has no manifests")
	}
	return loadYAMLDocs(t, files...)
}

// Minor vivo do render-server (t_741646b3). O Image Updater so sobe patch
// deste minor (`~0.3`); minor novo e PR de trilha rapida que muda esta
// constante, o tag do deployment.yaml, o newTag do kustomization.yaml e a
// restricao do CR juntos, com snapshot Longhorn antes (migracao de SQLite).
const renderLiveMinor = "0.3"

func renderKustomization(t *testing.T) map[string]any {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "render", "kustomization.yaml"))
	if len(docs) != 1 || docs[0]["kind"] != "Kustomization" {
		t.Fatalf("manifests/render/kustomization.yaml must hold exactly one Kustomization")
	}
	return docs[0]
}

// Imagem efetiva do render-server depois do Kustomize: o deployment.yaml traz
// so o minor vivo (`:0.3`) e a versao vem de images[] do kustomization.yaml,
// unico campo que o Image Updater reescreve. Semantica do kustomize v5: newTag
// e digest substituem tag e digest originais; na estrategia semver o Updater
// grava so newTag, entao o digest e opcional.
func renderEffectiveImage(t *testing.T, base string) string {
	t.Helper()
	const name = "ghcr.io/vinny1892/render-server"
	images, _ := dig(renderKustomization(t), "images").([]any)
	if len(images) != 1 {
		t.Fatalf("kustomization images must have exactly one entry (render-server), got %d", len(images))
	}
	img := images[0]
	if dig(img, "name") != name || dig(img, "newName") != nil {
		t.Fatalf("kustomization image must be %s without newName, got %v", name, img)
	}
	if base != name+":"+renderLiveMinor {
		t.Fatalf("deployment image = %q, want %s:%s (versao viva so no kustomization.yaml)", base, name, renderLiveMinor)
	}
	tag, _ := dig(img, "newTag").(string)
	if tag == "" {
		t.Fatal("kustomization image must set newTag (X.Y.Z do minor vivo)")
	}
	out := name + ":" + tag
	if digest, _ := dig(img, "digest").(string); digest != "" {
		out += "@" + digest
	}
	return out
}

// Com a Application em modo Kustomize, arquivo nao listado some do sync.
func TestRenderKustomizationListsEveryResourceFile(t *testing.T) {
	t.Parallel()
	k := renderKustomization(t)
	var listed []string
	for _, r := range dig(k, "resources").([]any) {
		listed = append(listed, r.(string))
	}
	paths, err := filepath.Glob(filepath.Join(fortunaArgoDir(t), "manifests", "render", "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var files []string
	for _, p := range paths {
		if b := filepath.Base(p); b != "kustomization.yaml" {
			files = append(files, b)
		}
	}
	sort.Strings(listed)
	sort.Strings(files)
	if strings.Join(listed, ",") != strings.Join(files, ",") {
		t.Errorf("kustomization resources = %v, files in manifests/render = %v", listed, files)
	}
	// So fixa a imagem: nada que reescreva objetos (diff de objetos zero).
	for _, forbidden := range []string{"namespace", "namePrefix", "nameSuffix", "patches", "replicas", "labels", "commonLabels", "commonAnnotations", "configMapGenerator", "secretGenerator", "components"} {
		if dig(k, forbidden) != nil {
			t.Errorf("kustomization must not set %s", forbidden)
		}
	}
}

// O CR do render (t_741646b3, desenho decisao 7): semver travado no minor
// vivo, allowTags so X.Y.Z (fora `0.3` e `sha-*`), linux/arm64, write-back git
// so no kustomization do render. As regras gerais (escopo, plataforma) ficam
// em TestImageUpdaterCRsFollowDesignRules.
func TestRenderImageUpdaterPinsLiveMinor(t *testing.T) {
	t.Parallel()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "image-updater-config", "render.yaml"))
	if len(docs) != 1 || docs[0]["kind"] != "ImageUpdater" || dig(docs[0], "metadata", "name") != "render" {
		t.Fatalf("image-updater-config/render.yaml must hold exactly one ImageUpdater render")
	}
	cr := docs[0]
	refs, _ := dig(cr, "spec", "applicationRefs").([]any)
	if len(refs) != 1 || dig(refs[0], "namePattern") != "render" {
		t.Fatalf("ImageUpdater render must target only Application render, got %v", refs)
	}
	imgs, _ := dig(refs[0], "images").([]any)
	if len(imgs) != 1 {
		t.Fatalf("ImageUpdater render must track exactly one image, got %d", len(imgs))
	}
	img := imgs[0]
	checks := map[string][2]any{
		"imageName":       {dig(img, "imageName"), "ghcr.io/vinny1892/render-server:~" + renderLiveMinor},
		"updateStrategy":  {dig(img, "commonUpdateSettings", "updateStrategy"), "semver"},
		"platform":        {dig(img, "commonUpdateSettings", "platforms", 0), "linux/arm64"},
		"writeBackMethod": {dig(cr, "spec", "writeBackConfig", "method"), "git:secret:argocd/" + imageUpdaterGitSecret},
		"writeBackTarget": {dig(cr, "spec", "writeBackConfig", "gitConfig", "writeBackTarget"), "kustomization"},
		"branch":          {dig(cr, "spec", "writeBackConfig", "gitConfig", "branch"), "master"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("ImageUpdater render %s = %v, want %v", name, check[0], check[1])
		}
	}
	// Overrides que trocariam o alvo ou forcariam update por baixo do teste.
	// (Pausa por `ignoreTags` e pin por allowTags exato continuam livres: sao
	// o caminho de emergencia do runbook e nao podem exigir editar teste.)
	for _, path := range [][]any{
		{"spec", "applicationRefs", 0, "writeBackConfig"},
		{"spec", "applicationRefs", 0, "images", 0, "manifestTargets"},
		{"spec", "applicationRefs", 0, "images", 0, "commonUpdateSettings", "forceUpdate"},
	} {
		if dig(cr, path...) != nil {
			t.Errorf("ImageUpdater render must not set %v", path)
		}
	}
	// allowTags pela semantica, nao pelo literal: aceita a versao base do
	// kustomization e recusa as tags moveis que o repo publica (`0.3`, que o
	// semver leria como 0.3.0, e `sha-*`).
	at, _ := dig(img, "commonUpdateSettings", "allowTags").(string)
	expr, ok := strings.CutPrefix(at, "regexp:")
	if !ok || !strings.HasPrefix(expr, "^") || !strings.HasSuffix(expr, "$") {
		t.Fatalf("allowTags = %q, want regexp:^...$ ancorado", at)
	}
	allow, err := regexp.Compile(expr)
	if err != nil {
		t.Fatalf("allowTags %q nao compila: %v", at, err)
	}
	base, _ := dig(renderKustomization(t), "images", 0, "newTag").(string)
	if !allow.MatchString(base) {
		t.Errorf("allowTags %q recusa a versao base %q do kustomization", at, base)
	}
	for _, tag := range []string{renderLiveMinor, "sha-5aa4427", "latest", base + "-rc1"} {
		if allow.MatchString(tag) {
			t.Errorf("allowTags %q aceita a tag movel/invalida %q", at, tag)
		}
	}
}

func renderApplication(t *testing.T) map[string]any {
	t.Helper()
	return findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "render.yaml")), "Application", "render")
}

func TestRenderApplicationIsRestricted(t *testing.T) {
	t.Parallel()
	app := renderApplication(t)
	checks := map[string][2]any{
		"project":     {dig(app, "spec", "project"), "oci-workloads"},
		"revision":    {dig(app, "spec", "source", "targetRevision"), "master"},
		"path":        {dig(app, "spec", "source", "path"), "oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/render"},
		"namespace":   {dig(app, "spec", "destination", "namespace"), "render"},
		"prune":       {dig(app, "spec", "syncPolicy", "automated", "prune"), true},
		"selfHeal":    {dig(app, "spec", "syncPolicy", "automated", "selfHeal"), true},
		"psa-enforce": {dig(app, "spec", "syncPolicy", "managedNamespaceMetadata", "labels", "pod-security.kubernetes.io/enforce"), "restricted"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("Application render %s = %v, want %v", name, check[0], check[1])
		}
	}
	opts, _ := dig(app, "spec", "syncPolicy", "syncOptions").([]any)
	if !containsAny(opts, "CreateNamespace=true") {
		t.Errorf("Application render must create its namespace, syncOptions = %v", opts)
	}
}

func TestRenderDeploymentHonorsRuntimeContract(t *testing.T) {
	t.Parallel()
	docs := renderResources(t)
	deploy := findResource(t, docs, "Deployment", "render-server")
	pod := dig(deploy, "spec", "template", "spec")
	containers, _ := dig(pod, "containers").([]any)
	if len(containers) != 1 {
		t.Fatalf("expected exactly one container, got %d", len(containers))
	}
	c := containers[0]
	base, _ := dig(c, "image").(string)
	image := renderEffectiveImage(t, base)
	// 0.3.x: /api/v1/backup/status (t_87b9f265); o worker v0.3.4+ exige servidor 0.2.0+ (t_4793a238).
	// A base do Git pode vir com digest (pin manual); o Image Updater, na
	// estrategia semver, grava so o tag X.Y.Z do minor vivo (t_741646b3).
	minor := regexp.QuoteMeta(renderLiveMinor)
	if !regexp.MustCompile(`^ghcr\.io/vinny1892/render-server:` + minor + `\.[0-9]+(@sha256:[0-9a-f]{64})?$`).MatchString(image) {
		t.Errorf("image %q must be a %s.x release (X.Y.Z, optionally pinned by digest)", image, renderLiveMinor)
	}
	// O digest zerado so e aceitavel com o sync automatico explicitamente
	// desligado: um merge acidental nao pode tentar subir imagem inexistente.
	if strings.HasSuffix(image, "@sha256:"+strings.Repeat("0", 64)) {
		if dig(renderApplication(t), "spec", "syncPolicy", "automated", "enabled") != false {
			t.Error("placeholder digest is allowed only while automated sync is explicitly disabled")
		}
	}
	checks := map[string][2]any{
		"replicas":                 {dig(deploy, "spec", "replicas"), 1},
		"strategy":                 {dig(deploy, "spec", "strategy", "type"), "Recreate"},
		"automountSAToken":         {dig(pod, "automountServiceAccountToken"), false},
		"runAsNonRoot":             {dig(pod, "securityContext", "runAsNonRoot"), true},
		"runAsUser":                {dig(pod, "securityContext", "runAsUser"), 10001},
		"runAsGroup":               {dig(pod, "securityContext", "runAsGroup"), 10001},
		"fsGroup":                  {dig(pod, "securityContext", "fsGroup"), 10001},
		"seccomp":                  {dig(pod, "securityContext", "seccompProfile", "type"), "RuntimeDefault"},
		"allowPrivilegeEscalation": {dig(c, "securityContext", "allowPrivilegeEscalation"), false},
		"readOnlyRootFilesystem":   {dig(c, "securityContext", "readOnlyRootFilesystem"), true},
		"dropCaps":                 {dig(c, "securityContext", "capabilities", "drop", 0), "ALL"},
		"cpuRequest":               {dig(c, "resources", "requests", "cpu"), "50m"},
		"memRequest":               {dig(c, "resources", "requests", "memory"), "64Mi"},
		"cpuLimit":                 {dig(c, "resources", "limits", "cpu"), "500m"},
		"memLimit":                 {dig(c, "resources", "limits", "memory"), "512Mi"},
		"port":                     {dig(c, "ports", 0, "containerPort"), 8080},
		"readiness":                {dig(c, "readinessProbe", "httpGet", "path"), "/healthz"},
		"readinessPort":            {dig(c, "readinessProbe", "httpGet", "port"), "http"},
		"liveness":                 {dig(c, "livenessProbe", "httpGet", "path"), "/healthz"},
		"livenessPort":             {dig(c, "livenessProbe", "httpGet", "port"), "http"},
		"livenessFailures":         {dig(c, "livenessProbe", "failureThreshold"), 6},
		"startup":                  {dig(c, "startupProbe", "httpGet", "path"), "/healthz"},
		"pullSecret":               {dig(pod, "imagePullSecrets", 0, "name"), "ghcr-render"},
	}
	for name, check := range checks {
		if check[0] != check[1] {
			t.Errorf("Deployment render-server %s = %v, want %v", name, check[0], check[1])
		}
	}

	wantEnv := map[string]string{
		"RENDER_LISTEN":         "0.0.0.0:8080",
		"RENDER_DATA_DIR":       "/data",
		"RENDER_PUBLIC_URL":     "https://" + renderHost,
		"RENDER_RETENTION_DAYS": "3",
	}
	wantSecrets := map[string]string{
		"RENDER_ADMIN_PASSWORD": "RENDER_ADMIN_PASSWORD",
		"RENDER_LEO_TOKEN":      "RENDER_LEO_TOKEN",
		"RENDER_SESSION_SECRET": "RENDER_SESSION_SECRET",
	}
	seen := map[string]string{}
	secretRefs := map[string]string{}
	for _, raw := range dig(c, "env").([]any) {
		name, _ := dig(raw, "name").(string)
		if value, ok := dig(raw, "value").(string); ok {
			seen[name] = value
			if _, isSecret := wantSecrets[name]; isSecret {
				t.Errorf("secret env %s must come from a secretKeyRef, not a literal value", name)
			}
		}
		if dig(raw, "valueFrom", "secretKeyRef", "name") == "render-server" {
			key, _ := dig(raw, "valueFrom", "secretKeyRef", "key").(string)
			secretRefs[name] = key
		}
	}
	for name, value := range wantEnv {
		if seen[name] != value {
			t.Errorf("env %s = %q, want %q", name, seen[name], value)
		}
	}
	for name, key := range wantSecrets {
		if secretRefs[name] != key {
			t.Errorf("secret env %s key = %q, want %q from Secret render-server", name, secretRefs[name], key)
		}
	}
}

// O unico volume e o PVC de 5Gi aprovado. Sem RecurringJob: a projecao de
// requests no bucket lab-longhorn-backup passa do teto de 57k/mes
// (docs/RENDER.md). Mudar isso exige nova decisao, nao so editar o teste.
func TestRenderHasExactlyOneFiveGiVolumeAndNoRemoteBackup(t *testing.T) {
	t.Parallel()
	docs := renderResources(t)
	pvcCount := 0
	for _, doc := range docs {
		switch doc["kind"] {
		case "PersistentVolumeClaim":
			pvcCount++
			if dig(doc, "metadata", "name") != "render-data" || dig(doc, "spec", "storageClassName") != "longhorn" || dig(doc, "spec", "resources", "requests", "storage") != "5Gi" {
				t.Errorf("render PVC must be render-data, longhorn, exactly 5Gi: %v", doc)
			}
			if dig(doc, "spec", "accessModes", 0) != "ReadWriteOnce" {
				t.Errorf("render PVC access mode = %v, want ReadWriteOnce", dig(doc, "spec", "accessModes"))
			}
			if labels, _ := dig(doc, "metadata", "labels").(map[string]any); labels != nil {
				for key := range labels {
					if strings.HasPrefix(key, "recurring-job") {
						t.Errorf("render PVC must not opt into Longhorn recurring jobs: %s", key)
					}
				}
			}
		case "RecurringJob":
			t.Error("render must not add a Longhorn RecurringJob: projection exceeds 57k requests/month")
		case "Service":
			if dig(doc, "spec", "type") != "ClusterIP" {
				t.Errorf("Service %v must be ClusterIP (no new LoadBalancer)", dig(doc, "metadata", "name"))
			}
		}
	}
	if pvcCount != 1 {
		t.Errorf("expected exactly one PVC, got %d", pvcCount)
	}
	deploy := findResource(t, docs, "Deployment", "render-server")
	pod := dig(deploy, "spec", "template", "spec")
	if dig(pod, "volumes", 0, "name") != "data" || dig(pod, "volumes", 0, "persistentVolumeClaim", "claimName") != "render-data" {
		t.Error("Deployment data volume must reference PVC render-data")
	}
	foundData := false
	for _, mount := range dig(pod, "containers", 0, "volumeMounts").([]any) {
		if dig(mount, "name") == "data" && dig(mount, "mountPath") == "/data" {
			foundData = true
		}
	}
	if !foundData {
		t.Error("render-data must be mounted at /data")
	}
}

func TestRenderExternalSecretsUseOnlyApprovedItems(t *testing.T) {
	t.Parallel()
	docs := renderResources(t)
	app := findResource(t, docs, "ExternalSecret", "render-server")
	if dig(app, "spec", "secretStoreRef", "name") != "onepassword" || dig(app, "spec", "secretStoreRef", "kind") != "ClusterSecretStore" || dig(app, "spec", "target", "name") != "render-server" {
		t.Error("render ExternalSecret must use ClusterSecretStore onepassword and target Secret render-server")
	}
	want := map[string]string{
		"RENDER_ADMIN_PASSWORD": "Render Server/admin-password",
		"RENDER_LEO_TOKEN":      "Render Server/leo-token",
		"RENDER_SESSION_SECRET": "Render Server/session-secret",
	}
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
	pull := findResource(t, docs, "ExternalSecret", "ghcr-render")
	if dig(pull, "spec", "secretStoreRef", "name") != "onepassword" || dig(pull, "spec", "target", "template", "type") != "kubernetes.io/dockerconfigjson" {
		t.Error("ghcr-render must template a dockerconfigjson Secret from ClusterSecretStore onepassword")
	}
	for _, raw := range dig(pull, "spec", "data").([]any) {
		ref, _ := dig(raw, "remoteRef", "key").(string)
		if ref != "Github/username" && ref != "Github/credential" {
			t.Errorf("GHCR pull secret references unapproved item field %q", ref)
		}
	}
	// O servidor nunca recebe a chave HMAC dos workers.
	for _, doc := range docs {
		if doc["kind"] != "ExternalSecret" {
			continue
		}
		for _, raw := range dig(doc, "spec", "data").([]any) {
			if ref, _ := dig(raw, "remoteRef", "key").(string); strings.HasPrefix(ref, "Render Worker/") {
				t.Errorf("render-server must not receive worker HMAC material: %s", ref)
			}
		}
	}
	store := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "external-secrets", "cluster-secret-store.yaml")), "ClusterSecretStore", "onepassword")
	if !containsAny(dig(store, "spec", "conditions", 0, "namespaces").([]any), "render") {
		t.Error("ClusterSecretStore onepassword must explicitly allow render")
	}
}

func TestRenderIngressStreamsLargeUploadsOverTLS(t *testing.T) {
	t.Parallel()
	docs := renderResources(t)
	cert := findResource(t, docs, "Certificate", "render-vinny-dev-br")
	if dig(cert, "spec", "issuerRef", "name") != "letsencrypt-prod" || dig(cert, "spec", "dnsNames", 0) != renderHost {
		t.Errorf("Certificate must use letsencrypt-prod for %s", renderHost)
	}
	ing := findResource(t, docs, "Ingress", "render-server")
	if dig(ing, "spec", "ingressClassName") != "traefik" || dig(ing, "spec", "rules", 0, "host") != renderHost || dig(ing, "spec", "tls", 0, "secretName") != "render-tls" {
		t.Errorf("Ingress must publish %s through Traefik with render-tls", renderHost)
	}
	mws, _ := dig(ing, "metadata", "annotations", "traefik.ingress.kubernetes.io/router.middlewares").(string)
	if mws != "render-redirect-https@kubernetescrd" {
		t.Errorf("Ingress middlewares = %q, want only render-redirect-https", mws)
	}
	if dig(ing, "metadata", "annotations", "external-dns.alpha.kubernetes.io/hostname") != renderHost {
		t.Errorf("Ingress external-dns hostname must be %s", renderHost)
	}
	// Uploads de ate 1 GiB: o Traefik so limita corpo com o Middleware
	// buffering (que ainda bufferiza o request inteiro). Proibido aqui.
	for _, doc := range docs {
		if doc["kind"] == "Middleware" && dig(doc, "spec", "buffering") != nil {
			t.Errorf("Middleware %v must not buffer/limit request bodies", dig(doc, "metadata", "name"))
		}
	}
	mw := findResource(t, docs, "Middleware", "redirect-https")
	if dig(mw, "spec", "redirectScheme", "scheme") != "https" || dig(mw, "spec", "redirectScheme", "permanent") != true {
		t.Error("redirect-https middleware must permanently redirect to HTTPS")
	}
	np := findResource(t, docs, "NetworkPolicy", "render-server")
	if dig(np, "spec", "ingress", 0, "ports", 0, "port") != 8080 {
		t.Error("NetworkPolicy must admit Traefik on 8080")
	}
	if egress, _ := dig(np, "spec", "egress").([]any); len(egress) != 0 {
		t.Errorf("render-server needs no egress, got %v", egress)
	}

	raw, err := os.ReadFile(filepath.Join(fortunaArgoDir(t), "..", "dns", "terragrunt.hcl"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `\"`+renderHost+`\"`) {
		t.Errorf("k3s-origin-full-strict must include %s", renderHost)
	}
}
