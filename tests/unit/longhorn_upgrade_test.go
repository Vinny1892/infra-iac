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

// Guardas do upgrade do Longhorn (t_409a79b7, parecer t_390d1e98).

// O chart do Longhorn e declarado no seed Terraform e na Application do
// ArgoCD. Pins divergentes fazem o `deploy.sh helms-only` tentar um
// downgrade, e o longhorn-manager recusa downgrade (checkLHUpgradePath):
// o DaemonSet entraria em CrashLoop.
func TestLonghornChartPinSeedMatchesArgoCD(t *testing.T) {
	t.Parallel()
	app := decodeYAMLDocs(t, k3sPath(t, "argocd", "apps", "longhorn.yaml"))
	require.Len(t, app, 1)
	sources, ok := nested(t, app[0], "spec")["sources"].([]any)
	require.True(t, ok, "spec.sources ausente em apps/longhorn.yaml")

	argoRev := ""
	for _, s := range sources {
		src := s.(map[string]any)
		if src["chart"] == "longhorn" {
			argoRev, _ = src["targetRevision"].(string)
		}
	}
	require.NotEmpty(t, argoRev, "source do chart longhorn sem targetRevision")

	seed := seedHelmReleaseAttr(t, "longhorn", "version")
	assert.Equal(t, argoRev, seed.AsString(), "seed e ArgoCD em par: versao do chart longhorn")
}

// Engine upgrade automatico, um engine por node por vez. Com o default do
// chart (0) o upgrade do chart deixa todos os volumes no engine antigo e os
// instance-managers antigos rodando ao lado dos novos ate alguem trocar
// volume por volume na mao. Mais de 1 por node satura a OCPU da danebola.
func TestLonghornAutomaticEngineUpgradeOnePerNode(t *testing.T) {
	t.Parallel()
	docs := decodeYAMLDocs(t, k3sPath(t, "argocd", "values", "longhorn.yaml"))
	require.Len(t, docs, 1)
	settings, ok := docs[0]["defaultSettings"].(map[string]any)
	require.True(t, ok, "defaultSettings ausente em values/longhorn.yaml")
	assert.Equal(t, 1, settings["concurrentAutomaticEngineUpgradePerNodeLimit"],
		"engine upgrade automatico, 1 por node (danebola tem 1 OCPU)")

	seed := ctyAttr(t, ctyAttr(t, seedHelmValues(t, "longhorn"), "defaultSettings"),
		"concurrentAutomaticEngineUpgradePerNodeLimit")
	assert.True(t, seed.Equals(cty.NumberIntVal(1)).True(),
		"seed e ArgoCD em par: concurrentAutomaticEngineUpgradePerNodeLimit = 1")
}

// Sob ArgoCD o hook pre-upgrade vira PreSync e rodaria a cada sync. O manager
// continua checando o caminho de versao ao subir (upgradeVersionCheck), que e
// o que impede um downgrade acidental; essa checagem nao pode ser desligada.
func TestLonghornPreUpgradeCheckerUnderGitOps(t *testing.T) {
	t.Parallel()
	docs := decodeYAMLDocs(t, k3sPath(t, "argocd", "values", "longhorn.yaml"))
	require.Len(t, docs, 1)
	puc, ok := docs[0]["preUpgradeChecker"].(map[string]any)
	require.True(t, ok, "preUpgradeChecker ausente em values/longhorn.yaml")
	assert.Equal(t, false, puc["jobEnabled"], "job de pre-upgrade desligado sob GitOps")
	if v, has := puc["upgradeVersionCheck"]; has {
		assert.Equal(t, true, v, "upgradeVersionCheck protege contra downgrade; nao desligar")
	}
}

// seedHelmReleaseAttr avalia um atributo literal (ex.: version) do
// helm_release `name` em organisms/oci/k3s/helms/main.tf.
func seedHelmReleaseAttr(t *testing.T, name, attrName string) cty.Value {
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
		attr, ok := block.Body.Attributes[attrName]
		require.True(t, ok, "helm_release.%s sem %s", name, attrName)
		val, diags := attr.Expr.Value(nil)
		require.False(t, diags.HasErrors(), diags.Error())
		return val
	}
	t.Fatalf("helm_release.%s nao encontrado em %s", name, path)
	return cty.NilVal
}
