//go:build unit

package unit

import (
	"bytes"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"
)

// Argo CD Image Updater, PR de plataforma (t_615e2fd7). Desenho:
// docs/IMAGE-UPDATER.md e hermes/athena:decisions/argocd-image-updater-desenho.md.
//
// Versoes conferidas nas release notes: chart 1.5.4 (appVersion v1.5.1) com a
// IMAGEM v1.4.1, a unica v1.x com o fix do #1926 (PR #1938: o write-back argocd
// nao reverte mais mudancas concorrentes no spec da Application). A CRD e as
// flags do `run` sao identicas entre v1.4.1 e v1.5.1. O cluster roda o chart
// argo-cd 10.20.12 = v3.6.6. Bump de qualquer um exige revisitar o fix e a
// compatibilidade: por isso os pins ficam travados aqui, e nao so no YAML.
const (
	imageUpdaterChartVersion = "1.5.4"
	imageUpdaterAppVersion   = "v1.4.1"
	imageUpdaterArgoCDChart  = "10.20.12"
	imageUpdaterGhcrSecret   = "ghcr-image-updater"
	imageUpdaterCRDGroup     = "argocd-image-updater.argoproj.io"
	infraIacRepo             = "https://github.com/Vinny1892/infra-iac.git"
)

func imageUpdaterApps(t *testing.T) (controller, config map[string]any) {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "argocd-image-updater.yaml"))
	require.Len(t, docs, 2, "apps/argocd-image-updater.yaml: controller + config")
	for _, d := range docs {
		switch dig(d, "metadata", "name") {
		case "argocd-image-updater":
			controller = d
		case "image-updater-config":
			config = d
		}
	}
	require.NotNil(t, controller, "Application argocd-image-updater ausente")
	require.NotNil(t, config, "Application image-updater-config ausente")
	return controller, config
}

func imageUpdaterProject(t *testing.T, name string) map[string]any {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "projects.yaml"))
	p := findDoc(docs, "AppProject", name)
	require.NotNil(t, p, "AppProject %s ausente", name)
	return p
}

func groupKinds(list any) []string {
	var out []string
	items, _ := list.([]any)
	for _, raw := range items {
		g, _ := dig(raw, "group").(string)
		k, _ := dig(raw, "kind").(string)
		out = append(out, g+"/"+k)
	}
	sort.Strings(out)
	return out
}

func imageUpdaterValues(t *testing.T) map[string]any {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "values", "argocd-image-updater.yaml"))
	require.Len(t, docs, 1)
	return docs[0]
}

// Versao pinada (semver exato, nunca range/latest), imagem por digest e o
// Argo CD do cluster na linha com que a compatibilidade foi conferida.
func TestImageUpdaterChartPinnedAndCompatible(t *testing.T) {
	t.Parallel()
	controller, _ := imageUpdaterApps(t)
	require.Equal(t, "oci-image-updater", dig(controller, "spec", "project"))
	require.Equal(t, "argocd", dig(controller, "spec", "destination", "namespace"))

	chart := dig(controller, "spec", "sources", 0)
	require.Equal(t, "https://argoproj.github.io/argo-helm", dig(chart, "repoURL"))
	require.Equal(t, "argocd-image-updater", dig(chart, "chart"))
	require.Equal(t, imageUpdaterChartVersion, dig(chart, "targetRevision"),
		"bump do chart = PR de plataforma; confira a compatibilidade com o argo-cd e atualize este teste")
	require.Regexp(t, `^\d+\.\d+\.\d+$`, dig(chart, "targetRevision"), "chart tem de ser pinado em versao exata")

	values := imageUpdaterValues(t)
	tag, _ := dig(values, "image", "tag").(string)
	require.Regexp(t, `^`+regexp.QuoteMeta(imageUpdaterAppVersion)+`@sha256:[0-9a-f]{64}$`, tag,
		"imagem do Updater pinada em tag + digest; v1.4.1 por causa do fix do #1926")
	require.Equal(t, "IfNotPresent", dig(values, "image", "pullPolicy"))

	argo := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "argocd.yaml"))
	require.Len(t, argo, 1)
	require.Equal(t, imageUpdaterArgoCDChart, dig(argo[0], "spec", "sources", 0, "targetRevision"),
		"o argo-cd mudou: confira nas release notes do Image Updater se a v1.x continua compativel")
}

