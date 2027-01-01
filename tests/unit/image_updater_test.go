//go:build unit

package unit

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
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

// Escopo dos CRs (QA t_6bdf4f49, follow-up t_1c7345c3). A v1.4.1 aceita
// Application Helm e grava spec.source.helm.parameters, e a Role do Updater
// tem patch em toda Application de argocd. "Plataforma fora por construcao"
// (decisao 5 do desenho) so vale se o teste recusar alvo de plataforma: o
// formato do namePattern nao basta, `longhorn` e um nome exato valido.
//
// Allowlist explicita de projects que um CR pode mirar. Incluir um project
// aqui e mudanca de plataforma (trilha platform), nunca parte do PR de uma app.
var imageUpdaterWorkloadProjects = map[string]bool{"oci-workloads": true}

// So imagem nossa: o registries.conf so tem credencial do ghcr, e imagem de
// terceiro sobe na cadencia de quem publica, nao na nossa.
const imageUpdaterImagePrefix = "ghcr.io/vinny1892/"

// Nomes que o Argo CD reconhece como fonte Kustomize.
var kustomizationFiles = []string{"kustomization.yaml", "kustomization.yml", "Kustomization"}

// imageUpdaterTargetApps indexa por nome as Applications de apps/*.yaml (o
// root k3s-oci-apps fica em root-app.yaml e, de proposito, nao entra).
func imageUpdaterTargetApps(t *testing.T) map[string]map[string]any {
	t.Helper()
	paths, err := filepath.Glob(filepath.Join(fortunaArgoDir(t), "apps", "*.yaml"))
	require.NoError(t, err)
	apps := map[string]map[string]any{}
	for _, d := range loadYAMLDocs(t, paths...) {
		if d["kind"] != "Application" {
			continue
		}
		name, _ := dig(d, "metadata", "name").(string)
		_, dup := apps[name]
		require.False(t, dup, "Application %s duplicada em apps/", name)
		apps[name] = d
	}
	return apps
}

// Remotes aceitos para write-back git: so este repo (HTTPS do Argo ou SSH da
// deploy key dedicada).
var imageUpdaterGitRepos = map[string]bool{
	infraIacRepo:                                   true,
	"git@github.com:Vinny1892/infra-iac.git":       true,
	"ssh://git@github.com/Vinny1892/infra-iac.git": true,
}

