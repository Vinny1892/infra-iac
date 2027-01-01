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
	"slices"
	"sort"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"
)

// RBAC do Argo CD Image Updater (t_62ff2b2d, QA t_34d6bc8a reprovado). A Role
// do chart 1.5.4 dava get/list/watch em todos os secrets de argocd
// (argocd-secret forja JWT do Argo) e patch/update em todas as Applications
// (Troia t_52ff7cea: patch no root k3s-oci-apps = cluster-admin persistente).
// Agora rbac.enabled=false e a Role propria vive em
// manifests/argocd-image-updater/rbac.yaml.

// Os unicos Secrets que o Updater pode ler: pullsecret do registries.conf e a
// deploy key do write-back git.
var imageUpdaterAllowedSecrets = []string{imageUpdaterGhcrSecret, imageUpdaterGitSecret}

const imageUpdaterSA = "argocd-image-updater"

// imageUpdaterRBACDocs devolve tudo que a Application argocd-image-updater
// aplica: o render do chart com os values reais + os manifests proprios.
func imageUpdaterRBACDocs(t *testing.T) []map[string]any {
	t.Helper()
	helm, err := exec.LookPath("helm")
	require.NoError(t, err, "helm ausente no PATH; instale pelo mise.toml")
	controller, _ := imageUpdaterApps(t)
	dir := t.TempDir()
	chart := dig(controller, "spec", "sources", 0)
	require.Equal(t, imageUpdaterChartVersion, dig(chart, "targetRevision"))
	cmd := exec.Command(helm, "template", dig(chart, "helm", "releaseName").(string), "argocd-image-updater",
		"--repo", "https://argoproj.github.io/argo-helm", "--version", imageUpdaterChartVersion,
		"--namespace", "argocd",
		"--values", filepath.Join(fortunaArgoDir(t), "values", "argocd-image-updater.yaml"))
	cmd.Env = append(os.Environ(),
		"HELM_CACHE_HOME="+filepath.Join(dir, "cache"),
		"HELM_CONFIG_HOME="+filepath.Join(dir, "config"),
		"HELM_DATA_HOME="+filepath.Join(dir, "data"))
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	require.NoError(t, err, "helm template: %s", stderr.String())

	var docs []map[string]any
	dec := yaml.NewDecoder(bytes.NewReader(out))
	for {
		var doc map[string]any
		if err := dec.Decode(&doc); errors.Is(err, io.EOF) {
			break
		} else {
			require.NoError(t, err)
		}
		if doc != nil {
			doc["_source"] = "chart"
			docs = append(docs, doc)
		}
	}
	paths, err := filepath.Glob(filepath.Join(fortunaArgoDir(t), "manifests", "argocd-image-updater", "*"))
	require.NoError(t, err)
	for _, d := range loadYAMLDocs(t, paths...) {
		d["_source"] = "manifests"
		docs = append(docs, d)
	}
	return docs
}

func rbacStrList(v any) []string {
	items, _ := v.([]any)
	out := make([]string, 0, len(items))
	for _, i := range items {
		out = append(out, fmt.Sprint(i))
	}
	return out
}