// O render real do chart (helm template --include-crds) so pode produzir o que
// o project oci-image-updater permite: CRD no cluster, o resto em argocd e
// dentro da allowlist. Nada de ClusterRole (createClusterRoles=false).
func TestImageUpdaterRenderFitsMinimalProject(t *testing.T) {
	t.Parallel()
	controller, _ := imageUpdaterApps(t)
	project := imageUpdaterProject(t, "oci-image-updater")

	require.Equal(t, []string{"apiextensions.k8s.io/CustomResourceDefinition"}, groupKinds(dig(project, "spec", "clusterResourceWhitelist")))
	require.Equal(t, []string{
		"/ConfigMap", "/ServiceAccount", "apps/Deployment", "external-secrets.io/ExternalSecret",
		"rbac.authorization.k8s.io/Role", "rbac.authorization.k8s.io/RoleBinding",
	}, groupKinds(dig(project, "spec", "namespaceResourceWhitelist")))
	require.ElementsMatch(t, []string{"argoproj.io/AppProject", "argoproj.io/Application", "argoproj.io/ApplicationSet"},
		groupKinds(dig(project, "spec", "namespaceResourceBlacklist")))
	require.ElementsMatch(t, []any{"https://argoproj.github.io/argo-helm", infraIacRepo}, dig(project, "spec", "sourceRepos"))

	helm, err := exec.LookPath("helm")
	require.NoError(t, err, "helm ausente no PATH; instale pelo mise.toml")
	dir := t.TempDir()
	chart := dig(controller, "spec", "sources", 0)
	cmd := exec.Command(helm, "template", dig(chart, "helm", "releaseName").(string), "argocd-image-updater",
		"--repo", "https://argoproj.github.io/argo-helm", "--version", imageUpdaterChartVersion,
		"--namespace", "argocd", "--include-crds",
		"--values", filepath.Join(fortunaArgoDir(t), "values", "argocd-image-updater.yaml"))
	cmd.Env = append(os.Environ(),
		"HELM_CACHE_HOME="+filepath.Join(dir, "cache"),
		"HELM_CONFIG_HOME="+filepath.Join(dir, "config"),
		"HELM_DATA_HOME="+filepath.Join(dir, "data"))
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	require.NoError(t, err, "helm template: %s", stderr.String())

	allowed := map[string]bool{}
	for _, gk := range groupKinds(dig(project, "spec", "namespaceResourceWhitelist")) {
		allowed[gk] = true
	}
	dec := yaml.NewDecoder(bytes.NewReader(out))
	var crds, deployments int
	var registriesConf, image string
	for {
		var doc map[string]any
		if err := dec.Decode(&doc); errors.Is(err, io.EOF) {
			break
		} else {
			require.NoError(t, err)
		}
		if doc == nil {
			continue
		}
		apiVersion, _ := doc["apiVersion"].(string)
		gk := groupOf(apiVersion) + "/" + doc["kind"].(string)
		name := dig(doc, "metadata", "name")
		switch {
		case gk == "apiextensions.k8s.io/CustomResourceDefinition":
			crds++
			require.Equal(t, imageUpdaterCRDGroup, dig(doc, "spec", "group"))
			require.Equal(t, "ImageUpdater", dig(doc, "spec", "names", "kind"))
		case allowed[gk]:
			require.Equal(t, "argocd", dig(doc, "metadata", "namespace"), "%s/%v fora de argocd", gk, name)
		default:
			t.Errorf("render produz %s/%v, fora da allowlist do project oci-image-updater", gk, name)
		}
		if gk == "/ConfigMap" && name == "argocd-image-updater-config" {
			registriesConf, _ = dig(doc, "data", "registries.conf").(string)
		}
		if gk == "apps/Deployment" {
			deployments++
			image, _ = dig(doc, "spec", "template", "spec", "containers", 0, "image").(string)
		}
	}
	require.Equal(t, 1, crds, "CRD ImageUpdater tem de vir do chart (--include-crds)")
	require.Equal(t, 1, deployments)
	require.True(t, strings.HasPrefix(image, "quay.io/argoprojlabs/argocd-image-updater:"+imageUpdaterAppVersion+"@sha256:"), "imagem = %s", image)

	var conf struct {
		Registries []map[string]any `yaml:"registries"`
	}
	require.NoError(t, yaml.Unmarshal([]byte(registriesConf), &conf), "registries.conf: %q", registriesConf)
	require.Len(t, conf.Registries, 1, "so o ghcr e gerido")
	require.Equal(t, "ghcr.io", conf.Registries[0]["prefix"])
	require.Equal(t, "https://ghcr.io", conf.Registries[0]["api_url"])
	require.Equal(t, "pullsecret:argocd/"+imageUpdaterGhcrSecret, conf.Registries[0]["credentials"])
}

