//go:build unit

package unit

import (
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

// Landing page publica da FORTUNA (fortuna.vinny.dev.br). Site estatico servido
// por nginx sem root a partir de ConfigMaps: sem PVC, sem egress, sem servico
// pago. Estes testes travam os requisitos de seguranca e de custo zero.

const fortunaHost = "fortuna.vinny.dev.br"

func fortunaArgoDir(t *testing.T) string {
	t.Helper()
	_, filename, _, _ := runtime.Caller(0)
	repoRoot := filepath.Dir(filepath.Dir(filepath.Dir(filename)))
	return filepath.Join(repoRoot, "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "argocd")
}

func loadYAMLDocs(t *testing.T, paths ...string) []map[string]any {
	t.Helper()
	var docs []map[string]any
	for _, path := range paths {
		file, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		decoder := yaml.NewDecoder(file)
		for {
			var doc map[string]any
			if err := decoder.Decode(&doc); err == io.EOF {
				break
			} else if err != nil {
				file.Close()
				t.Fatalf("decode %s: %v", path, err)
			}
			if doc != nil {
				docs = append(docs, doc)
			}
		}
		file.Close()
	}
	return docs
}

// dig navega mapas e listas: chaves string para mapas, int para listas.
func dig(v any, path ...any) any {
	for _, p := range path {
		switch key := p.(type) {
		case string:
			m, ok := v.(map[string]any)
			if !ok {
				return nil
			}
			v = m[key]
		case int:
			l, ok := v.([]any)
			if !ok || key >= len(l) {
				return nil
			}
			v = l[key]
		}
	}
	return v
}

func fortunaResources(t *testing.T) []map[string]any {
	t.Helper()
	paths, err := filepath.Glob(filepath.Join(fortunaArgoDir(t), "manifests", "fortuna", "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) == 0 {
		t.Fatal("manifests/fortuna has no manifests")
	}
	return loadYAMLDocs(t, paths...)
}

func findResource(t *testing.T, docs []map[string]any, kind, name string) map[string]any {
	t.Helper()
	for _, doc := range docs {
		if doc["kind"] == kind && dig(doc, "metadata", "name") == name {
			return doc
		}
	}
	t.Fatalf("missing %s/%s", kind, name)
	return nil
}

func TestFortunaApplicationIsDedicatedAndAutomated(t *testing.T) {
	t.Parallel()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "fortuna.yaml"))
	app := findResource(t, docs, "Application", "fortuna")

	checks := map[string][2]any{
		"project":     {dig(app, "spec", "project"), "oci-workloads"},
		"repo":        {dig(app, "spec", "source", "repoURL"), "https://github.com/Vinny1892/infra-iac.git"},
		"revision":    {dig(app, "spec", "source", "targetRevision"), "master"},
		"path":        {dig(app, "spec", "source", "path"), "oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/fortuna"},
		"namespace":   {dig(app, "spec", "destination", "namespace"), "fortuna"},
		"prune":       {dig(app, "spec", "syncPolicy", "automated", "prune"), true},
		"selfHeal":    {dig(app, "spec", "syncPolicy", "automated", "selfHeal"), true},
		"psa-enforce": {dig(app, "spec", "syncPolicy", "managedNamespaceMetadata", "labels", "pod-security.kubernetes.io/enforce"), "restricted"},
	}
	for name, c := range checks {
		if c[0] != c[1] {
			t.Errorf("Application fortuna %s = %v, want %v", name, c[0], c[1])
		}
	}
	opts, _ := dig(app, "spec", "syncPolicy", "syncOptions").([]any)
	if !containsAny(opts, "CreateNamespace=true") {
		t.Errorf("Application fortuna must create its namespace, syncOptions = %v", opts)
	}
}

func TestFortunaDeploymentIsPinnedUnprivilegedAndSmall(t *testing.T) {
	t.Parallel()
	docs := fortunaResources(t)
	deploy := findResource(t, docs, "Deployment", "fortuna")
	pod := dig(deploy, "spec", "template", "spec")
	containers, _ := dig(pod, "containers").([]any)
	if len(containers) != 1 {
		t.Fatalf("expected exactly 1 container, got %d", len(containers))
	}
	c := containers[0]

	image, _ := dig(c, "image").(string)
	if !regexp.MustCompile(`^docker\.io/nginxinc/nginx-unprivileged:[0-9.]+-alpine@sha256:[0-9a-f]{64}$`).MatchString(image) {
		t.Errorf("image %q must be nginx-unprivileged pinned by digest", image)
	}

	want := map[string][2]any{
		"replicas":                 {dig(deploy, "spec", "replicas"), 1},
		"automountSAToken":         {dig(pod, "automountServiceAccountToken"), false},
		"enableServiceLinks":       {dig(pod, "enableServiceLinks"), false},
		"runAsNonRoot":             {dig(pod, "securityContext", "runAsNonRoot"), true},
		"runAsUser":                {dig(pod, "securityContext", "runAsUser"), 101},
		"seccomp":                  {dig(pod, "securityContext", "seccompProfile", "type"), "RuntimeDefault"},
		"allowPrivilegeEscalation": {dig(c, "securityContext", "allowPrivilegeEscalation"), false},
		"privileged":               {dig(c, "securityContext", "privileged"), false},
		"readOnlyRootFilesystem":   {dig(c, "securityContext", "readOnlyRootFilesystem"), true},
		"dropCaps":                 {dig(c, "securityContext", "capabilities", "drop", 0), "ALL"},
		"cpuRequest":               {dig(c, "resources", "requests", "cpu"), "10m"},
		"memRequest":               {dig(c, "resources", "requests", "memory"), "16Mi"},
		"memLimit":                 {dig(c, "resources", "limits", "memory"), "64Mi"},
		"cpuLimit":                 {dig(c, "resources", "limits", "cpu"), "100m"},
		"port":                     {dig(c, "ports", 0, "containerPort"), 8080},
		"readinessPath":            {dig(c, "readinessProbe", "httpGet", "path"), "/healthz"},
		"livenessPath":             {dig(c, "livenessProbe", "httpGet", "path"), "/healthz"},
	}
	for name, w := range want {
		if w[0] != w[1] {
			t.Errorf("Deployment fortuna %s = %v, want %v", name, w[0], w[1])
		}
	}

	volumes, _ := dig(pod, "volumes").([]any)
	for _, v := range volumes {
		if dig(v, "persistentVolumeClaim") != nil || dig(v, "hostPath") != nil {
			t.Errorf("volume %v must not use PVC or hostPath", dig(v, "name"))
		}
	}
	for _, d := range docs {
		if d["kind"] == "PersistentVolumeClaim" {
			t.Errorf("fortuna must not declare a PersistentVolumeClaim")
		}
	}
}

func TestFortunaConfigMapsCarryTheSite(t *testing.T) {
	t.Parallel()
	docs := fortunaResources(t)
	site := findResource(t, docs, "ConfigMap", "fortuna-site")
	index, _ := dig(site, "data", "index.html").(string)
	if !strings.Contains(index, "<title>FORTUNA — postura por regime de mercado</title>") || !strings.Contains(index, `src="assets/curva10.svg"`) {
		t.Errorf("ConfigMap fortuna-site index.html is not the FORTUNA landing page")
	}
	if strings.Contains(index, `src="http`) || strings.Contains(index, `href="http`) {
		t.Errorf("ConfigMap fortuna-site must not depend on external scripts, images, fonts or styles")
	}
	svg, _ := dig(site, "data", "curva10.svg").(string)
	if !strings.HasPrefix(svg, "<svg") || !strings.Contains(svg, "Curva de patrimônio do BTC") {
		t.Errorf("ConfigMap fortuna-site curva10.svg is not the equity curve")
	}

	nginx := findResource(t, docs, "ConfigMap", "fortuna-nginx")
	conf, _ := dig(nginx, "data", "default.conf").(string)
	for _, needle := range []string{"listen 8080;", "server_tokens off;", "location = /healthz", "Content-Security-Policy", "X-Content-Type-Options"} {
		if !strings.Contains(conf, needle) {
			t.Errorf("fortuna-nginx default.conf missing %q", needle)
		}
	}
	if strings.Contains(conf, "fonts.googleapis.com") || strings.Contains(conf, "fonts.gstatic.com") {
		t.Errorf("fortuna-nginx CSP must not allow removed third-party font dependencies")
	}
}

// O Rocket Loader da zona reescreve o HTML na borda: troca o type do <script>
// inline e injeta /cdn-cgi/.../rocket-loader.min.js, que a CSP bloqueia. O
// script de reveal nunca roda e as secoes .reveal ficam com opacity 0.
// `no-transform` faz o Cloudflare entregar o HTML intacto.
func TestFortunaOriginForbidsEdgeTransforms(t *testing.T) {
	t.Parallel()
	docs := fortunaResources(t)
	conf, _ := dig(findResource(t, docs, "ConfigMap", "fortuna-nginx"), "data", "default.conf").(string)
	if !regexp.MustCompile(`add_header\s+Cache-Control\s+"[^"]*\bno-transform\b[^"]*"\s+always;`).MatchString(conf) {
		t.Errorf("fortuna-nginx must send Cache-Control: no-transform so Cloudflare does not rewrite the page")
	}

	// nginx so le default.conf no start: mudar a config sem mudar a revisao
	// deixa o pod antigo servindo a config velha.
	deploy := findResource(t, docs, "Deployment", "fortuna")
	if rev := dig(deploy, "spec", "template", "metadata", "annotations", "fortuna.vinny.dev.br/nginx-config-revision"); rev != "3" {
		t.Errorf("nginx-config-revision = %v, want \"3\" after removing third-party font CSP allowances", rev)
	}
}

func TestFortunaIsPublishedThroughTraefikWithLetsEncrypt(t *testing.T) {
	t.Parallel()
	docs := fortunaResources(t)

	svc := findResource(t, docs, "Service", "fortuna")
	if dig(svc, "spec", "type") != nil && dig(svc, "spec", "type") != "ClusterIP" {
		t.Errorf("Service fortuna must be ClusterIP (no paid load balancer), got %v", dig(svc, "spec", "type"))
	}
	if dig(svc, "spec", "selector", "app") != "fortuna" || dig(svc, "spec", "ports", 0, "port") != 80 || dig(svc, "spec", "ports", 0, "targetPort") != "http" {
		t.Errorf("Service fortuna must route port 80 to the pod's http port")
	}

	cert := findResource(t, docs, "Certificate", "fortuna-vinny-dev-br")
	if dig(cert, "spec", "issuerRef", "name") != "letsencrypt-prod" || dig(cert, "spec", "issuerRef", "kind") != "ClusterIssuer" || dig(cert, "spec", "secretName") != "fortuna-tls" || dig(cert, "spec", "dnsNames", 0) != fortunaHost {
		t.Errorf("Certificate must request %s from ClusterIssuer letsencrypt-prod into fortuna-tls", fortunaHost)
	}

	ing := findResource(t, docs, "Ingress", "fortuna")
	if dig(ing, "spec", "ingressClassName") != "traefik" || dig(ing, "spec", "rules", 0, "host") != fortunaHost || dig(ing, "spec", "tls", 0, "secretName") != "fortuna-tls" || dig(ing, "spec", "tls", 0, "hosts", 0) != fortunaHost {
		t.Errorf("Ingress fortuna must publish %s via Traefik with fortuna-tls", fortunaHost)
	}
	if dig(ing, "spec", "rules", 0, "http", "paths", 0, "backend", "service", "name") != "fortuna" {
		t.Errorf("Ingress fortuna must target Service fortuna")
	}
}

// http://fortuna.vinny.dev.br redireciona para https no Traefik. O
// redirectScheme do Traefik decide o esquema pelo X-Forwarded-Proto, que so e
// o do visitante porque os entrypoints confiam nas faixas da Cloudflare
// (TestTraefikTrustsOnlyCloudflareForwardedHeaders). O Middleware fica no
// namespace fortuna e so o Ingress da Fortuna o referencia.
func TestFortunaRedirectsHTTPToHTTPSInTraefik(t *testing.T) {
	t.Parallel()
	docs := fortunaResources(t)

	mw := findResource(t, docs, "Middleware", "redirect-https")
	if dig(mw, "apiVersion") != "traefik.io/v1alpha1" || dig(mw, "metadata", "namespace") != "fortuna" {
		t.Errorf("Middleware redirect-https must be traefik.io/v1alpha1 in namespace fortuna")
	}
	rs := dig(mw, "spec", "redirectScheme")
	if dig(rs, "scheme") != "https" || dig(rs, "permanent") != true {
		t.Errorf("Middleware redirect-https must be redirectScheme {scheme: https, permanent: true}, got %v", rs)
	}
	if port := dig(rs, "port"); port != nil && port != "443" {
		t.Errorf("Middleware redirect-https must not redirect to a non-standard port, got %v", port)
	}

	ing := findResource(t, docs, "Ingress", "fortuna")
	if got := dig(ing, "metadata", "annotations", "traefik.ingress.kubernetes.io/router.middlewares"); got != "fortuna-redirect-https@kubernetescrd" {
		t.Errorf("Ingress fortuna router.middlewares = %v, want fortuna-redirect-https@kubernetescrd", got)
	}
	// O router precisa existir nos dois entrypoints: no web para redirecionar e
	// no websecure para servir (a Cloudflare em Full/Strict chega por 443
	// mesmo quando o visitante usou http).
	if ep := dig(ing, "metadata", "annotations", "traefik.ingress.kubernetes.io/router.entrypoints"); ep != nil {
		t.Errorf("Ingress fortuna must not pin router.entrypoints, got %v", ep)
	}
}

// O redirect e da Fortuna; nenhum outro Ingress do cluster pode herdar o
// middleware por engano.
func TestOnlyFortunaUsesTheRedirectMiddleware(t *testing.T) {
	t.Parallel()
	paths, err := filepath.Glob(filepath.Join(fortunaArgoDir(t), "manifests", "*", "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	for _, d := range loadYAMLDocs(t, paths...) {
		if d["kind"] != "Ingress" {
			continue
		}
		mws, _ := dig(d, "metadata", "annotations", "traefik.ingress.kubernetes.io/router.middlewares").(string)
		if strings.Contains(mws, "fortuna-redirect-https") && (dig(d, "metadata", "namespace") != "fortuna" || dig(d, "metadata", "name") != "fortuna") {
			t.Errorf("Ingress %v/%v must not use fortuna-redirect-https", dig(d, "metadata", "namespace"), dig(d, "metadata", "name"))
		}
	}
}

func TestFortunaNetworkPolicyDeniesAllButTraefik(t *testing.T) {
	t.Parallel()
	docs := fortunaResources(t)

	deny := findResource(t, docs, "NetworkPolicy", "default-deny-all")
	if sel, _ := dig(deny, "spec", "podSelector").(map[string]any); len(sel) != 0 {
		t.Errorf("default-deny-all must select every pod")
	}
	types, _ := dig(deny, "spec", "policyTypes").([]any)
	if !containsAny(types, "Ingress") || !containsAny(types, "Egress") {
		t.Errorf("default-deny-all must deny Ingress and Egress, got %v", types)
	}

	np := findResource(t, docs, "NetworkPolicy", "fortuna")
	if dig(np, "spec", "podSelector", "matchLabels", "app") != "fortuna" {
		t.Errorf("NetworkPolicy fortuna must select app=fortuna")
	}
	if dig(np, "spec", "ingress", 0, "from", 0, "namespaceSelector", "matchLabels", "kubernetes.io/metadata.name") != "traefik" ||
		dig(np, "spec", "ingress", 0, "from", 0, "podSelector", "matchLabels", "app.kubernetes.io/name") != "traefik" ||
		dig(np, "spec", "ingress", 0, "ports", 0, "port") != 8080 {
		t.Errorf("NetworkPolicy fortuna must only admit Traefik pods on 8080")
	}
	if ingress, _ := dig(np, "spec", "ingress").([]any); len(ingress) != 1 {
		t.Errorf("NetworkPolicy fortuna must have a single ingress rule, got %d", len(ingress))
	}
	if egress, ok := dig(np, "spec", "egress").([]any); !ok || len(egress) != 0 {
		t.Errorf("NetworkPolicy fortuna must deny all egress (egress: [])")
	}
}

// Host novo no k3s entra no ruleset Full (strict); sem isso o Cloudflare fala
// HTTP puro com o origin (zona em Flexible).
func TestFortunaHostIsInCloudflareStrictRuleset(t *testing.T) {
	t.Parallel()
	_, filename, _, _ := runtime.Caller(0)
	repoRoot := filepath.Dir(filepath.Dir(filepath.Dir(filename)))
	body, err := os.ReadFile(filepath.Join(repoRoot, "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "dns", "terragrunt.hcl"))
	if err != nil {
		t.Fatal(err)
	}
	rule := regexp.MustCompile(`(?s)rules \{[^{}]*expression\s*=\s*"([^\n]*)"\s*\n\s*ref\s*=\s*"k3s-origin-full-strict"`).FindSubmatch(body)
	if rule == nil {
		t.Fatal("ruleset k3s-origin-full-strict not found")
	}
	if !strings.Contains(string(rule[1]), `\"`+fortunaHost+`\"`) {
		t.Errorf("k3s-origin-full-strict expression must include %s, got %s", fortunaHost, rule[1])
	}
}

func containsAny(values []any, want string) bool {
	for _, v := range values {
		if v == want {
			return true
		}
	}
	return false
}
