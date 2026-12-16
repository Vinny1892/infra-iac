//go:build unit

package unit

import (
	"math/big"
	"os"
	"path/filepath"
	"testing"

	"github.com/hashicorp/hcl/v2"
	"github.com/hashicorp/hcl/v2/hclsyntax"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/zclconf/go-cty/cty"
)

// t_25fdd028. Os probes do speaker ja estavam no seed (t_3133410d), mas o
// MetalLB so era instalado pelo Terraform: nada no git chegava ao cluster sem
// um apply manual do helms, e o speaker seguiu com timeout de 1s. A
// Application `metallb` leva os mesmos values via GitOps. Estes testes travam
// o par seed/ArgoCD e o probe do engine-image do Longhorn.

func metallbApp(t *testing.T) map[string]any {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "apps", "metallb.yaml"))
	require.Len(t, docs, 1)
	return docs[0]
}

func metallbArgoValues(t *testing.T) map[string]any {
	t.Helper()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "values", "metallb.yaml"))
	require.Len(t, docs, 1)
	return docs[0]
}

// seedHelmReleaseAttr avalia um atributo literal (ex.: version) do
// helm_release `name` do seed.
func seedHelmReleaseAttr(t *testing.T, name, attr string) cty.Value {
	t.Helper()
	path := filepath.Join(repoRoot(t), "organisms", "oci", "k3s", "helms", "main.tf")
	src, err := os.ReadFile(path)
	require.NoError(t, err)
	file, diags := hclsyntax.ParseConfig(src, path, hcl.InitialPos)
	require.False(t, diags.HasErrors(), diags.Error())
	for _, block := range file.Body.(*hclsyntax.Body).Blocks {
		if block.Type != "resource" || len(block.Labels) != 2 ||
			block.Labels[0] != "helm_release" || block.Labels[1] != name {
			continue
		}
		a, ok := block.Body.Attributes[attr]
		require.True(t, ok, "helm_release.%s sem %s", name, attr)
		val, diags := a.Expr.Value(nil)
		require.False(t, diags.HasErrors(), diags.Error())
		return val
	}
	t.Fatalf("helm_release.%s nao encontrado em %s", name, path)
	return cty.NilVal
}

// yamlEqualsCty compara um escalar do YAML com o valor equivalente do seed.
func yamlEqualsCty(v any, c cty.Value) bool {
	switch x := v.(type) {
	case bool:
		return c.Type() == cty.Bool && c.True() == x
	case int:
		return c.Type() == cty.Number && c.AsBigFloat().Cmp(new(big.Float).SetInt64(int64(x))) == 0
	case string:
		return c.Type() == cty.String && c.AsString() == x
	}
	return false
}

// O seed instala o MetalLB antes do ArgoCD, e a Application assume depois.
// Se divergirem, o selfHeal reverte o seed e um cluster recriado passa a
// janela do bootstrap com outros probes.
func TestMetalLBSeedAndArgoInPair(t *testing.T) {
	t.Parallel()
	app := metallbApp(t)
	values := metallbArgoValues(t)
	seed := seedHelmValues(t, "metallb")

	assert.Equal(t, "metallb", dig(app, "metadata", "name"),
		"o nome da Application e o do release do seed: os seletores dos workloads usam o release e sao imutaveis")
	assert.Equal(t, "metallb", dig(app, "spec", "sources", 0, "helm", "releaseName"))
	assert.Equal(t, "metallb-system", dig(app, "spec", "destination", "namespace"))

	seedVersion := seedHelmReleaseAttr(t, "metallb", "version")
	assert.Equal(t, seedVersion.AsString(), dig(app, "spec", "sources", 0, "targetRevision"),
		"versao do chart: seed e Application em par")

	assert.Equal(t, false, dig(values, "frrk8s", "enabled"))
	assert.True(t, yamlEqualsCty(dig(values, "frrk8s", "enabled"), ctyAttr(t, ctyAttr(t, seed, "frrk8s"), "enabled")))

	speaker := ctyAttr(t, seed, "speaker")
	for _, probe := range []string{"livenessProbe", "readinessProbe"} {
		seedProbe := ctyAttr(t, speaker, probe)
		argoProbe, ok := dig(values, "speaker", probe).(map[string]any)
		require.True(t, ok, "values/metallb.yaml sem speaker.%s", probe)
		require.Equal(t, len(seedProbe.Type().AttributeTypes()), len(argoProbe),
			"speaker.%s: seed e values com chaves diferentes", probe)
		for key, v := range argoProbe {
			assert.True(t, yamlEqualsCty(v, ctyAttr(t, seedProbe, key)),
				"speaker.%s.%s: values/metallb.yaml = %v, seed diverge", probe, key, v)
		}
	}
}

// O controller injeta o caBundle no webhook e na conversao das CRDs, e o
// chart nao declara esses campos. Sem ignorar, o app fica OutOfSync para
// sempre e o selfHeal briga com o cert-rotation.
func TestMetalLBAppIgnoresControllerInjectedCABundle(t *testing.T) {
	t.Parallel()
	app := metallbApp(t)
	ignores, _ := dig(app, "spec", "ignoreDifferences").([]any)
	kinds := map[string]bool{}
	for _, i := range ignores {
		kinds[dig(i, "kind").(string)] = true
	}
	for _, k := range []string{"ValidatingWebhookConfiguration", "CustomResourceDefinition", "Secret"} {
		assert.True(t, kinds[k], "ignoreDifferences sem %s", k)
	}
	opts, _ := dig(app, "spec", "syncPolicy", "syncOptions").([]any)
	assert.Contains(t, opts, "ServerSideApply=true")
	assert.Contains(t, opts, "RespectIgnoreDifferences=true")
	assert.NotContains(t, opts, "CreateNamespace=true", "o namespace metallb-system pertence ao seed")
}

// Engine-image: `longhorn version --client-only` estourava 4s com a CPU da
// danebola saturada. O teto de 60 e o limite do proprio setting na v1.12.
func TestLonghornEngineImageProbeToleratesSaturatedNode(t *testing.T) {
	t.Parallel()
	docs := loadYAMLDocs(t, filepath.Join(fortunaArgoDir(t), "values", "longhorn.yaml"))
	require.Len(t, docs, 1)
	timeout, ok := dig(docs[0], "defaultSettings", "engineImagePodLivenessProbeTimeout").(int)
	require.True(t, ok, "engineImagePodLivenessProbeTimeout ausente")
	failures, ok := dig(docs[0], "defaultSettings", "engineImagePodLivenessProbeFailureThreshold").(int)
	require.True(t, ok, "engineImagePodLivenessProbeFailureThreshold ausente")
	assert.GreaterOrEqual(t, timeout, 10)
	assert.LessOrEqual(t, timeout, 60)
	assert.GreaterOrEqual(t, failures, 5)
	assert.LessOrEqual(t, failures, 60)
}