// O project dos CRs so aceita ImageUpdater em argocd, so deste repo, e nada de
// cluster. Application/AppProject/ApplicationSet ficam bloqueados (gotcha do
// deny-all). Todo arquivo do diretorio e um CR ImageUpdater.
func TestOCIImageUpdaterConfigProjectOnlyAllowsImageUpdater(t *testing.T) {
	t.Parallel()
	_, config := imageUpdaterApps(t)
	project := imageUpdaterProject(t, "oci-image-updater-config")

	require.Equal(t, "oci-image-updater-config", dig(config, "spec", "project"))
	require.Equal(t, "argocd", dig(config, "spec", "destination", "namespace"))
	require.Equal(t, infraIacRepo, dig(config, "spec", "source", "repoURL"))
	path, _ := dig(config, "spec", "source", "path").(string)
	require.Equal(t, "oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/image-updater-config", path)
	require.Nil(t, dig(config, "spec", "source", "directory", "recurse"), "sem recurse: um CR por arquivo na raiz do diretorio")

	require.Equal(t, []any{infraIacRepo}, dig(project, "spec", "sourceRepos"))
	dests, _ := dig(project, "spec", "destinations").([]any)
	require.Len(t, dests, 1)
	require.Equal(t, "argocd", dig(dests[0], "namespace"))
	require.Equal(t, "https://kubernetes.default.svc", dig(dests[0], "server"))
	cluster, present := dig(project, "spec").(map[string]any)["clusterResourceWhitelist"]
	require.True(t, present, "clusterResourceWhitelist explicito e vazio")
	require.Empty(t, cluster)
	require.Equal(t, []string{imageUpdaterCRDGroup + "/ImageUpdater"}, groupKinds(dig(project, "spec", "namespaceResourceWhitelist")))
	require.ElementsMatch(t, []string{"argoproj.io/AppProject", "argoproj.io/Application", "argoproj.io/ApplicationSet"},
		groupKinds(dig(project, "spec", "namespaceResourceBlacklist")))

	for _, r := range loadLocalResources(t, filepath.Join(repoRoot(t), filepath.FromSlash(path)), false) {
		gk := groupOf(r.APIVersion) + "/" + r.Kind
		if gk != imageUpdaterCRDGroup+"/ImageUpdater" {
			t.Errorf("%s: %s/%s; image-updater-config so aceita ImageUpdater", r.file, gk, r.Metadata.Name)
		}
		if r.Metadata.Namespace != "" && r.Metadata.Namespace != "argocd" {
			t.Errorf("%s: ImageUpdater %s fora de argocd", r.file, r.Metadata.Name)
		}
	}
}