// imageUpdaterRBACViolations aplica as regras a Roles/Bindings renderizados.
// Separado do teste para as mutacoes exercitarem a mesma funcao.
func imageUpdaterRBACViolations(docs []map[string]any) []string {
	var out []string
	errf := func(format string, a ...any) { out = append(out, fmt.Sprintf(format, a...)) }
	grantedSecrets := map[string]bool{}
	var mainRoles, mainBindings int
	for _, d := range docs {
		kind, _ := d["kind"].(string)
		name, _ := dig(d, "metadata", "name").(string)
		src, _ := d["_source"].(string)
		switch kind {
		case "ClusterRole", "ClusterRoleBinding":
			errf("%s %s (%s): o Updater so tem RBAC em argocd", kind, name, src)
			continue
		case "RoleBinding":
			if dig(d, "roleRef", "name") == imageUpdaterSA {
				mainBindings++
				if src != "manifests" {
					errf("RoleBinding %s vem do %s; a do chart tem de estar desligada (rbac.enabled=false)", name, src)
				}
				subs, _ := dig(d, "subjects").([]any)
				if len(subs) != 1 || dig(subs[0], "kind") != "ServiceAccount" || dig(subs[0], "name") != imageUpdaterSA || dig(subs[0], "namespace") != "argocd" {
					errf("RoleBinding %s: subjects %v, want so SA argocd/%s", name, subs, imageUpdaterSA)
				}
			}
			continue
		case "Role":
		default:
			continue
		}
		if ns := dig(d, "metadata", "namespace"); ns != "argocd" {
			errf("Role %s em %v, want argocd", name, ns)
		}
		if name == imageUpdaterSA {
			mainRoles++
			if src != "manifests" {
				errf("Role %s vem do %s; a do chart tem de estar desligada (rbac.enabled=false)", name, src)
			}
		}
		rules, _ := dig(d, "rules").([]any)
		for i, r := range rules {
			where := fmt.Sprintf("Role %s regra %d", name, i)
			groups, resources, verbs := rbacStrList(dig(r, "apiGroups")), rbacStrList(dig(r, "resources")), rbacStrList(dig(r, "verbs"))
			names := rbacStrList(dig(r, "resourceNames"))
			if slices.Contains(groups, "*") || slices.Contains(resources, "*") || slices.Contains(verbs, "*") {
				errf("%s: curinga em %v/%v/%v", where, groups, resources, verbs)
			}
			core := slices.Contains(groups, "") || slices.Contains(groups, "*")
			if core && (slices.Contains(resources, "secrets") || slices.Contains(resources, "*")) {
				if len(names) == 0 {
					errf("%s: secrets sem resourceNames alcanca argocd-secret, repo creds e notifications", where)
				}
				for _, v := range verbs {
					if v != "get" {
						errf("%s: verbo %q em secrets; so get (list/watch ignoram resourceNames e vazam todos)", where, v)
					}
				}
				for _, n := range names {
					if !slices.Contains(imageUpdaterAllowedSecrets, n) {
						errf("%s: Secret %q fora de %v", where, n, imageUpdaterAllowedSecrets)
					}
					grantedSecrets[n] = true
				}
				if len(resources) != 1 {
					errf("%s: secrets divide regra com %v; resourceNames valeria para eles tambem", where, resources)
				}
			}
			if core && slices.Contains(resources, "configmaps") && name == imageUpdaterSA {
				errf("%s: configmaps; a v1.4.1 nao le ConfigMap pela API (registries.conf e volume)", where)
			}
			if slices.Contains(groups, "argoproj.io") {
				for _, res := range resources {
					for _, v := range verbs {
						if !slices.Contains([]string{"get", "list", "watch"}, v) {
							errf("%s: %s em %s; write-back git so le Applications (patch no root k3s-oci-apps = cluster-admin)", where, v, res)
						}
					}
				}
			}
		}
	}
	if mainRoles != 1 {
		errf("Role %s aparece %d vezes, want 1 (manifests)", imageUpdaterSA, mainRoles)
	}
	if mainBindings != 1 {
		errf("RoleBinding para a Role %s aparece %d vezes, want 1", imageUpdaterSA, mainBindings)
	}
	var granted []string
	for n := range grantedSecrets {
		granted = append(granted, n)
	}
	sort.Strings(granted)
	want := slices.Clone(imageUpdaterAllowedSecrets)
	sort.Strings(want)
	if !slices.Equal(granted, want) {
		errf("Secrets legiveis %v, want %v (sem eles o Updater quebra com forbidden)", granted, want)
	}
	return out
}

