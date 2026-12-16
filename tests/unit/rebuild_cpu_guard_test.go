//go:build unit

package unit

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/hashicorp/hcl/v2"
	"github.com/hashicorp/hcl/v2/hclsyntax"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/zclconf/go-cty/cty"
)

// Guarda do t_3133410d. Em 15/12/2026 o rebuild do vlsingle (~3 GB) saturou
// a unica OCPU da danebola (load 20-37, PSI cpu ~0,9, iowait ~0): o keepalive
// gRPC do instance-manager estourava, a replica era descartada e o rebuild
// recomecava do zero (10 vezes). Os probes de 1 s do speaker do MetalLB
// cairam junto. Os testes abaixo impedem que os dois limites voltem ao
// default do chart sem ninguem perceber.

// Longhorn: no maximo um rebuild por node. O default do chart (5) deixa
// varios volumes reconstruirem ao mesmo tempo no node de 1 OCPU.
func TestLonghornLimitsConcurrentRebuildPerNode(t *testing.T) {
	t.Parallel()
	docs := decodeYAMLDocs(t, k3sPath(t, "argocd", "values", "longhorn.yaml"))
	require.Len(t, docs, 1)
	settings, ok := docs[0]["defaultSettings"].(map[string]any)
	require.True(t, ok, "defaultSettings ausente em values/longhorn.yaml")

	assert.Equal(t, 1, settings["concurrentReplicaRebuildPerNodeLimit"],
		"um rebuild por node: o default 5 satura a CPU da danebola")

	// replica-rebuilding-bandwidth-limit so vale para o data engine v2. Os
	// volumes daqui sao v1: declarar o setting daria falsa sensacao de limite.
	_, hasBW := settings["replicaRebuildingBandwidthLimit"]
	assert.False(t, hasBW, "replicaRebuildingBandwidthLimit e v2-only; nao limita volume v1")
}

// O seed (Terraform) tem de declarar o mesmo limite: e ele que vale entre a
// criacao do cluster e o primeiro sync do ArgoCD, janela em que o
// restore_minecraft_data do deploy.sh ja cria volume.
func TestLonghornSeedMatchesRebuildLimit(t *testing.T) {
	t.Parallel()
	values := seedHelmValues(t, "longhorn")
	limit := ctyAttr(t, ctyAttr(t, values, "defaultSettings"), "concurrentReplicaRebuildPerNodeLimit")
	assert.True(t, limit.Equals(cty.NumberIntVal(1)).True(),
		"seed e ArgoCD em par: concurrentReplicaRebuildPerNodeLimit = 1")
}

func TestMetalLBUsesApprovedPatchAndServedAPIs(t *testing.T) {
	t.Parallel()

	assert.Equal(t, "0.16.2", seedHelmVersion(t, "metallb"),
		"MetalLB deve usar o patch aprovado no parecer t_390d1e98")

	path := k3sPath(t, "argocd", "manifests", "metallb", "ipaddresspool.yaml")
	docs := decodeYAMLDocs(t, path)
	require.Len(t, docs, 2)
	for _, doc := range docs {
		kind, _ := doc["kind"].(string)
		assert.Equal(t, "metallb.io/v1beta1", doc["apiVersion"], "%s deve continuar em uma API servida pelo MetalLB 0.16.2", kind)
	}
}

// MetalLB speaker: probes continuam ligados, mas toleram pico de CPU. Com
// timeout de 1 s e 3 falhas, 30 s de CPU saturada reiniciavam o speaker.
func TestMetalLBSpeakerProbesTolerateCPUStarvation(t *testing.T) {
	t.Parallel()
	speaker := ctyAttr(t, seedHelmValues(t, "metallb"), "speaker")

	for _, probe := range []string{"livenessProbe", "readinessProbe"} {
		p := ctyAttr(t, speaker, probe)
		if p.Type().HasAttribute("enabled") {
			assert.True(t, p.GetAttr("enabled").True(), "speaker.%s nao pode ser desligado", probe)
		}
		timeout, _ := ctyAttr(t, p, "timeoutSeconds").AsBigFloat().Int64()
		failures, _ := ctyAttr(t, p, "failureThreshold").AsBigFloat().Int64()
		period, _ := ctyAttr(t, p, "periodSeconds").AsBigFloat().Int64()
		assert.GreaterOrEqual(t, timeout, int64(5), "speaker.%s.timeoutSeconds", probe)
		assert.Less(t, timeout, period, "speaker.%s: timeout tem de caber no period", probe)
		assert.GreaterOrEqual(t, failures, int64(6), "speaker.%s.failureThreshold", probe)
		// Nao virar probe inutil: reinicio ainda acontece em ate ~2 min.
		assert.LessOrEqual(t, failures*period, int64(120), "speaker.%s tolera demais", probe)
	}
}

// seedHelmValues devolve o objeto passado ao yamlencode() do helm_release
// `name` em organisms/oci/k3s/helms/main.tf. Os values do seed sao literais,
// entao avaliar sem contexto basta.
func seedHelmValues(t *testing.T, name string) cty.Value {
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
		attr, ok := block.Body.Attributes["values"]
		require.True(t, ok, "helm_release.%s sem values", name)
		list, ok := attr.Expr.(*hclsyntax.TupleConsExpr)
		require.True(t, ok && len(list.Exprs) == 1, "helm_release.%s: values deve ser [yamlencode({...})]", name)
		call, ok := list.Exprs[0].(*hclsyntax.FunctionCallExpr)
		require.True(t, ok && call.Name == "yamlencode" && len(call.Args) == 1,
			"helm_release.%s: values deve ser [yamlencode({...})]", name)
		val, diags := call.Args[0].Value(nil)
		require.False(t, diags.HasErrors(), diags.Error())
		return val
	}
	t.Fatalf("helm_release.%s nao encontrado em %s", name, path)
	return cty.NilVal
}

func seedHelmVersion(t *testing.T, name string) string {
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
		attr, ok := block.Body.Attributes["version"]
		require.True(t, ok, "helm_release.%s sem version", name)
		val, diags := attr.Expr.Value(nil)
		require.False(t, diags.HasErrors(), diags.Error())
		return val.AsString()
	}
	t.Fatalf("helm_release.%s nao encontrado em %s", name, path)
	return ""
}

func ctyAttr(t *testing.T, v cty.Value, name string) cty.Value {
	t.Helper()
	require.True(t, v.Type().IsObjectType() && v.Type().HasAttribute(name), "atributo %q ausente", name)
	return v.GetAttr(name)
}