// Regras de todo CR ImageUpdater (vazio neste PR; trava o piloto e os
// seguintes): namePattern exato (glob pegaria Application de plataforma),
// allowTags com prefixo `regexp:` (sem ele o Updater trata o valor como nome
// literal), write-back argocd, plataforma linux/arm64 e nada de `latest`.
func TestImageUpdaterCRsFollowDesignRules(t *testing.T) {
	t.Parallel()
	dir := filepath.Join(fortunaArgoDir(t), "manifests", "image-updater-config")
	paths, err := filepath.Glob(filepath.Join(dir, "*.yaml"))
	require.NoError(t, err)
	exact := regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)
	checkSettings := func(where string, s any) {
		if s == nil {
			return
		}
		if at, ok := dig(s, "allowTags").(string); ok && !strings.HasPrefix(at, "regexp:") {
			t.Errorf("%s: allowTags %q sem prefixo regexp:", where, at)
		}
		if p, ok := dig(s, "platforms").([]any); ok && !(len(p) == 1 && p[0] == "linux/arm64") {
			t.Errorf("%s: platforms = %v, want [linux/arm64]", where, p)
		}
	}
	for _, d := range loadYAMLDocs(t, paths...) {
		require.Equal(t, "ImageUpdater", d["kind"])
		name, _ := dig(d, "metadata", "name").(string)
		if m := dig(d, "spec", "writeBackConfig", "method"); m != nil && m != "argocd" {
			t.Errorf("ImageUpdater %v: writeBackConfig.method = %v, want argocd", name, m)
		}
		checkSettings("ImageUpdater "+name, dig(d, "spec", "commonUpdateSettings"))
		refs, _ := dig(d, "spec", "applicationRefs").([]any)
		require.NotEmpty(t, refs, "ImageUpdater %v sem applicationRefs", name)
		for _, ref := range refs {
			np, _ := dig(ref, "namePattern").(string)
			if !exact.MatchString(np) {
				t.Errorf("ImageUpdater %v: namePattern %q nao e um nome exato de Application", name, np)
			}
			if m := dig(ref, "writeBackConfig", "method"); m != nil && m != "argocd" {
				t.Errorf("ImageUpdater %v/%s: write-back %v, want argocd", name, np, m)
			}
			if dig(ref, "useAnnotations") == true {
				t.Errorf("ImageUpdater %v/%s: useAnnotations e legado", name, np)
			}
			checkSettings(np, dig(ref, "commonUpdateSettings"))
			imgs, _ := dig(ref, "images").([]any)
			for _, img := range imgs {
				in, _ := dig(img, "imageName").(string)
				if strings.HasSuffix(in, ":latest") {
					t.Errorf("%s: imagem %q em latest", np, in)
				}
				checkSettings(np+" "+in, dig(img, "commonUpdateSettings"))
			}
		}
	}
}

// O root ignora o override que o write-back argocd grava e respeita isso no
// sync; sem isto o selfHeal do root desfaz o Updater. A ordem do arquivo
// continua travada por TestOCIRootAppLeavesDefaultBeforeLockingIt.
func TestOCIRootAppIgnoresImageUpdaterOverride(t *testing.T) {
	t.Parallel()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "root-app.yaml"))
	root := findDoc(docs, "Application", "k3s-oci-apps")
	require.NotNil(t, root)

	found := false
	diffs, _ := dig(root, "spec", "ignoreDifferences").([]any)
	for _, d := range diffs {
		if dig(d, "group") != "argoproj.io" || dig(d, "kind") != "Application" {
			continue
		}
		if dig(d, "name") != nil || dig(d, "namespace") != nil {
			continue // tem de valer para toda Application
		}
		ptrs, _ := dig(d, "jsonPointers").([]any)
		jqs, _ := dig(d, "jqPathExpressions").([]any)
		if containsAny(ptrs, "/spec/source/kustomize/images") || containsAny(jqs, ".spec.source.kustomize.images") {
			found = true
		}
	}
	require.True(t, found, "root precisa de ignoreDifferences argoproj.io/Application em /spec/source/kustomize/images")
	opts, _ := dig(root, "spec", "syncPolicy", "syncOptions").([]any)
	require.True(t, containsAny(opts, "RespectIgnoreDifferences=true"), "sem RespectIgnoreDifferences o sync do root sobrescreve o Updater")
	require.Equal(t, true, dig(root, "spec", "syncPolicy", "automated", "selfHeal"))
	require.Equal(t, true, dig(root, "spec", "syncPolicy", "automated", "prune"))

	// Quem escreve kustomize.images e o Updater, nunca o git: uma Application
	// que declare o bloco teria a mudanca ignorada pelo root em silencio.
	appPaths, err := filepath.Glob(filepath.Join(fortunaArgoDir(t), "apps", "*.yaml"))
	require.NoError(t, err)
	for _, app := range loadYAMLDocs(t, appPaths...) {
		if app["kind"] != "Application" {
			continue
		}
		if dig(app, "spec", "source", "kustomize", "images") != nil {
			t.Errorf("Application %v declara spec.source.kustomize.images no git", dig(app, "metadata", "name"))
		}
	}
}

