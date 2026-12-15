//go:build unit

package unit

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"
)

// Invariantes do backup do Longhorn na OCI (migracao S3 -> OCI, t_4714b1d4).
// Cada um protege contra um modo de falha concreto do parecer t_785ee072:
// poll curto estoura a franquia de requisicoes, RecurringJob no grupo
// `default` sobe todos os volumes, e o ai-memory nao pode voltar a ter chave.

const k3sAppDir = "oci/tenancy/regulus/us_ashburn_1/applications/k3s"

func k3sPath(t *testing.T, parts ...string) string {
	t.Helper()
	return filepath.Join(append([]string{repoRoot(t), k3sAppDir}, parts...)...)
}

func decodeYAMLDocs(t *testing.T, path string) []map[string]any {
	t.Helper()
	raw, err := os.ReadFile(path)
	require.NoError(t, err)
	dec := yaml.NewDecoder(bytes.NewReader(raw))
	var docs []map[string]any
	for {
		var doc map[string]any
		err := dec.Decode(&doc)
		if errors.Is(err, io.EOF) {
			break
		}
		require.NoError(t, err, path)
		if doc != nil {
			docs = append(docs, doc)
		}
	}
	return docs
}

func TestLonghornBackupTargetPointsToOCI(t *testing.T) {
	t.Parallel()
	docs := decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", "longhorn-backup-config", "backup-target.yaml"))
	require.Len(t, docs, 1)
	spec := docs[0]["spec"].(map[string]any)

	assert.Equal(t, "s3://lab-longhorn-backup@us-ashburn-1/", spec["backupTargetURL"])
	assert.Equal(t, "longhorn-oci-backup", spec["credentialSecret"],
		"Secret novo; o longhorn-aws-backup fica so para rollback ate o desligamento do S3")

	// pollInterval agora e 0s (sem timer em memoria) e a cadencia de 6h vem do
	// CronJob: ver longhorn_backuptarget_sync_test.go.
}

func TestLonghornRecurringJobsNeverUseDefaultGroup(t *testing.T) {
	t.Parallel()
	dir := k3sPath(t, "argocd", "manifests")
	var backupGroups []string
	err := filepath.WalkDir(dir, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(path, ".yaml") {
			return err
		}
		for _, doc := range decodeYAMLDocs(t, path) {
			if doc["kind"] != "RecurringJob" {
				continue
			}
			spec := doc["spec"].(map[string]any)
			groups, _ := spec["groups"].([]any)
			require.NotEmpty(t, groups, "%s: RecurringJob sem grupo vira job por volume, sem dono claro", path)
			for _, g := range groups {
				assert.NotEqual(t, "default", g,
					"%s: grupo default pega todo volume sem job (~8 GB no bucket)", path)
				if spec["task"] == "backup" {
					backupGroups = append(backupGroups, g.(string))
				}
			}
			if spec["task"] == "backup" {
				retain, _ := spec["retain"].(int)
				assert.GreaterOrEqual(t, retain, 1, path)
				assert.LessOrEqual(t, retain, 7, "%s: retain alto estoura a franquia de armazenamento", path)
			}
		}
		return nil
	})
	require.NoError(t, err)
	assert.Contains(t, backupGroups, "ai-memory-backup")
}

func TestAIMemoryBackupHasNoObjectStorageKey(t *testing.T) {
	t.Parallel()
	dir := k3sPath(t, "argocd", "manifests", "ai-memory")
	_, err := os.Stat(filepath.Join(dir, "s3-secret.yaml"))
	assert.True(t, os.IsNotExist(err), "ExternalSecret ai-memory-s3-creds deve ter saido")

	entries, err := os.ReadDir(dir)
	require.NoError(t, err)
	for _, e := range entries {
		raw, err := os.ReadFile(filepath.Join(dir, e.Name()))
		require.NoError(t, err)
		// So o que vira objeto no cluster conta; comentarios podem citar o legado.
		var code []string
		for _, line := range strings.Split(string(raw), "\n") {
			if !strings.HasPrefix(strings.TrimSpace(line), "#") {
				code = append(code, line)
			}
		}
		for _, forbidden := range []string{"ai-memory-s3-creds", "AWS_ACCESS_KEY_ID", "aws s3", "backup-longhorn-k3s", "Longhorn AWS S3 Backup"} {
			assert.NotContains(t, strings.Join(code, "\n"), forbidden, "%s: ai-memory nao fala mais com object storage", e.Name())
		}
	}

	var pvcLabels map[string]any
	for _, doc := range decodeYAMLDocs(t, filepath.Join(dir, "pvc.yaml")) {
		meta := doc["metadata"].(map[string]any)
		if meta["name"] == "ai-memory-backups" {
			pvcLabels, _ = meta["labels"].(map[string]any)
		}
	}
	require.NotNil(t, pvcLabels, "PVC ai-memory-backups precisa dos labels de recurring job")
	assert.Equal(t, "enabled", pvcLabels["recurring-job.longhorn.io/source"])
	assert.Equal(t, "enabled", pvcLabels["recurring-job-group.longhorn.io/ai-memory-backup"])
	assert.NotContains(t, pvcLabels, "recurring-job-group.longhorn.io/default")
}

