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

// imageUpdaterRoleAllowlist e a Role principal inteira, regra a regra, no
// formato de rbacRuleKeys (apiGroup|resource|verbo|resourceNames). Escrita a
// mao de proposito: ler do rbac.yaml tornaria o teste tautologico. Qualquer
// regra, verbo, recurso ou resourceName a mais (ou a menos) e FAIL; mudar a
// Role exige mudar esta lista no mesmo PR, com a linha do codigo da v1.4.1 que
// justifica (t_0c70d17d). Fonte de cada regra: comentario do rbac.yaml.
var imageUpdaterRoleAllowlist = []string{
	"|secrets|get|" + imageUpdaterGitSecret + "," + imageUpdaterGhcrSecret,
	"|events|create|",
	"argocd-image-updater.argoproj.io|imageupdaters|get|",
	"argocd-image-updater.argoproj.io|imageupdaters|list|",
	"argocd-image-updater.argoproj.io|imageupdaters|watch|",
	"argocd-image-updater.argoproj.io|imageupdaters|update|",
	"argocd-image-updater.argoproj.io|imageupdaters/finalizers|update|",
	"argocd-image-updater.argoproj.io|imageupdaters/status|get|",
	"argocd-image-updater.argoproj.io|imageupdaters/status|update|",
	"argoproj.io|applications|get|",
	"argoproj.io|applications|list|",
	"argoproj.io|applications|watch|",
}

// Campos que uma regra de Role pode ter. nonResourceURLs (ou campo novo do
// RBAC) nao existe numa Role valida e fica fora do cruzamento abaixo.
var rbacRuleFields = []string{"apiGroups", "resources", "verbs", "resourceNames"}

// rbacRuleKeys expande uma regra no produto apiGroup x resource x verbo, com
// resourceNames ordenados e juntados: duas regras equivalentes escritas de
// jeitos diferentes viram as mesmas chaves.
func rbacRuleKeys(r any) []string {
	names := slices.Clone(rbacStrList(dig(r, "resourceNames")))
	sort.Strings(names)
	var out []string
	for _, g := range rbacStrList(dig(r, "apiGroups")) {
		for _, res := range rbacStrList(dig(r, "resources")) {
			for _, v := range rbacStrList(dig(r, "verbs")) {
				out = append(out, strings.Join([]string{g, res, v, strings.Join(names, ",")}, "|"))
			}
		}
	}
	return out
}

