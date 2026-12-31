//go:build unit

package unit

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

// Gate compartilhado dos apps Kustomize sob o Image Updater (render, bifrost;
// QA t_d1ba70fb -> t_0b57f8f1). Os testes de contrato leem os arquivos crus,
// mas o Argo aplica o `kustomize build`. Os dois so dizem a mesma coisa se o
// kustomization.yaml nao puder reescrever objetos. Por isso e uma ALLOWLIST de
// chaves de topo: apiVersion, kind, resources e images (name/newTag/digest).
// Uma denylist deixava passar patchesStrategicMerge, patchesJson6902,
// replacements, transformers, helmCharts e o que o kustomize inventar depois.
// Chave extra so por app e com pino proprio (bifrost: configMapGenerator).

// Mesmas extensoes que o repo-server do Argo le como manifesto (lição do #150).
var kustomizeManifestExts = []string{".yaml", ".yml", ".json"}

// Nomes que o kustomize aceita como arquivo de kustomization. So o
// kustomization.yaml e permitido: dois deles fazem o build falhar.
var kustomizationFileNames = []string{"kustomization.yaml", "kustomization.yml", "Kustomization"}

var kustomizeBaseKeys = []string{"apiVersion", "kind", "resources", "images"}

var kustomizeImageKeys = map[string]bool{"name": true, "newTag": true, "digest": true}

func kustomizeIsManifest(name string) bool {
	for _, ext := range kustomizeManifestExts {
		if strings.HasSuffix(name, ext) {
			return true
		}
	}
	return false
}

// kustomizeKeyViolations confere o kustomization contra a allowlist. extra sao
// as chaves adicionais que o app chamador pina por conta propria.
func kustomizeKeyViolations(k map[string]any, extra ...string) []string {
	allowed := map[string]bool{}
	for _, key := range append(append([]string{}, kustomizeBaseKeys...), extra...) {
		allowed[key] = true
	}
	var out []string
	var keys []string
	for key := range k {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	for _, key := range keys {
		if !allowed[key] {
			out = append(out, fmt.Sprintf("kustomization must not set %s (allowlist: %v)", key, append(append([]string{}, kustomizeBaseKeys...), extra...)))
		}
	}
	if k["apiVersion"] != "kustomize.config.k8s.io/v1beta1" || k["kind"] != "Kustomization" {
		out = append(out, fmt.Sprintf("kustomization must be kustomize.config.k8s.io/v1beta1 Kustomization, got %v %v", k["apiVersion"], k["kind"]))
	}
	resources, ok := k["resources"].([]any)
	if !ok || len(resources) == 0 {
		out = append(out, "kustomization must list resources")
	}
	for _, r := range resources {
		s, ok := r.(string)
		// So arquivo local da raiz do app: nada de base remota, diretorio
		// (outro kustomization) ou ../ (manifesto de outro app).
		if !ok || s == "" || s != filepath.Base(s) || strings.Contains(s, "://") || !kustomizeIsManifest(s) {
			out = append(out, fmt.Sprintf("kustomization resource %v must be a manifest file at the app root", r))
		}
	}
	if images, present := k["images"]; present {
		list, ok := images.([]any)
		if !ok {
			out = append(out, "kustomization images must be a list")
		}
		for _, img := range list {
			m, ok := img.(map[string]any)
			if !ok {
				out = append(out, fmt.Sprintf("kustomization image %v must be a map", img))
				continue
			}
			for key := range m {
				if !kustomizeImageKeys[key] {
					out = append(out, fmt.Sprintf("kustomization image %v must not set %s (only name/newTag/digest)", m["name"], key))
				}
			}
		}
	}
	return out
}

// kustomizeFileViolations exige que todo manifesto da raiz do diretorio esteja
// em resources e vice-versa. Arquivo .yml/.json fora da lista sumiria do sync
// sem aviso no modo Kustomize. Subdiretorios ficam de fora (o bifrost guarda o
// smoke.py do configMapGenerator em smoke/).
func kustomizeFileViolations(dir string, k map[string]any) []string {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return []string{err.Error()}
	}
	var out []string
	var files []string
	for _, e := range entries {
		n := e.Name()
		if e.IsDir() {
			continue
		}
		isKustomization := false
		for _, kn := range kustomizationFileNames {
			if n == kn {
				isKustomization = true
			}
		}
		switch {
		case n == "kustomization.yaml":
		case isKustomization:
			out = append(out, fmt.Sprintf("%s: so kustomization.yaml (dois arquivos de kustomization quebram o build)", n))
		case kustomizeIsManifest(n):
			files = append(files, n)
		}
	}
	var listed []string
	resources, _ := k["resources"].([]any)
	for _, r := range resources {
		if s, ok := r.(string); ok {
			listed = append(listed, s)
		}
	}
	sort.Strings(listed)
	sort.Strings(files)
	if strings.Join(listed, ",") != strings.Join(files, ",") {
		out = append(out, fmt.Sprintf("kustomization resources = %v, manifest files (.yaml/.yml/.json) in %s = %v", listed, filepath.Base(dir), files))
	}
	return out
}

