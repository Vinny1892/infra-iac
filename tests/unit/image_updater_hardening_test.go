//go:build unit

package unit

import (
	"fmt"
	"path/filepath"
	"regexp"
	"sort"
	"testing"

	"github.com/stretchr/testify/require"
)

// Hardening do Image Updater pos-pentest (t_52ff7cea -> t_49987ae2).
// Root sem ignoreDifferences (M1), egress do controller (A1) e a trava de
// escopo dos CRs na admissao (B1).

// imageOverrideEscapes lista o que, no root k3s-oci-apps, deixaria um campo de
// Application/AppProject divergir do Git sem o selfHeal desfazer. O root so
// aplica Application e AppProject (project oci-bootstrap), entao qualquer
// ignoreDifferences nele e um override fora do Git. RespectIgnoreDifferences
// so faz sentido junto de um ignoreDifferences.
func imageOverrideEscapes(root map[string]any) []string {
	var out []string
	diffs, _ := dig(root, "spec", "ignoreDifferences").([]any)
	for _, d := range diffs {
		out = append(out, fmt.Sprintf("ignoreDifferences %v/%v (name=%v): %v %v %v",
			dig(d, "group"), dig(d, "kind"), dig(d, "name"),
			dig(d, "jsonPointers"), dig(d, "jqPathExpressions"), dig(d, "managedFieldsManagers")))
	}
	opts, _ := dig(root, "spec", "syncPolicy", "syncOptions").([]any)
	if containsAny(opts, "RespectIgnoreDifferences=true") {
		out = append(out, "syncOptions RespectIgnoreDifferences=true")
	}
	return out
}

// Ranges IPv4 do GitHub (api.github.com/meta, chaves git/packages/web,
// conferidos em 01/01/2027) que cobrem github.com:22, ghcr.io:443 e
// pkg-containers.githubusercontent.com:443. Trocar aqui exige conferir o meta.
var imageUpdaterGitHubCIDRs = []string{"140.82.112.0/20", "143.55.64.0/20", "185.199.108.0/22", "192.30.252.0/22"}

func portSet(rule any) []string {
	ports, _ := dig(rule, "ports").([]any)
	var out []string
	for _, p := range ports {
		proto, _ := dig(p, "protocol").(string)
		if proto == "" {
			proto = "TCP"
		}
		out = append(out, fmt.Sprintf("%v/%s", dig(p, "port"), proto))
	}
	sort.Strings(out)
	return out
}

// O controller le a deploy key de escrita do infra-iac: egress so para DNS,
// apiserver (6443 na VCN) e GitHub (22/443), nada de 0.0.0.0/0, nenhum
// ingress. Provado no cluster com pod de teste nos dois nodes antes do merge.
func TestImageUpdaterEgressNetworkPolicy(t *testing.T) {
	t.Parallel()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "argocd-image-updater", "networkpolicy.yaml"))
	require.Len(t, docs, 1)
	np := findDoc(docs, "NetworkPolicy", "argocd-image-updater")
	require.NotNil(t, np)
	require.Equal(t, "argocd", dig(np, "metadata", "namespace"))
	require.Equal(t, map[string]any{"app.kubernetes.io/name": "argocd-image-updater"}, dig(np, "spec", "podSelector", "matchLabels"),
		"tem de casar o pod do controller (label do chart)")
	require.ElementsMatch(t, []any{"Ingress", "Egress"}, dig(np, "spec", "policyTypes"))
	ingress, _ := dig(np, "spec", "ingress").([]any)
	require.Empty(t, ingress, "o controller nao recebe nada (webhook e metrics desligados)")

	egress, _ := dig(np, "spec", "egress").([]any)
	require.Len(t, egress, 3, "DNS, apiserver e GitHub")
	var sawDNS, sawAPI, sawGitHub bool
	for i, rule := range egress {
		to, _ := dig(rule, "to").([]any)
		require.NotEmpty(t, to, "regra %d sem `to` libera qualquer destino", i)
		ports := portSet(rule)
		require.NotEmpty(t, ports, "regra %d sem `ports` libera qualquer porta", i)
		var cidrs []string
		for _, peer := range to {
			if c, ok := dig(peer, "ipBlock", "cidr").(string); ok {
				require.Nil(t, dig(peer, "ipBlock", "except"))
				cidrs = append(cidrs, c)
			}
		}
		sort.Strings(cidrs)
		switch {
		case len(cidrs) == 0:
			require.Len(t, to, 1)
			require.Equal(t, map[string]any{"kubernetes.io/metadata.name": "kube-system"}, dig(to[0], "namespaceSelector", "matchLabels"))
			require.Equal(t, map[string]any{"k8s-app": "kube-dns"}, dig(to[0], "podSelector", "matchLabels"))
			require.Equal(t, []string{"53/TCP", "53/UDP"}, ports)
			sawDNS = true
		case len(cidrs) == 1 && cidrs[0] == "10.20.0.0/16":
			require.Equal(t, []string{"6443/TCP"}, ports, "a VCN so na porta do apiserver")
			sawAPI = true
		default:
			require.Equal(t, imageUpdaterGitHubCIDRs, cidrs, "so os ranges do GitHub")
			require.Len(t, to, len(cidrs))
			require.Equal(t, []string{"22/TCP", "443/TCP"}, ports)
			sawGitHub = true
		}
	}
	require.True(t, sawDNS && sawAPI && sawGitHub, "DNS=%v apiserver=%v GitHub=%v", sawDNS, sawAPI, sawGitHub)
}

