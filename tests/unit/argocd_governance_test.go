//go:build unit

package unit

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func ociArgoCDDir(t *testing.T) string {
	t.Helper()
	_, filename, _, _ := runtime.Caller(0)
	repoRoot := filepath.Dir(filepath.Dir(filepath.Dir(filename)))
	return filepath.Join(repoRoot, "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "argocd")
}

type esoDoc struct {
	Kind     string `yaml:"kind"`
	Metadata struct {
		Name      string `yaml:"name"`
		Namespace string `yaml:"namespace"`
	} `yaml:"metadata"`
	Spec struct {
		SecretStoreRef struct {
			Name string `yaml:"name"`
			Kind string `yaml:"kind"`
		} `yaml:"secretStoreRef"`
		Conditions []struct {
			Namespaces        []string       `yaml:"namespaces"`
			NamespaceRegexes  []string       `yaml:"namespaceRegexes"`
			NamespaceSelector map[string]any `yaml:"namespaceSelector"`
		} `yaml:"conditions"`
	} `yaml:"spec"`
}

func decodeESODocs(t *testing.T, path string) []esoDoc {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var out []esoDoc
	dec := yaml.NewDecoder(f)
	for {
		var d esoDoc
		if err := dec.Decode(&d); err != nil {
			if errors.Is(err, io.EOF) {
				break
			}
			t.Fatalf("%s: %v", path, err)
		}
		out = append(out, d)
	}
	return out
}

func sortedKeys(m map[string]bool) string {
	s := make([]string, 0, len(m))
	for k := range m {
		s = append(s, k)
	}
	sort.Strings(s)
	return strings.Join(s, ",")
}

// O token do ClusterSecretStore le o vault Lab-IAC inteiro. Sem conditions,
// um ExternalSecret em qualquer namespace leria qualquer item (auditoria OCI
// M5b). A lista do store tem de ser exatamente o conjunto de namespaces com
// ExternalSecret no git: faltando, o sync quebra; sobrando, abre acesso a toa.
func TestOCIClusterSecretStoreLimitedToConsumerNamespaces(t *testing.T) {
	t.Parallel()
	dir := ociArgoCDDir(t)

	store := decodeESODocs(t, filepath.Join(dir, "manifests", "external-secrets", "cluster-secret-store.yaml"))
	if len(store) != 1 || store[0].Kind != "ClusterSecretStore" {
		t.Fatalf("expected exactly one ClusterSecretStore, got %d docs", len(store))
	}
	if len(store[0].Spec.Conditions) == 0 {
		t.Fatal("ClusterSecretStore has no spec.conditions: every namespace can read the whole vault")
	}
	allowed := map[string]bool{}
	for _, c := range store[0].Spec.Conditions {
		if len(c.NamespaceRegexes) > 0 || c.NamespaceSelector != nil {
			t.Errorf("use explicit namespaces only; regex/selector widens access silently")
		}
		for _, ns := range c.Namespaces {
			allowed[ns] = true
		}
	}

	consumers := map[string]bool{}
	files, err := filepath.Glob(filepath.Join(dir, "manifests", "*", "*.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range files {
		for _, d := range decodeESODocs(t, f) {
			if d.Kind != "ExternalSecret" {
				continue
			}
			if d.Metadata.Namespace == "" {
				t.Errorf("%s: ExternalSecret %s must set metadata.namespace explicitly", f, d.Metadata.Name)
				continue
			}
			if d.Spec.SecretStoreRef.Kind == "ClusterSecretStore" && d.Spec.SecretStoreRef.Name == store[0].Metadata.Name {
				consumers[d.Metadata.Namespace] = true
			}
		}
	}
	if len(consumers) == 0 {
		t.Fatal("no ExternalSecret found; test is not looking at the right tree")
	}
	if sortedKeys(allowed) != sortedKeys(consumers) {
		t.Errorf("ClusterSecretStore namespaces = [%s], namespaces with ExternalSecret = [%s]", sortedKeys(allowed), sortedKeys(consumers))
	}
}

// L2: o Dex aceita qualquer membro da org nonpeer; o default precisa ser deny
// para que so quem esta em policy.csv tenha acesso.
func TestOCIArgoCDRBACDefaultDenies(t *testing.T) {
	t.Parallel()
	raw, err := os.ReadFile(filepath.Join(ociArgoCDDir(t), "values", "argocd.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Configs struct {
			RBAC map[string]string `yaml:"rbac"`
		} `yaml:"configs"`
	}
	if err := yaml.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	def, ok := v.Configs.RBAC["policy.default"]
	if !ok {
		t.Fatal(`configs.rbac.policy.default must be set explicitly to "" (deny)`)
	}
	if def != "" {
		t.Errorf(`configs.rbac.policy.default = %q, want "" (deny)`, def)
	}
	if !strings.Contains(v.Configs.RBAC["policy.csv"], "g, Vinny1892, role:admin") {
		t.Error("policy.csv lost the Vinny1892 admin binding; deny default would lock everyone out")
	}
}