// kustomizeAppResourceFiles devolve os manifestos da raiz do app (tudo menos o
// kustomization.yaml), em qualquer extensao que o Argo le.
func kustomizeAppResourceFiles(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, e := range entries {
		if n := e.Name(); !e.IsDir() && n != "kustomization.yaml" && kustomizeIsManifest(n) {
			out = append(out, filepath.Join(dir, n))
		}
	}
	if len(out) == 0 {
		t.Fatalf("%s has no manifests", dir)
	}
	return out
}

func requireNoViolations(t *testing.T, vs []string) {
	t.Helper()
	for _, v := range vs {
		t.Error(v)
	}
}

// Mutacoes do QA t_d1ba70fb (todas passavam pela denylist) e as legitimas do
// runbook do render, contra o helper e um diretorio temporario.
func TestKustomizeGateMutations(t *testing.T) {
	t.Parallel()
	const base = `apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - deployment.yaml
  - pvc.yaml
images:
  - name: ghcr.io/vinny1892/render-server
    newTag: 0.3.9
`
	const digest = "    digest: sha256:0b9679270a8170572e000068680f9a7b2f96f92941555a59fa0abc43026fba05\n"
	parse := func(t *testing.T, s string) map[string]any {
		t.Helper()
		var k map[string]any
		if err := yaml.Unmarshal([]byte(s), &k); err != nil {
			t.Fatal(err)
		}
		return k
	}
	run := func(t *testing.T, kust string, extraFiles []string) []string {
		t.Helper()
		dir := t.TempDir()
		for _, f := range append([]string{"deployment.yaml", "pvc.yaml"}, extraFiles...) {
			if err := os.WriteFile(filepath.Join(dir, f), []byte("{}\n"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		k := parse(t, kust)
		return append(kustomizeKeyViolations(k), kustomizeFileViolations(dir, k)...)
	}

	t.Run("legitimo", func(t *testing.T) {
		for name, kust := range map[string]string{"com digest": base + digest, "sem digest (depois do Updater)": base} {
			if vs := run(t, kust, nil); len(vs) != 0 {
				t.Errorf("%s: estado legitimo recusado: %v", name, vs)
			}
		}
	})

	mutations := []struct {
		name, kust string
		extra      []string
		want       string
	}{
		{"patchesStrategicMerge", base + `patchesStrategicMerge:
  - |-
    apiVersion: apps/v1
    kind: Deployment
    metadata: {name: render-server, namespace: render}
    spec:
      replicas: 3
`, nil, "must not set patchesStrategicMerge"},
		{"patchesJson6902", base + `patchesJson6902:
  - target: {group: apps, version: v1, kind: Deployment, name: render-server}
    patch: '[{"op":"replace","path":"/spec/replicas","value":3}]'
`, nil, "must not set patchesJson6902"},
		{"replacements", base + `replacements:
  - source: {kind: PersistentVolumeClaim, fieldPath: metadata.name}
    targets:
      - select: {kind: Deployment}
        fieldPaths: [metadata.name]
`, nil, "must not set replacements"},
		{"patches", base + "patches:\n  - path: p.yaml\n", nil, "must not set patches"},
		{"transformers", base + "transformers:\n  - t.yaml\n", nil, "must not set transformers"},
		{"helmCharts", base + "helmCharts:\n  - name: x\n", nil, "must not set helmCharts"},
		{"namespace", base + "namespace: other\n", nil, "must not set namespace"},
		{"extra.yml fora de resources", base, []string{"extra.yml"}, "extra.yml"},
		{"extra.json fora de resources", base, []string{"extra.json"}, "extra.json"},
		{"oculto .yml fora de resources", base, []string{".extra.yml"}, ".extra.yml"},
		{"kustomization.yml duplicado", base, []string{"kustomization.yml"}, "kustomization.yml: so kustomization.yaml"},
		{"recurso remoto", strings.Replace(base, "  - pvc.yaml\n", "  - pvc.yaml\n  - https://example.com/x.yaml\n", 1), nil, "must be a manifest file at the app root"},
		{"recurso em outro app", strings.Replace(base, "  - pvc.yaml\n", "  - pvc.yaml\n  - ../bifrost/deployment.yaml\n", 1), nil, "must be a manifest file at the app root"},
		{"newName na imagem", base + "    newName: ghcr.io/evil/x\n", nil, "must not set newName"},
		{"apiVersion trocado", strings.Replace(base, "v1beta1", "v1alpha1", 1), nil, "must be kustomize.config.k8s.io/v1beta1"},
	}
	for _, m := range mutations {
		t.Run(m.name, func(t *testing.T) {
			vs := run(t, m.kust, m.extra)
			if !strings.Contains(strings.Join(vs, "\n"), m.want) {
				t.Errorf("mutacao %q sobreviveu: violations=%v, want %q", m.name, vs, m.want)
			}
		})
	}
}