var vapStringLiteral = regexp.MustCompile(`'([^']*)'`)

func vapVariable(t *testing.T, vap map[string]any, name string) string {
	t.Helper()
	vars, _ := dig(vap, "spec", "variables").([]any)
	for _, v := range vars {
		if dig(v, "name") == name {
			expr, _ := dig(v, "expression").(string)
			return expr
		}
	}
	t.Fatalf("VAP sem variable %s", name)
	return ""
}

func vapStrings(expr string) []string {
	var out []string
	for _, m := range vapStringLiteral.FindAllStringSubmatch(expr, -1) {
		out = append(out, m[1])
	}
	sort.Strings(out)
	return out
}

// B1: a trava dos CRs na admissao. Mora no project de plataforma
// (oci-image-updater, manifests/argocd-image-updater), nao no dos CRs. A
// allowlist de apps da VAP tem de conter todo CR vivo e so alvos validos pela
// regra de escopo (workload Kustomize deste repo): por-la em longhorn reprova
// aqui mesmo que o PR afrouxe o resto. Comportamento no apiserver provado com
// dry-run de servidor (ver comentario da VAP).
func TestImageUpdaterCRScopeVAP(t *testing.T) {
	t.Parallel()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "manifests", "argocd-image-updater", "vap-imageupdater-scope.yaml"))
	require.Len(t, docs, 2)
	vap := findDoc(docs, "ValidatingAdmissionPolicy", "image-updater-cr-scope")
	require.NotNil(t, vap)
	binding := findDoc(docs, "ValidatingAdmissionPolicyBinding", "image-updater-cr-scope")
	require.NotNil(t, binding)

	require.Equal(t, "Fail", dig(vap, "spec", "failurePolicy"))
	rules, _ := dig(vap, "spec", "matchConstraints", "resourceRules").([]any)
	require.Len(t, rules, 1)
	require.Equal(t, []any{imageUpdaterCRDGroup}, dig(rules[0], "apiGroups"))
	require.Equal(t, []any{"imageupdaters"}, dig(rules[0], "resources"))
	require.ElementsMatch(t, []any{"CREATE", "UPDATE"}, dig(rules[0], "operations"))
	require.Nil(t, dig(vap, "spec", "matchConditions"), "matchConditions abriria excecao")

	require.Equal(t, "image-updater-cr-scope", dig(binding, "spec", "policyName"))
	require.Equal(t, []any{"Deny"}, dig(binding, "spec", "validationActions"))
	require.Nil(t, dig(binding, "spec", "matchResources"), "o binding vale para o cluster inteiro")
	require.Nil(t, dig(binding, "spec", "paramRef"))

	require.Equal(t, []string{"ghcr.io/vinny1892/"}, vapStrings(vapVariable(t, vap, "imagePrefix")))
	allowedApps := vapStrings(vapVariable(t, vap, "allowedApps"))
	allowedBranches := vapStrings(vapVariable(t, vap, "allowedBranches"))
	require.NotEmpty(t, allowedApps)
	require.NotEmpty(t, allowedBranches)

	apps := imageUpdaterTargetApps(t)
	for _, name := range allowedApps {
		require.Empty(t, imageUpdaterTargetViolations(name, apps, repoRoot(t)), "allowedApps da VAP tem %q, que nao e alvo valido", name)
	}

	var validations string
	vs, _ := dig(vap, "spec", "validations").([]any)
	for _, v := range vs {
		expr, _ := dig(v, "expression").(string)
		validations += expr + "\n"
	}
	for _, want := range []string{
		"object.metadata.namespace == 'argocd'",
		"r.namePattern in variables.allowedApps",
		"i.imageName.startsWith(variables.imagePrefix)",
		"object.spec.writeBackConfig.method == 'git:secret:argocd/argocd-image-updater-git'",
		"object.spec.writeBackConfig.gitConfig.repository == 'git@github.com:Vinny1892/infra-iac.git'",
		"object.spec.writeBackConfig.gitConfig.writeBackTarget == 'kustomization'",
		"object.spec.writeBackConfig.gitConfig.branch in variables.allowedBranches",
		"!has(object.spec.writeBackConfig.gitConfig.pullRequest)",
		"!has(r.writeBackConfig)",
		"!has(i.manifestTargets.helm)",
		"!has(i.manifestTargets.plugin)",
		"has(i.commonUpdateSettings.pullSecret)",
		"r.useAnnotations == false",
	} {
		require.Contains(t, validations, want)
	}

	// Todo CR vivo passa pela allowlist e pelo write-back exato da VAP.
	paths, err := filepath.Glob(filepath.Join(fortunaArgoDir(t), "manifests", "image-updater-config", "*.yaml"))
	require.NoError(t, err)
	crs := 0
	for _, cr := range loadYAMLDocs(t, paths...) {
		require.Equal(t, "ImageUpdater", cr["kind"], "image-updater-config so tem CR (a VAP fica no project de plataforma)")
		crs++
		require.Contains(t, allowedBranches, dig(cr, "spec", "writeBackConfig", "gitConfig", "branch"))
		require.Equal(t, "kustomization", dig(cr, "spec", "writeBackConfig", "gitConfig", "writeBackTarget"))
		refs, _ := dig(cr, "spec", "applicationRefs").([]any)
		for _, r := range refs {
			require.Contains(t, allowedApps, dig(r, "namePattern"), "CR %v fora da allowlist da VAP", dig(cr, "metadata", "name"))
		}
	}
	require.Positive(t, crs)
}
