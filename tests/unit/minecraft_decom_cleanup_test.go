//go:build unit

package unit

// Limpeza pos-descomissionamento do Minecraft (t_d1ddd9ed, depois do #130).
//
// A StorageClass minecraft-data foi criada de forma imperativa pelo antigo
// restore_minecraft_data, fora do ArgoCD, com `fromBackup` apontando para o
// backup AWS legado. O deploy.sh a poda com prune_orphan_storageclasses; estes
// testes rodam a funcao de verdade, extraida do script, contra um kubectl
// falso, e provam que ela so apaga quando consegue provar que a classe esta
// orfa.

import (
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func ociK3sDeployScript(t *testing.T) string {
	t.Helper()
	return filepath.Join(repoRoot(t), "oci", "tenancy", "regulus", "us_ashburn_1", "applications", "k3s", "deploy.sh")
}

// extractPruneOrphanStorageClasses devolve o array ORPHAN_STORAGECLASSES e a
// funcao prune_orphan_storageclasses exatamente como estao no deploy.sh.
func extractPruneOrphanStorageClasses(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(ociK3sDeployScript(t))
	require.NoError(t, err)
	re := regexp.MustCompile(`(?ms)^ORPHAN_STORAGECLASSES=\(.*?^prune_orphan_storageclasses\(\) \{\n.*?^\}\n`)
	snippet := re.Find(raw)
	require.NotNil(t, snippet, "deploy.sh sem ORPHAN_STORAGECLASSES + prune_orphan_storageclasses")
	return string(snippet)
}

const fakeKubectl = `#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALLS"
args=" $* "
case "$args" in
  *" get storageclass "*) [ "$SC_EXISTS" = 1 ] && exit 0 || exit 1 ;;
  *" get pvc "*) [ "$PVC_FAIL" = 1 ] && exit 1; printf '%b' "$PVC_CLASSES" ;;
  *" get pv "*) printf '%b' "$PV_CLASSES" ;;
  *" delete storageclass "*) exit 0 ;;
  *) echo "kubectl falso: chamada inesperada: $*" >&2; exit 99 ;;
esac
`

type pruneCase struct {
	scExists   bool
	pvClasses  string
	pvcClasses string
	pvcFail    bool
}

func runPruneOrphanStorageClasses(t *testing.T, c pruneCase) (calls []string, output string) {
	t.Helper()
	dir := t.TempDir()
	bin := filepath.Join(dir, "bin")
	require.NoError(t, os.Mkdir(bin, 0o755))
	require.NoError(t, os.WriteFile(filepath.Join(bin, "kubectl"), []byte(fakeKubectl), 0o755))
	callsFile := filepath.Join(dir, "calls")
	require.NoError(t, os.WriteFile(callsFile, nil, 0o644))

	b := func(v bool) string {
		if v {
			return "1"
		}
		return "0"
	}
	script := "set -euo pipefail\nKUBECONFIG_PATH=/dev/null\n" + extractPruneOrphanStorageClasses(t) + "prune_orphan_storageclasses\n"
	cmd := exec.Command("bash", "-c", script)
	cmd.Env = append(os.Environ(),
		"PATH="+bin+string(os.PathListSeparator)+os.Getenv("PATH"),
		"CALLS="+callsFile,
		"SC_EXISTS="+b(c.scExists),
		"PVC_FAIL="+b(c.pvcFail),
		"PV_CLASSES="+c.pvClasses,
		"PVC_CLASSES="+c.pvcClasses,
	)
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, "prune_orphan_storageclasses nao pode derrubar o deploy: %s", out)
	raw, err := os.ReadFile(callsFile)
	require.NoError(t, err)
	for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		if line != "" {
			calls = append(calls, line)
		}
	}
	return calls, string(out)
}

func deletedStorageClass(calls []string) bool {
	for _, c := range calls {
		if strings.Contains(c, "delete storageclass minecraft-data") {
			return true
		}
	}
	return false
}

func TestPruneOrphanStorageClassesDeletesOnlyProvenOrphans(t *testing.T) {
	t.Parallel()

	t.Run("ausente: nada a fazer", func(t *testing.T) {
		calls, _ := runPruneOrphanStorageClasses(t, pruneCase{})
		assert.False(t, deletedStorageClass(calls))
		assert.Len(t, calls, 1, "so o get da SC; sem listar PV/PVC: %v", calls)
	})

	t.Run("orfa: apaga", func(t *testing.T) {
		calls, out := runPruneOrphanStorageClasses(t, pruneCase{
			scExists:   true,
			pvClasses:  `longhorn\nlonghorn-backup-16mi\n`,
			pvcClasses: `longhorn\n`,
		})
		assert.True(t, deletedStorageClass(calls), "calls: %v", calls)
		assert.Contains(t, out, "Removendo StorageClass orfa minecraft-data")
	})

	t.Run("PV usando: nao apaga", func(t *testing.T) {
		calls, out := runPruneOrphanStorageClasses(t, pruneCase{
			scExists:  true,
			pvClasses: `longhorn\nminecraft-data\n`,
		})
		assert.False(t, deletedStorageClass(calls), "calls: %v", calls)
		assert.Contains(t, out, "ainda tem 1 PV/PVC")
	})

	t.Run("PVC usando: nao apaga", func(t *testing.T) {
		calls, _ := runPruneOrphanStorageClasses(t, pruneCase{
			scExists:   true,
			pvcClasses: `minecraft-data\n`,
		})
		assert.False(t, deletedStorageClass(calls), "calls: %v", calls)
	})

	t.Run("prefixo parecido nao conta como consumidor", func(t *testing.T) {
		calls, _ := runPruneOrphanStorageClasses(t, pruneCase{
			scExists:  true,
			pvClasses: `minecraft-data-v2\n`,
		})
		assert.True(t, deletedStorageClass(calls), "calls: %v", calls)
	})

	t.Run("listagem falhou: falha fechada", func(t *testing.T) {
		calls, out := runPruneOrphanStorageClasses(t, pruneCase{scExists: true, pvcFail: true})
		assert.False(t, deletedStorageClass(calls), "calls: %v", calls)
		assert.Contains(t, out, "nao consegui listar PV/PVC")
	})
}

func TestDeployRootAppPrunesOrphanStorageClasses(t *testing.T) {
	t.Parallel()
	raw, err := os.ReadFile(ociK3sDeployScript(t))
	require.NoError(t, err)
	body := regexp.MustCompile(`(?ms)^deploy_root_app\(\) \{\n(.*?)^\}\n`).FindSubmatch(raw)
	require.NotNil(t, body, "deploy_root_app nao encontrado")
	assert.Contains(t, string(body[1]), "prune_orphan_storageclasses",
		"deploy e helms-only passam por deploy_root_app; e la que a SC orfa e podada")
}

func TestDestroyResumeFlagNoLongerNamedAfterMinecraft(t *testing.T) {
	t.Parallel()
	k3sDir := filepath.Dir(ociK3sDeployScript(t))
	for _, name := range []string{"deploy.sh", "pre-destroy.sh"} {
		raw, err := os.ReadFile(filepath.Join(k3sDir, name))
		require.NoError(t, err)
		assert.NotRegexp(t, `\$\{?MINECRAFT_VERIFIED_BACKUP`, string(raw),
			"%s: a flag do backup do Minecraft saiu com o app (#130)", name)
	}
	raw, err := os.ReadFile(ociK3sDeployScript(t))
	require.NoError(t, err)
	assert.Contains(t, string(raw), `"${DESTROY_RESUME_WITHOUT_K3S:-}" = 1`)
}