// O Updater (pkg/argocd/gitcreds.go) faz SplitN("/", 2) depois de
// `git:secret:` e le o Secret <ns>/<nome>. O nome tem de ser um nome de Secret
// valido (DNS-1123 subdomain, ate 253), nunca vazio nem com outra barra.
var imageUpdaterGitSecretName = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$`)

func imageUpdaterGitSecretMethod(method string) bool {
	name, ok := strings.CutPrefix(method, "git:secret:argocd/")
	return ok && len(name) <= 253 && imageUpdaterGitSecretName.MatchString(name)
}

func hasKustomization(dir string) bool {
	for _, f := range kustomizationFiles {
		if _, err := os.Stat(filepath.Join(dir, f)); err == nil {
			return true
		}
	}
	return false
}

// imageUpdaterTargetViolations diz por que a Application `name` nao pode ser
// alvo de um CR: tem de existir em apps/, estar num project de workload e ser
// Kustomize deste repo (fonte unica, sem chart/helm/plugin/directory, com
// kustomization no path). root = raiz do repo, para achar o kustomization.
func imageUpdaterTargetViolations(name string, apps map[string]map[string]any, root string) []string {
	_, v := imageUpdaterTarget(name, apps, root)
	return v
}

// imageUpdaterTarget devolve tambem o spec.source.path da Application, que e o
// unico diretorio onde o write-back git pode escrever.
func imageUpdaterTarget(name string, apps map[string]map[string]any, root string) (string, []string) {
	app, ok := apps[name]
	if !ok {
		return "", []string{"Application " + name + " nao existe em apps/*.yaml"}
	}
	var out []string
	if p, _ := dig(app, "spec", "project").(string); !imageUpdaterWorkloadProjects[p] {
		out = append(out, "Application "+name+" esta no project "+p+", fora da allowlist de workload")
	}
	if dig(app, "spec", "sources") != nil {
		out = append(out, "Application "+name+" usa spec.sources (multi-source); o alvo tem de ser Kustomize de fonte unica")
	}
	src, _ := dig(app, "spec", "source").(map[string]any)
	if src == nil {
		return "", append(out, "Application "+name+" sem spec.source")
	}
	for _, k := range []string{"chart", "helm", "plugin", "directory"} {
		if _, has := src[k]; has {
			out = append(out, "Application "+name+": spec.source."+k+" presente; o alvo tem de ser Kustomize, nunca Helm")
		}
	}
	if src["repoURL"] != infraIacRepo {
		out = append(out, "Application "+name+": repoURL fora do infra-iac")
	}
	path, _ := src["path"].(string)
	if path == "" || strings.Contains(path, "..") || strings.HasPrefix(path, "/") {
		return "", append(out, "Application "+name+": spec.source.path invalido")
	}
	if !hasKustomization(filepath.Join(root, filepath.FromSlash(path))) {
		out = append(out, "Application "+name+": "+path+" sem kustomization.yaml; o write-back so e seguro em fonte Kustomize")
	}
	return path, out
}

// imageUpdaterWriteBackViolations: o write-back efetivo de um applicationRef
// (o do ref sobrepoe o do spec, campo a campo) so pode ser `argocd` ou git
// neste repo, no master, escrevendo no kustomization da PROPRIA app. Nunca
// helmvalues, nunca outro diretorio: a deploy key tem bypass do ruleset do
// master, entao o teste e a unica coisa entre um CR e um commit em manifest
// de plataforma. Alvos do Updater (pkg/argocd/git.go): vazio ou
// `kustomization` = path da app; `kustomization:<p>` relativo ao path da app,
// ou a raiz do repo se <p> comeca com `/`.
func imageUpdaterWriteBackViolations(where string, spec, ref any, appPath string) []string {
	field := func(path ...any) string {
		if v, ok := dig(ref, path...).(string); ok && v != "" {
			return v
		}
		v, _ := dig(spec, path...).(string)
		return v
	}
	method := field("writeBackConfig", "method")
	// A Role do Updater (manifests/argocd-image-updater/rbac.yaml, t_62ff2b2d)
	// so le Applications e so le o Secret argocd-image-updater-git por nome:
	//   - argocd (o default, method vazio) faz c.Update na Application;
	//   - git / git:repocreds le os repo secrets do Argo pelo SettingsManager
	//     (list/watch de secrets e configmaps);
	//   - git:secret:<outro> le um Secret fora do resourceNames.
	// Todos dariam `forbidden` em runtime; aqui falham no PR.
	if method == "" || method == "argocd" {
		out := []string{fmt.Sprintf("%s: write-back argocd exige update em Applications; a Role do Updater so le. Use %s", where, imageUpdaterGitMethod)}
		if dig(ref, "writeBackConfig", "gitConfig") != nil || dig(spec, "writeBackConfig", "gitConfig") != nil {
			out = append(out, where+": gitConfig sem method git")
		}
		return out
	}
	var out []string
	if !imageUpdaterGitSecretMethod(method) {
		out = append(out, fmt.Sprintf("%s: write-back %q; so git:secret:argocd/<secret>", where, method))
	} else if method != imageUpdaterGitMethod {
		out = append(out, fmt.Sprintf("%s: write-back %q; so %s (unico Secret git no resourceNames da Role)", where, method, imageUpdaterGitMethod))
	}
	// Modo PR (v1.4.1, gitConfig.pullRequest): push num branch gerado por
	// template e PR pela API do provedor. Fora do desenho aprovado pelo Leo
	// (t_1c7345c3: commit direto no master pela deploy key); adotar e decisao
	// de plataforma, com credencial e escopo proprios.
	if dig(ref, "writeBackConfig", "gitConfig", "pullRequest") != nil || dig(spec, "writeBackConfig", "gitConfig", "pullRequest") != nil {
		out = append(out, where+": gitConfig.pullRequest fora do desenho (commit direto no master)")
	}
	if repo := field("writeBackConfig", "gitConfig", "repository"); repo != "" && !imageUpdaterGitRepos[repo] {
		out = append(out, fmt.Sprintf("%s: write-back git em %q, fora do infra-iac", where, repo))
	}
	if b := field("writeBackConfig", "gitConfig", "branch"); b != "master" {
		out = append(out, fmt.Sprintf("%s: write-back git no branch %q, want master", where, b))
	}
	target := field("writeBackConfig", "gitConfig", "writeBackTarget")
	if target != "" && target != "kustomization" && !strings.HasPrefix(target, "kustomization:") {
		return append(out, fmt.Sprintf("%s: writeBackTarget %q; so o kustomization da propria app", where, target))
	}
	if appPath == "" {
		return out // alvo invalido ja reportado
	}
	dir := appPath
	if p := strings.TrimPrefix(strings.TrimPrefix(target, "kustomization"), ":"); p != "" {
		if strings.HasPrefix(p, "/") {
			dir = strings.TrimPrefix(filepath.ToSlash(filepath.Clean(p)), "/")
		} else {
			dir = filepath.ToSlash(filepath.Clean(filepath.Join(appPath, p)))
		}
	}
	if dir != appPath {
		out = append(out, fmt.Sprintf("%s: writeBackTarget %q escreve em %s, fora de %s (path da app)", where, target, dir, appPath))
	}
	return out
}

// imageUpdaterCRViolations aplica as regras de desenho a um CR: namePattern
// exato (glob pegaria Application de plataforma) e com alvo de workload
// Kustomize, imagens so do ghcr.io/vinny1892/, allowTags com prefixo
// `regexp:` (sem ele o Updater trata o valor como nome literal), write-back
// argocd ou git restrito ao kustomization da propria app, plataforma
// linux/arm64 e nada de `latest`.
func imageUpdaterCRViolations(d map[string]any, apps map[string]map[string]any, root string) []string {
	var out []string
	errf := func(format string, a ...any) { out = append(out, fmt.Sprintf(format, a...)) }
	exact := regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)
	checkSettings := func(where string, s any) {
		if s == nil {
			return
		}
		if at, ok := dig(s, "allowTags").(string); ok && !strings.HasPrefix(at, "regexp:") {
			errf("%s: allowTags %q sem prefixo regexp:", where, at)
		}
		if p, ok := dig(s, "platforms").([]any); ok && !(len(p) == 1 && p[0] == "linux/arm64") {
			errf("%s: platforms = %v, want [linux/arm64]", where, p)
		}
	}
	if d["kind"] != "ImageUpdater" {
		errf("kind %v, want ImageUpdater", d["kind"])
	}
	name, _ := dig(d, "metadata", "name").(string)
	checkSettings("ImageUpdater "+name, dig(d, "spec", "commonUpdateSettings"))
	refs, _ := dig(d, "spec", "applicationRefs").([]any)
	if len(refs) == 0 {
		errf("ImageUpdater %v sem applicationRefs", name)
	}
	for _, ref := range refs {
		np, _ := dig(ref, "namePattern").(string)
		appPath := ""
		if !exact.MatchString(np) {
			errf("ImageUpdater %v: namePattern %q nao e um nome exato de Application", name, np)
		} else {
			var vs []string
			appPath, vs = imageUpdaterTarget(np, apps, root)
			for _, v := range vs {
				errf("ImageUpdater %v: %s", name, v)
			}
		}
		out = append(out, imageUpdaterWriteBackViolations(fmt.Sprintf("ImageUpdater %v/%s", name, np), dig(d, "spec"), ref, appPath)...)
		if dig(ref, "useAnnotations") == true {
			errf("ImageUpdater %v/%s: useAnnotations e legado", name, np)
		}
		checkSettings(np, dig(ref, "commonUpdateSettings"))
		imgs, _ := dig(ref, "images").([]any)
		if len(imgs) == 0 {
			errf("ImageUpdater %v/%s sem images", name, np)
		}
		for _, img := range imgs {
			in, _ := dig(img, "imageName").(string)
			if !strings.HasPrefix(in, imageUpdaterImagePrefix) || len(in) == len(imageUpdaterImagePrefix) {
				errf("%s: imageName %q fora de %s", np, in, imageUpdaterImagePrefix)
			}
			if strings.HasSuffix(in, ":latest") {
				errf("%s: imagem %q em latest", np, in)
			}
			checkSettings(np+" "+in, dig(img, "commonUpdateSettings"))
		}
	}
	return out
}

// imageUpdaterDirViolations aplica as regras a tudo que o Argo CD (v3.6.6)
// carregaria do diretorio do image-updater-config. A Application nao declara
// spec.source.directory, entao:
//   - a discovery (util/app/discovery) troca a fonte para Helm se algum arquivo
//     terminar em Chart.yaml, e para Kustomize se houver kustomization.yaml,
//     kustomization.yml ou Kustomization; ai o render deixa de ser este
//     diretorio arquivo a arquivo (e pode puxar subdiretorios);
//   - como Directory, o repo-server le todo arquivo `^.*\.(yaml|yml|json|jsonnet)$`
//     (regex manifestFile, sensivel a caixa), nao so *.yaml (QA t_6f3bda82).
//
// Por isso e uma allowlist: o diretorio so tem README.md e CRs em .yaml, .yml
// ou .json na raiz. Jsonnet e recusado (gera o CR em runtime, o teste nao ve o
// resultado), subdiretorio e qualquer outro arquivo tambem.
func imageUpdaterDirViolations(t *testing.T, dir string, apps map[string]map[string]any, root string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	require.NoError(t, err)
	var out []string
	for _, e := range entries {
		n := e.Name()
		switch {
		case e.IsDir():
			out = append(out, fmt.Sprintf("%s: subdiretorio em image-updater-config; um CR por arquivo na raiz", n))
		case n == "README.md":
		case strings.HasSuffix(n, "Chart.yaml") || slices.Contains(kustomizationFiles, n):
			out = append(out, fmt.Sprintf("%s: troca a fonte de Directory para Helm/Kustomize e o teste deixa de ver o que e aplicado", n))
		case strings.HasSuffix(n, ".yaml") || strings.HasSuffix(n, ".yml") || strings.HasSuffix(n, ".json"):
			for _, d := range loadYAMLDocs(t, filepath.Join(dir, n)) {
				for _, v := range imageUpdaterCRViolations(d, apps, root) {
					out = append(out, n+": "+v)
				}
			}
		default:
			out = append(out, fmt.Sprintf("%s: so README.md e CRs .yaml/.yml/.json em image-updater-config (jsonnet nao)", n))
		}
	}
	return out
}

// Todo CR do diretorio segue as regras (vazio neste PR; trava o piloto e os
// seguintes).
func TestImageUpdaterCRsFollowDesignRules(t *testing.T) {
	t.Parallel()
	dir := filepath.Join(fortunaArgoDir(t), "manifests", "image-updater-config")
	for _, v := range imageUpdaterDirViolations(t, dir, imageUpdaterTargetApps(t), repoRoot(t)) {
		t.Error(v)
	}
}

// Regressao do QA t_6f3bda82: o mesmo CR invalido (longhorn + docker.io) tem
// de falhar em qualquer extensao que o Argo carrega, e nada que mude o tipo da
// fonte ou escape da leitura estatica pode passar.
func TestImageUpdaterDirScanCoversEveryArgoManifest(t *testing.T) {
	t.Parallel()
	apps := imageUpdaterTargetApps(t)
	root := repoRoot(t)
	invalidYAML := "apiVersion: " + imageUpdaterCRDGroup + "/v1alpha1\nkind: ImageUpdater\nmetadata:\n  name: mut\n  namespace: argocd\n" +
		"spec:\n  applicationRefs:\n    - namePattern: longhorn\n      images:\n        - alias: m\n          imageName: docker.io/longhornio/longhorn-manager\n"
	invalidJSON := `{"apiVersion":"` + imageUpdaterCRDGroup + `/v1alpha1","kind":"ImageUpdater","metadata":{"name":"mut","namespace":"argocd"},` +
		`"spec":{"applicationRefs":[{"namePattern":"longhorn","images":[{"alias":"m","imageName":"docker.io/longhornio/longhorn-manager"}]}]}}`
	validYAML := "apiVersion: " + imageUpdaterCRDGroup + "/v1alpha1\nkind: ImageUpdater\nmetadata:\n  name: bifrost\n  namespace: argocd\n" +
		"spec:\n  writeBackConfig:\n    method: " + imageUpdaterGitMethod + "\n    gitConfig:\n      branch: master\n      writeBackTarget: kustomization\n" +
		"  applicationRefs:\n    - namePattern: bifrost\n      images:\n        - alias: bifrost\n          imageName: ghcr.io/vinny1892/bifrost:edge\n" +
		"          commonUpdateSettings:\n            updateStrategy: digest\n            allowTags: regexp:^edge$\n            platforms: [linux/arm64]\n"

	scan := func(files map[string]string) []string {
		dir := t.TempDir()
		for name, content := range files {
			p := filepath.Join(dir, name)
			require.NoError(t, os.MkdirAll(filepath.Dir(p), 0o755))
			require.NoError(t, os.WriteFile(p, []byte(content), 0o644))
		}
		return imageUpdaterDirViolations(t, dir, apps, root)
	}

	// Controles: o diretorio real (so README.md) e um CR valido em cada
	// extensao passam; a regra nao recusa tudo.
	require.Empty(t, scan(map[string]string{"README.md": "# x\n"}))
	for _, name := range []string{"bifrost.yaml", "bifrost.yml"} {
		require.Empty(t, scan(map[string]string{name: validYAML}), "CR valido recusado em %s", name)
	}
	validJSON := `{"apiVersion":"` + imageUpdaterCRDGroup + `/v1alpha1","kind":"ImageUpdater","metadata":{"name":"bifrost","namespace":"argocd"},` +
		`"spec":{"writeBackConfig":{"method":"` + imageUpdaterGitMethod + `","gitConfig":{"branch":"master","writeBackTarget":"kustomization"}},` +
		`"applicationRefs":[{"namePattern":"bifrost","images":[{"alias":"bifrost","imageName":"ghcr.io/vinny1892/bifrost:edge",` +
		`"commonUpdateSettings":{"updateStrategy":"digest","allowTags":"regexp:^edge$","platforms":["linux/arm64"]}}]}]}}`
	require.Empty(t, scan(map[string]string{"bifrost.json": validJSON}), "CR valido recusado em .json")

	for _, tc := range []struct {
		name  string
		files map[string]string
		want  string
	}{
		{"CR invalido em .yaml", map[string]string{"mut.yaml": invalidYAML}, "mut.yaml: ImageUpdater mut: Application longhorn"},
		{"CR invalido em .yml", map[string]string{"mut.yml": invalidYAML}, "mut.yml: ImageUpdater mut: Application longhorn"},
		{"CR invalido em .json", map[string]string{"mut.json": invalidJSON}, "mut.json: ImageUpdater mut: Application longhorn"},
		{"imagem de terceiro em .yml", map[string]string{"mut.yml": invalidYAML}, "fora de ghcr.io/vinny1892/"},
		{"oculto .yml", map[string]string{".mut.yml": invalidYAML}, ".mut.yml: ImageUpdater mut"},
		{"jsonnet", map[string]string{"mut.jsonnet": "{}"}, "mut.jsonnet: so README.md"},
		{"kustomization.yaml", map[string]string{"kustomization.yaml": "resources: [sub/mut.yaml]\n", "sub/mut.yaml": invalidYAML}, "kustomization.yaml: troca a fonte"},
		{"kustomization.yml", map[string]string{"kustomization.yml": "resources: []\n"}, "kustomization.yml: troca a fonte"},
		{"Kustomization", map[string]string{"Kustomization": "resources: []\n"}, "Kustomization: troca a fonte"},
		{"Chart.yaml", map[string]string{"Chart.yaml": "apiVersion: v2\nname: x\nversion: 0.1.0\n"}, "Chart.yaml: troca a fonte"},
		{"sufixo Chart.yaml", map[string]string{"meuChart.yaml": "apiVersion: v2\nname: x\nversion: 0.1.0\n"}, "meuChart.yaml: troca a fonte"},
		{"subdiretorio", map[string]string{"sub/mut.yaml": invalidYAML}, "sub: subdiretorio"},
		{"extensao fora da allowlist", map[string]string{"mut.YAML": invalidYAML}, "mut.YAML: so README.md"},
	} {
		v := scan(tc.files)
		require.NotEmpty(t, v, "mutacao sobreviveu: %s", tc.name)
		require.Contains(t, strings.Join(v, "\n"), tc.want, "%s: motivo errado", tc.name)
	}
}

// As mutacoes que sobreviveram ao QA de #147 (namePattern de plataforma, nome
// inexistente, imagem de terceiro) morrem aqui para sempre, contra as
// Applications reais do repo. O caso valido usa uma Application sintetica
// com kustomization num diretorio temporario, para provar que a regra nao
// recusa tudo.
func TestImageUpdaterCRScopeRejectsPlatformTargets(t *testing.T) {
	t.Parallel()
	apps := imageUpdaterTargetApps(t)
	root := repoRoot(t)

	// Toda Application real fora de oci-workloads e invalida como alvo.
	var platform []string
	for name, app := range apps {
		if !imageUpdaterWorkloadProjects[dig(app, "spec", "project").(string)] {
			platform = append(platform, name)
		}
	}
	sort.Strings(platform)
	require.Subset(t, platform, []string{"argocd", "argocd-image-updater", "cert-manager", "image-updater-config", "longhorn", "traefik"})
	for _, name := range platform {
		require.NotEmpty(t, imageUpdaterTargetViolations(name, apps, root), "Application de plataforma %s aceita como alvo", name)
	}

	// Sandbox: os apps reais + workloads sinteticos num repo temporario.
	tmp := t.TempDir()
	mkApp := func(name, project string, src map[string]any, kustomization bool) {
		path := "apps-sinteticas/" + name
		require.NoError(t, os.MkdirAll(filepath.Join(tmp, path), 0o755))
		if kustomization {
			require.NoError(t, os.WriteFile(filepath.Join(tmp, path, "kustomization.yaml"), []byte("resources: []\n"), 0o644))
		}
		s := map[string]any{"repoURL": infraIacRepo, "targetRevision": "master", "path": path}
		for k, v := range src {
			s[k] = v
		}
		apps[name] = map[string]any{"kind": "Application", "metadata": map[string]any{"name": name},
			"spec": map[string]any{"project": project, "source": s}}
	}
	sandbox := map[string]map[string]any{}
	for k, v := range apps {
		sandbox[k] = v
	}
	apps = sandbox
	mkApp("piloto", "oci-workloads", nil, true)
	mkApp("sem-kustomization", "oci-workloads", nil, false)
	mkApp("workload-helm", "oci-workloads", map[string]any{"helm": map[string]any{"valueFiles": []any{"v.yaml"}}}, true)
	mkApp("workload-chart", "oci-workloads", map[string]any{"chart": "x"}, true)
	mkApp("workload-plataforma", "oci-storage", nil, true)

	cr := func(namePattern, imageName string) map[string]any {
		return map[string]any{
			"apiVersion": imageUpdaterCRDGroup + "/v1alpha1",
			"kind":       "ImageUpdater",
			"metadata":   map[string]any{"name": "x", "namespace": "argocd"},
			"spec": map[string]any{"writeBackConfig": map[string]any{
				"method":    imageUpdaterGitMethod,
				"gitConfig": map[string]any{"repository": "git@github.com:Vinny1892/infra-iac.git", "branch": "master", "writeBackTarget": "kustomization"},
			}, "applicationRefs": []any{map[string]any{
				"namePattern": namePattern,
				"images": []any{map[string]any{
					"alias":     "app",
					"imageName": imageName,
					"commonUpdateSettings": map[string]any{
						"updateStrategy": "digest", "allowTags": "regexp:^edge$", "platforms": []any{"linux/arm64"},
					},
				}},
			}}},
		}
	}
	ok := "ghcr.io/vinny1892/piloto:edge"
	require.Empty(t, imageUpdaterCRViolations(cr("piloto", ok), apps, tmp), "CR valido recusado")

	for _, tc := range []struct{ name, namePattern, imageName, want string }{
		{"longhorn (Helm, oci-storage)", "longhorn", "docker.io/longhornio/longhorn-manager", "oci-storage"},
		{"argocd (Helm, oci-argocd)", "argocd", ok, "oci-argocd"},
		{"cert-manager", "cert-manager", ok, "fora da allowlist"},
		{"o proprio Updater", "argocd-image-updater", ok, "fora da allowlist"},
		{"root k3s-oci-apps", "k3s-oci-apps", ok, "nao existe"},
		{"nome inexistente", "nao-existe", ok, "nao existe"},
		{"glob", "pil*", ok, "nome exato"},
		{"vazio", "", ok, "nome exato"},
		{"workload sem kustomization", "sem-kustomization", ok, "sem kustomization"},
		{"workload Helm", "workload-helm", ok, "spec.source.helm"},
		{"workload chart", "workload-chart", ok, "spec.source.chart"},
		{"project de plataforma", "workload-plataforma", ok, "oci-storage"},
		{"imagem docker.io", "piloto", "docker.io/library/nginx", "fora de ghcr.io/vinny1892/"},
		{"imagem de outro dono no ghcr", "piloto", "ghcr.io/argoproj/argocd", "fora de ghcr.io/vinny1892/"},
		{"prefixo maiusculo", "piloto", "ghcr.io/Vinny1892/piloto", "fora de ghcr.io/vinny1892/"},
		{"imagem vazia", "piloto", "", "fora de ghcr.io/vinny1892/"},
	} {
		v := imageUpdaterCRViolations(cr(tc.namePattern, tc.imageName), apps, tmp)
		require.NotEmpty(t, v, "mutacao sobreviveu: %s", tc.name)
		require.Contains(t, strings.Join(v, "\n"), tc.want, "%s: motivo errado", tc.name)
	}

	noImages := cr("piloto", ok)
	delete(dig(noImages, "spec", "applicationRefs", 0).(map[string]any), "images")
	require.NotEmpty(t, imageUpdaterCRViolations(noImages, apps, tmp), "CR sem images aceito")

	// Write-back git (decisao do Leo em t_1c7345c3: commit no master com a
	// deploy key, que tem bypass do ruleset). So pode escrever no
	// kustomization da propria app.
	pilotoPath := "apps-sinteticas/piloto"
	gitCR := func(level string, wb map[string]any) map[string]any {
		c := cr("piloto", ok)
		delete(c["spec"].(map[string]any), "writeBackConfig") // so o write-back do caso
		if level == "spec" {
			c["spec"].(map[string]any)["writeBackConfig"] = wb
		} else {
			dig(c, "spec", "applicationRefs", 0).(map[string]any)["writeBackConfig"] = wb
		}
		return c
	}
	git := func(method, repo, branch, target string) map[string]any {
		g := map[string]any{"branch": branch}
		if repo != "" {
			g["repository"] = repo
		}
		if target != "" {
			g["writeBackTarget"] = target
		}
		return map[string]any{"method": method, "gitConfig": g}
	}
	ssh := "git@github.com:Vinny1892/infra-iac.git"
	m := imageUpdaterGitMethod
	withPR := func(wb map[string]any) map[string]any {
		wb["gitConfig"].(map[string]any)["pullRequest"] = map[string]any{"github": map[string]any{}}
		return wb
	}
	for _, tc := range []struct {
		name, level string
		wb          map[string]any
	}{
		{"kustomization no spec", "spec", git(m, "", "master", "kustomization")},
		{"kustomization no ref", "ref", git(m, ssh, "master", "kustomization")},
		{"kustomization:. ", "ref", git(m, infraIacRepo, "master", "kustomization:.")},
		{"kustomization absoluto no proprio path", "ref", git(m, "", "master", "kustomization:/"+pilotoPath)},
		{"alvo default (.argocd-source no path da app)", "ref", git(m, "", "master", "")},
	} {
		require.Empty(t, imageUpdaterCRViolations(gitCR(tc.level, tc.wb), apps, tmp), "write-back valido recusado: %s", tc.name)
	}
	longhornValues := "oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/values"
	for _, tc := range []struct {
		name, level, want string
		wb                map[string]any
	}{
		{"kustomization:.. (sobe de diretorio)", "ref", "fora de " + pilotoPath, git(m, "", "master", "kustomization:..")},
		{"kustomization de outra app", "ref", "fora de " + pilotoPath, git(m, "", "master", "kustomization:../sem-kustomization")},
		{"kustomization absoluto de plataforma", "spec", "fora de " + pilotoPath, git(m, "", "master", "kustomization:/oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/argocd")},
		{"helmvalues", "ref", "so o kustomization", git(m, "", "master", "helmvalues:/"+longhornValues+"/longhorn.yaml")},
		{"arquivo arbitrario", "ref", "so o kustomization", git(m, "", "master", "/"+longhornValues+"/argocd.yaml")},
		{"prefixo kustomization sem dois-pontos", "ref", "so o kustomization", git(m, "", "master", "kustomizationx")},
		{"outro repo", "ref", "fora do infra-iac", git(m, "https://github.com/Vinny1892/bifrost.git", "master", "kustomization")},
		{"outro branch", "ref", "want master", git(m, "", "main", "kustomization")},
		{"branch base:write", "ref", "want master", git(m, "", "master:image-updater", "kustomization")},
		{"sem branch", "spec", "want master", git(m, "", "", "kustomization")},
		{"secret fora de argocd", "ref", "so git:secret:argocd/<secret>", git("git:secret:kube-system/x", "", "master", "kustomization")},
		{"secret de nome vazio", "ref", "so git:secret:argocd/<secret>", git("git:secret:argocd/", "", "master", "kustomization")},
		{"secret com barra extra", "ref", "so git:secret:argocd/<secret>", git("git:secret:argocd/a/b", "", "master", "kustomization")},
		{"secret maiusculo", "spec", "so git:secret:argocd/<secret>", git("git:secret:argocd/Deploy-Key", "", "master", "kustomization")},
		{"secret com hifen na ponta", "ref", "so git:secret:argocd/<secret>", git("git:secret:argocd/deploy-", "", "master", "kustomization")},
		{"secret longo demais", "ref", "so git:secret:argocd/<secret>", git("git:secret:argocd/"+strings.Repeat("a", 254), "", "master", "kustomization")},
		// Role do Updater (t_62ff2b2d): so o Secret git por nome, Application so leitura.
		{"secret valido fora do resourceNames", "ref", "unico Secret git no resourceNames", git("git:secret:argocd/argocd-secret", ssh, "master", "kustomization")},
		{"secret com ponto fora do resourceNames", "ref", "unico Secret git no resourceNames", git("git:secret:argocd/deploy.key-1", ssh, "master", "kustomization")},
		{"git (repocreds implicito)", "spec", "so git:secret:argocd/<secret>", git("git", "", "master", "kustomization")},
		{"git:repocreds", "ref", "so git:secret:argocd/<secret>", git("git:repocreds", "", "master", "")},
		{"argocd explicito", "ref", "a Role do Updater so le", map[string]any{"method": "argocd"}},
		{"method vazio (default argocd)", "ref", "a Role do Updater so le", map[string]any{"method": ""}},
		{"pullRequest no ref", "ref", "gitConfig.pullRequest", withPR(git(m, "", "master", "kustomization"))},
		{"pullRequest no spec", "spec", "gitConfig.pullRequest", withPR(git(m, ssh, "master", "kustomization"))},
		{"gitConfig sem method git", "ref", "gitConfig sem method git", map[string]any{"method": "argocd", "gitConfig": map[string]any{"branch": "main"}}},
	} {
		v := imageUpdaterCRViolations(gitCR(tc.level, tc.wb), apps, tmp)
		require.NotEmpty(t, v, "mutacao de write-back sobreviveu: %s", tc.name)
		require.Contains(t, strings.Join(v, "\n"), tc.want, "%s: motivo errado", tc.name)
	}
	// CR sem writeBackConfig nenhum cai no default argocd: recusado.
	noWB := cr("piloto", ok)
	delete(noWB["spec"].(map[string]any), "writeBackConfig")
	require.Contains(t, strings.Join(imageUpdaterCRViolations(noWB, apps, tmp), "\n"), "a Role do Updater so le")
	// O ref sobrepoe o spec campo a campo: spec ruim + ref bom e valido,
	// spec bom + ref ruim nao.
	mixed := gitCR("spec", git(m, "", "main", "kustomization"))
	dig(mixed, "spec", "applicationRefs", 0).(map[string]any)["writeBackConfig"] = map[string]any{"gitConfig": map[string]any{"branch": "master"}}
	require.Empty(t, imageUpdaterCRViolations(mixed, apps, tmp))
	// O ref que volta para argocd vence o spec git: recusado.
	mixed = gitCR("spec", git(m, "", "master", "kustomization"))
	dig(mixed, "spec", "applicationRefs", 0).(map[string]any)["writeBackConfig"] = map[string]any{"method": "argocd"}
	require.Contains(t, strings.Join(imageUpdaterCRViolations(mixed, apps, tmp), "\n"), "a Role do Updater so le")
	mixed = gitCR("spec", git(m, "", "master", "kustomization"))
	dig(mixed, "spec", "applicationRefs", 0).(map[string]any)["writeBackConfig"] = map[string]any{"gitConfig": map[string]any{"writeBackTarget": "kustomization:/"}}
	require.NotEmpty(t, imageUpdaterCRViolations(mixed, apps, tmp))
}

// O piloto real (bifrost, Kustomize desde o #146) cabe nas regras: prova que a
// trava nao bloqueia o caminho aprovado pelo Leo (write-back git no
// kustomization do bifrost, no master).
func TestImageUpdaterCRScopeAcceptsBifrostPilot(t *testing.T) {
	t.Parallel()
	apps := imageUpdaterTargetApps(t)
	pilot := map[string]any{
		"kind":     "ImageUpdater",
		"metadata": map[string]any{"name": "bifrost", "namespace": "argocd"},
		"spec": map[string]any{
			"writeBackConfig": map[string]any{
				"method":    "git:secret:argocd/" + imageUpdaterGitSecret,
				"gitConfig": map[string]any{"repository": "git@github.com:Vinny1892/infra-iac.git", "branch": "master", "writeBackTarget": "kustomization"},
			},
			"applicationRefs": []any{map[string]any{
				"namePattern": "bifrost",
				"images": []any{map[string]any{
					"alias": "bifrost", "imageName": "ghcr.io/vinny1892/bifrost:edge",
					"commonUpdateSettings": map[string]any{"updateStrategy": "digest", "allowTags": "regexp:^edge$", "platforms": []any{"linux/arm64"}},
				}},
			}},
		},
	}
	require.Empty(t, imageUpdaterCRViolations(pilot, apps, repoRoot(t)))
}

// Com createClusterRoles=false o Updater so tem Role em argocd. Qualquer
// watch.namespaces (o chart vira a chave plana do configmap
// `argocd-image-updater-config` em env do controller) faz ele listar CRs e
// Applications fora de argocd sem permissao: crashloop. Mutacao 21 do QA.
func TestImageUpdaterWatchesOnlyItsNamespace(t *testing.T) {
	t.Parallel()
	values := imageUpdaterValues(t)
	raw, err := yaml.Marshal(values)
	require.NoError(t, err)
	require.NotRegexp(t, `(?i)watch[._-]?namespaces|WATCH_NAMESPACES`, string(raw),
		"watch.namespaces exige ClusterRole; com createClusterRoles=false o controller entra em crashloop")
	require.Equal(t, false, dig(values, "createClusterRoles"))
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
	// ghcr (leitura) + git (write-back, t_2e5798aa; coberto em
	// image_updater_git_test.go) + Role/RoleBinding proprios (t_62ff2b2d;
	// coberto em image_updater_rbac_test.go).
	var kinds []string
	for _, d := range docs {
		kinds = append(kinds, fmt.Sprint(d["kind"]))
	}
	require.ElementsMatch(t, []string{"ExternalSecret", "ExternalSecret", "Role", "RoleBinding"}, kinds,
		"so os ExternalSecrets do ghcr e do write-back git e a Role/RoleBinding do Updater")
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