// Credencial do ghcr: ExternalSecret no ns argocd lendo so Lab-IAC/Github, tipo
// dockerconfigjson, store liberado para argocd. Nenhum Secret nem token no git.
func TestImageUpdaterGhcrExternalSecretHasNoPlaintext(t *testing.T) {
	t.Parallel()
	dir := filepath.Join(fortunaArgoDir(t), "manifests", "argocd-image-updater")
	paths, err := filepath.Glob(filepath.Join(dir, "*.yaml"))
	require.NoError(t, err)
	require.NotEmpty(t, paths)
	docs := loadYAMLDocs(t, paths...)
	// ghcr (leitura) + git (write-back, t_2e5798aa; coberto em image_updater_git_test.go).
	require.Len(t, docs, 2, "so os ExternalSecrets do ghcr e do write-back git")
	es := findDoc(docs, "ExternalSecret", imageUpdaterGhcrSecret)
	require.NotNil(t, es, "ExternalSecret %s", imageUpdaterGhcrSecret)
	require.Equal(t, "ExternalSecret", es["kind"])
	require.Equal(t, imageUpdaterGhcrSecret, dig(es, "metadata", "name"))
	require.Equal(t, "argocd", dig(es, "metadata", "namespace"))
	require.Equal(t, "onepassword", dig(es, "spec", "secretStoreRef", "name"))
	require.Equal(t, "ClusterSecretStore", dig(es, "spec", "secretStoreRef", "kind"))
	require.Equal(t, imageUpdaterGhcrSecret, dig(es, "spec", "target", "name"))
	require.Equal(t, "kubernetes.io/dockerconfigjson", dig(es, "spec", "target", "template", "type"))
	tmpl, _ := dig(es, "spec", "target", "template", "data", ".dockerconfigjson").(string)
	require.Contains(t, tmpl, "{{ .token }}", "o token vem do cofre pelo template")

	data, _ := dig(es, "spec", "data").([]any)
	require.Len(t, data, 1)
	require.Equal(t, "Github/credential", dig(data[0], "remoteRef", "key"), "mesmo item do ghcr-render; escopo novo = decisao do Vinicius")
	require.Nil(t, dig(es, "spec", "dataFrom"), "nada de dataFrom: puxaria o item inteiro")

	// Nada que pareca credencial em claro nos arquivos do Updater.
	secretish := regexp.MustCompile(`gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|"auth"\s*:\s*"[A-Za-z0-9+/=]{16,}"`)
	files := append([]string{
		filepath.Join(fortunaArgoDir(t), "values", "argocd-image-updater.yaml"),
		filepath.Join(fortunaArgoDir(t), "apps", "argocd-image-updater.yaml"),
	}, paths...)
	for _, f := range files {
		raw, err := os.ReadFile(f)
		require.NoError(t, err)
		require.False(t, secretish.Match(raw), "%s parece conter credencial em claro", f)
	}
	for _, d := range docs {
		require.NotEqual(t, "Secret", d["kind"], "Secret nativo no git")
	}

	store := findResource(t, loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "external-secrets", "cluster-secret-store.yaml")), "ClusterSecretStore", "onepassword")
	require.True(t, containsAny(dig(store, "spec", "conditions", 0, "namespaces").([]any), "argocd"),
		"ClusterSecretStore onepassword precisa liberar argocd para o ghcr-image-updater")
}