func TestImageUpdaterRBACSecretsOnlyByName(t *testing.T) {
	t.Parallel()
	require.Equal(t, false, dig(imageUpdaterValues(t), "rbac", "enabled"),
		"a Role do chart 1.5.4 e fixa (get/list/watch em todos os secrets); use a de manifests/")
	docs := imageUpdaterRBACDocs(t)
	require.Empty(t, imageUpdaterRBACViolations(docs))

	// Mutacoes: cada uma tem de ser pega pela mesma funcao.
	role := func() map[string]any {
		for _, d := range docs {
			if d["kind"] == "Role" && dig(d, "metadata", "name") == imageUpdaterSA {
				return d
			}
		}
		t.Fatal("Role argocd-image-updater ausente")
		return nil
	}
	withRules := func(extra ...map[string]any) []map[string]any {
		raw, err := yaml.Marshal(docs)
		require.NoError(t, err)
		var cp []map[string]any
		require.NoError(t, yaml.Unmarshal(raw, &cp))
		for _, d := range cp {
			if d["kind"] == "Role" && dig(d, "metadata", "name") == imageUpdaterSA {
				rules := d["rules"].([]any)
				for _, e := range extra {
					rules = append(rules, e)
				}
				d["rules"] = rules
			}
		}
		return cp
	}
	rule := func(groups, resources, verbs, names []any) map[string]any {
		r := map[string]any{"apiGroups": groups, "resources": resources, "verbs": verbs}
		if names != nil {
			r["resourceNames"] = names
		}
		return r
	}
	require.NotNil(t, role())
	for _, tc := range []struct {
		name string
		docs []map[string]any
		want string
	}{
		{"Role do chart (secrets sem nome)", withRules(rule([]any{""}, []any{"secrets", "configmaps"}, []any{"get", "list", "watch"}, nil)), "secrets sem resourceNames"},
		{"list com resourceNames", withRules(rule([]any{""}, []any{"secrets"}, []any{"get", "list"}, []any{imageUpdaterGhcrSecret})), `verbo "list"`},
		{"watch com resourceNames", withRules(rule([]any{""}, []any{"secrets"}, []any{"watch"}, []any{imageUpdaterGitSecret})), `verbo "watch"`},
		{"argocd-secret por nome", withRules(rule([]any{""}, []any{"secrets"}, []any{"get"}, []any{"argocd-secret"})), `"argocd-secret" fora`},
		{"curinga de recurso", withRules(rule([]any{""}, []any{"*"}, []any{"get"}, nil)), "curinga"},
		{"configmaps", withRules(rule([]any{""}, []any{"configmaps"}, []any{"get"}, nil)), "configmaps"},
		{"patch em applications", withRules(rule([]any{"argoproj.io"}, []any{"applications"}, []any{"patch"}, nil)), "patch em applications"},
		{"update no root", withRules(rule([]any{"argoproj.io"}, []any{"applications"}, []any{"update"}, []any{"k3s-oci-apps"})), "update em applications"},
		{"appprojects", withRules(rule([]any{"argoproj.io"}, []any{"appprojects"}, []any{"create"}, nil)), "create em appprojects"},
		{"chart com rbac.enabled", append(withRules(), map[string]any{"kind": "Role", "_source": "chart",
			"metadata": map[string]any{"name": imageUpdaterSA, "namespace": "argocd"}, "rules": []any{}}), "aparece 2 vezes"},
		{"ClusterRole", append(withRules(), map[string]any{"kind": "ClusterRole", "_source": "chart",
			"metadata": map[string]any{"name": imageUpdaterSA}}), "so tem RBAC em argocd"},
	} {
		v := imageUpdaterRBACViolations(tc.docs)
		require.NotEmpty(t, v, "mutacao sobreviveu: %s", tc.name)
		require.Contains(t, strings.Join(v, "\n"), tc.want, "%s: motivo errado", tc.name)
	}
	// Sem o Secret git no resourceNames o write-back quebra: tambem e erro.
	cp := withRules()
	for _, d := range cp {
		if d["kind"] == "Role" && dig(d, "metadata", "name") == imageUpdaterSA {
			for _, r := range d["rules"].([]any) {
				if slices.Contains(rbacStrList(dig(r, "resources")), "secrets") {
					r.(map[string]any)["resourceNames"] = []any{imageUpdaterGhcrSecret}
				}
			}
		}
	}
	require.Contains(t, strings.Join(imageUpdaterRBACViolations(cp), "\n"), "Secrets legiveis")
}

// Toda credencial que a config referencia tem de estar no resourceNames, senao
// o Updater so descobre em runtime (forbidden no log).
func TestImageUpdaterReferencedSecretsAreGranted(t *testing.T) {
	t.Parallel()
	var refs []string
	regs, _ := dig(imageUpdaterValues(t), "config", "registries").([]any)
	require.NotEmpty(t, regs)
	for _, r := range regs {
		cred, _ := dig(r, "credentials").(string)
		name, ok := strings.CutPrefix(cred, "pullsecret:argocd/")
		require.True(t, ok, "registries.conf: credentials %q; so pullsecret:argocd/<nome>", cred)
		refs = append(refs, name)
	}
	dir := filepath.Join(fortunaArgoDir(t), "manifests", "image-updater-config")
	var paths []string
	for _, ext := range []string{"*.yaml", "*.yml", "*.json"} {
		p, err := filepath.Glob(filepath.Join(dir, ext))
		require.NoError(t, err)
		paths = append(paths, p...)
	}
	require.NotEmpty(t, paths)
	for _, d := range loadYAMLDocs(t, paths...) {
		wbs := []any{dig(d, "spec", "writeBackConfig")}
		for _, ref := range dig(d, "spec", "applicationRefs").([]any) {
			wbs = append(wbs, dig(ref, "writeBackConfig"))
		}
		for _, wb := range wbs {
			if m, _ := dig(wb, "method").(string); strings.HasPrefix(m, "git:secret:argocd/") {
				refs = append(refs, strings.TrimPrefix(m, "git:secret:argocd/"))
			}
		}
	}
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "argocd-image-updater", "rbac.yaml"))
	var granted []string
	for _, d := range docs {
		if d["kind"] != "Role" {
			continue
		}
		for _, r := range dig(d, "rules").([]any) {
			if slices.Contains(rbacStrList(dig(r, "resources")), "secrets") {
				granted = append(granted, rbacStrList(dig(r, "resourceNames"))...)
			}
		}
	}
	for _, r := range refs {
		require.Contains(t, granted, r, "Secret %s referenciado pela config e fora do resourceNames da Role", r)
	}
}