// rbacEscalation devolve por que uma regra permite escalar para fora do que a
// Role declara (vale para toda Role do render, inclusive a de leader-election
// do chart): escrever RBAC, bind/escalate/impersonate, pedir token de outro SA
// ou entrar em pods do Argo.
func rbacEscalation(groups, resources, verbs []string) string {
	for _, v := range verbs {
		if slices.Contains([]string{"bind", "escalate", "impersonate"}, v) {
			return fmt.Sprintf("verbo %q concede permissao que a Role nao tem", v)
		}
	}
	for _, g := range groups {
		for _, res := range resources {
			switch {
			case g == "rbac.authorization.k8s.io" && slices.Contains([]string{"roles", "rolebindings", "clusterroles", "clusterrolebindings"}, res):
				return fmt.Sprintf("RBAC em %s permite auto-escalar", res)
			case g == "" && res == "serviceaccounts/token":
				return "serviceaccounts/token da token de argocd-server/application-controller"
			case g == "" && slices.Contains([]string{"pods/exec", "pods/attach", "pods/portforward", "pods/proxy", "serviceaccounts"}, res):
				return fmt.Sprintf("%s entra nos pods/SAs do Argo", res)
			}
		}
	}
	return ""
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
		var keys []string
		for i, r := range rules {
			where := fmt.Sprintf("Role %s regra %d", name, i)
			groups, resources, verbs := rbacStrList(dig(r, "apiGroups")), rbacStrList(dig(r, "resources")), rbacStrList(dig(r, "verbs"))
			names := rbacStrList(dig(r, "resourceNames"))
			keys = append(keys, rbacRuleKeys(r)...)
			if why := rbacEscalation(groups, resources, verbs); why != "" {
				errf("%s: escalada %q/%q/%q: %s", where, groups, resources, verbs, why)
			}
			if m, ok := r.(map[string]any); ok {
				for k := range m {
					if !slices.Contains(rbacRuleFields, k) {
						errf("%s: campo %q fora de %v", where, k, rbacRuleFields)
					}
				}
			}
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
		if name == imageUpdaterSA {
			// Allowlist exata: proibicoes acima explicam o porque, esta pega o
			// que ninguem pensou em proibir (t_0c70d17d: token, exec, bind).
			for _, k := range keys {
				if !slices.Contains(imageUpdaterRoleAllowlist, k) {
					errf("Role %s: %q fora da allowlist exata (apiGroup|resource|verbo|resourceNames)", name, k)
				}
			}
			for _, k := range imageUpdaterRoleAllowlist {
				if !slices.Contains(keys, k) {
					errf("Role %s: falta %q da allowlist; sem ela o Updater quebra com forbidden", name, k)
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
	withRulesOn := func(roleName string, extra ...map[string]any) []map[string]any {
		raw, err := yaml.Marshal(docs)
		require.NoError(t, err)
		var cp []map[string]any
		require.NoError(t, yaml.Unmarshal(raw, &cp))
		found := false
		for _, d := range cp {
			if d["kind"] == "Role" && dig(d, "metadata", "name") == roleName {
				found = true
				rules := d["rules"].([]any)
				for _, e := range extra {
					rules = append(rules, e)
				}
				d["rules"] = rules
			}
		}
		require.True(t, found, "Role %s ausente do render", roleName)
		return cp
	}
	withRules := func(extra ...map[string]any) []map[string]any { return withRulesOn(imageUpdaterSA, extra...) }
	rule := func(groups, resources, verbs, names []any) map[string]any {
		r := map[string]any{"apiGroups": groups, "resources": resources, "verbs": verbs}
		if names != nil {
			r["resourceNames"] = names
		}
		return r
	}
	// Troca os verbos da regra principal que cobre resource.
	withVerbs := func(resource string, verbs ...any) []map[string]any {
		cp := withRules()
		hit := 0
		for _, d := range cp {
			if d["kind"] == "Role" && dig(d, "metadata", "name") == imageUpdaterSA {
				for _, r := range d["rules"].([]any) {
					if slices.Equal(rbacStrList(dig(r, "resources")), []string{resource}) {
						r.(map[string]any)["verbs"] = verbs
						hit++
					}
				}
			}
		}
		require.Equal(t, 1, hit, "regra de %s na Role principal", resource)
		return cp
	}
	const leaderRole = "argocd-image-updater-leader-election-role"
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
		// t_0c70d17d: sobreviventes do re-QA t_e243072f (X3-X5) + allowlist exata.
		{"X3 token de outro SA", withRules(rule([]any{""}, []any{"serviceaccounts/token"}, []any{"create"}, nil)), "serviceaccounts/token da token"},
		{"X4 exec nos pods do Argo", withRules(rule([]any{""}, []any{"pods/exec"}, []any{"create"}, nil)), "pods/exec entra"},
		{"X5 escrita em roles/rolebindings", withRules(rule([]any{"rbac.authorization.k8s.io"}, []any{"roles", "rolebindings"}, []any{"create", "update", "bind", "escalate"}, nil)), "escalada"},
		{"X5b roles sem bind/escalate", withRules(rule([]any{"rbac.authorization.k8s.io"}, []any{"rolebindings"}, []any{"create"}, nil)), "RBAC em rolebindings permite auto-escalar"},
		{"X5c impersonate", withRules(rule([]any{""}, []any{"serviceaccounts"}, []any{"impersonate"}, nil)), `verbo "impersonate"`},
		{"leitura appprojects (fora da allowlist)", withRules(rule([]any{"argoproj.io"}, []any{"appprojects"}, []any{"get"}, nil)), "fora da allowlist exata"},
		{"verbo extra em regra existente", withVerbs("imageupdaters", "get", "list", "watch", "update", "delete"), `imageupdaters|delete|" fora da allowlist`},
		{"verbo a menos", withVerbs("imageupdaters", "get", "list", "update"), `falta "argocd-image-updater.argoproj.io|imageupdaters|watch|"`},
		{"nonResourceURLs", withRules(map[string]any{"nonResourceURLs": []any{"/metrics"}, "verbs": []any{"get"}}), `campo "nonResourceURLs"`},
		{"leader-election com rolebindings", withRulesOn(leaderRole, rule([]any{"rbac.authorization.k8s.io"}, []any{"rolebindings"}, []any{"create"}, nil)), "Role " + leaderRole + " regra"},
		{"leader-election com pods/exec", withRulesOn(leaderRole, rule([]any{""}, []any{"pods/exec"}, []any{"create"}, nil)), "pods/exec entra"},
		{"leader-election com token", withRulesOn(leaderRole, rule([]any{""}, []any{"serviceaccounts/token"}, []any{"create"}, nil)), "serviceaccounts/token da token"},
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