func TestLonghornBootstrapOnlyMaterializesOCISecret(t *testing.T) {
	t.Parallel()
	raw, err := os.ReadFile(k3sPath(t, "bootstrap-longhorn-backup.sh"))
	require.NoError(t, err)
	s := string(raw)
	assert.Contains(t, s, "create secret generic longhorn-oci-backup")
	assert.Contains(t, s, `S3_ITEM="Longhorn OCI Object Storage"`)
	for _, forbidden := range []string{"aws iam", "create-access-key", "create-user", "customer-secret-key create", "longhorn-aws-backup \\"} {
		assert.NotContains(t, s, forbidden, "bootstrap nunca cria usuario/chave nem reescreve o Secret AWS")
	}
}

func TestRestoreForcesBackupTargetSync(t *testing.T) {
	t.Parallel()
	raw, err := os.ReadFile(k3sPath(t, "deploy.sh"))
	require.NoError(t, err)
	s := string(raw)
	start := strings.Index(s, "restore_minecraft_data() {")
	require.GreaterOrEqual(t, start, 0)
	end := strings.Index(s[start:], "\n}\n")
	require.Greater(t, end, 0)
	body := s[start : start+end]
	assert.Contains(t, body, "patch backuptarget default",
		"com poll de 6h o catalogo de um cluster novo so chegaria no timer")
	assert.Contains(t, body, "syncRequestedAt")
}

// P1 do t_a8024818: o GC do backupstore faz ~N+257 List por delete, com N =
// blocos do BackupVolume. Com bloco de 16 MiB, N cai ~8x. backupBlockSize e
// imutavel, entao o ai-memory ganhou PVC/BV novos e o volume antigo ficou
// congelado (sem backup nem GC), guardando o historico ate o card destrutivo.
const (
	aiMemoryBackupSC     = "longhorn-backup-16mi"
	aiMemoryBackupPVC    = "ai-memory-backups-16mi"
	aiMemoryFrozenPVC    = "ai-memory-backups"
	aiMemoryBackupGroup  = "recurring-job-group.longhorn.io/ai-memory-backup"
	aiMemoryFrozenGroup  = "recurring-job-group.longhorn.io/ai-memory-frozen"
	longhornLabelSource  = "recurring-job.longhorn.io/source"
	longhornDefaultGroup = "recurring-job-group.longhorn.io/default"
)

func aiMemoryPVCs(t *testing.T) map[string]map[string]any {
	t.Helper()
	pvcs := map[string]map[string]any{}
	for _, doc := range decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", "ai-memory", "pvc.yaml")) {
		meta := doc["metadata"].(map[string]any)
		pvcs[meta["name"].(string)] = doc
	}
	return pvcs
}

func TestAIMemoryBackupStorageClassUses16MiBBlocks(t *testing.T) {
	t.Parallel()
	docs := decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", "longhorn-backup-config", "storageclass-backup-16mi.yaml"))
	require.Len(t, docs, 1)
	sc := docs[0]
	assert.Equal(t, "StorageClass", sc["kind"])
	assert.Equal(t, aiMemoryBackupSC, sc["metadata"].(map[string]any)["name"])
	assert.Equal(t, "driver.longhorn.io", sc["provisioner"])
	params := sc["parameters"].(map[string]any)
	assert.Equal(t, "16Mi", params["backupBlockSize"], "o ganho de List do GC vem daqui")
	// Resto igual a SC `longhorn` (values/longhorn.yaml), para nao mudar
	// replica, engine nem target junto com o tamanho de bloco.
	for k, v := range map[string]string{
		"numberOfReplicas": "2", "staleReplicaTimeout": "30", "fsType": "ext4",
		"dataLocality": "disabled", "unmapMarkSnapChainRemoved": "ignored",
		"disableRevisionCounter": "true", "dataEngine": "v1", "backupTargetName": "default",
	} {
		assert.Equal(t, v, params[k], k)
	}
	annotations, _ := sc["metadata"].(map[string]any)["annotations"].(map[string]any)
	assert.NotEqual(t, "true", annotations["storageclass.kubernetes.io/is-default-class"], "nao pode virar default")
}
