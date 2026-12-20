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
	assert.Equal(t, "longhorn-oci-backup", spec["credentialSecret"])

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
		if meta["name"] == aiMemoryBackupPVC {
			pvcLabels, _ = meta["labels"].(map[string]any)
		}
	}
	require.NotNil(t, pvcLabels, "PVC ai-memory-backups-16mi precisa dos labels de recurring job")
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

func TestAIMemoryBackupPVCMigratedTo16MiBAndOldOneFrozen(t *testing.T) {
	t.Parallel()
	pvcs := aiMemoryPVCs(t)

	cur := pvcs[aiMemoryBackupPVC]
	require.NotNil(t, cur, "PVC novo do backup")
	spec := cur["spec"].(map[string]any)
	assert.Equal(t, aiMemoryBackupSC, spec["storageClassName"])
	assert.Equal(t, "10Gi", spec["resources"].(map[string]any)["requests"].(map[string]any)["storage"])
	meta := cur["metadata"].(map[string]any)
	labels := meta["labels"].(map[string]any)
	assert.Equal(t, "enabled", labels[longhornLabelSource])
	assert.Equal(t, "enabled", labels[aiMemoryBackupGroup])
	assert.Contains(t, meta["annotations"].(map[string]any)["argocd.argoproj.io/sync-options"], "Prune=false")

	// O antigo continua no git (nao e apagado: card destrutivo separado), mas
	// fora de qualquer grupo com job. O grupo inerte impede o Longhorn de
	// coloca-lo no `default` quando o label do ai-memory-backup sai.
	old := pvcs[aiMemoryFrozenPVC]
	require.NotNil(t, old, "PVC antigo fica ate o card destrutivo (t_dbb51f73)")
	oldMeta := old["metadata"].(map[string]any)
	oldLabels := oldMeta["labels"].(map[string]any)
	assert.Equal(t, "enabled", oldLabels[longhornLabelSource])
	assert.Equal(t, "enabled", oldLabels[aiMemoryFrozenGroup])
	assert.NotContains(t, oldLabels, aiMemoryBackupGroup, "volume antigo nao pode ter backup nem GC")
	assert.NotContains(t, oldLabels, longhornDefaultGroup)
	assert.Contains(t, oldMeta["annotations"].(map[string]any)["argocd.argoproj.io/sync-options"], "Prune=false")
	assert.Equal(t, "longhorn", old["spec"].(map[string]any)["storageClassName"], "SC de PVC e imutavel")

	// Nenhum RecurringJob pode morar no grupo inerte.
	for _, doc := range decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", "longhorn-backup-config", "recurring-jobs-ai-memory.yaml")) {
		for _, g := range doc["spec"].(map[string]any)["groups"].([]any) {
			assert.NotEqual(t, "ai-memory-frozen", g)
		}
	}
}

func TestAIMemoryBackupWritersUseNewPVC(t *testing.T) {
	t.Parallel()
	dir := k3sPath(t, "argocd", "manifests", "ai-memory")
	// O tar e escrito pelo servidor (Deployment) e rotacionado pelo CronJob:
	// os dois montam /backups e precisam apontar para o mesmo PVC.
	for _, f := range []string{"cronjob.yaml", "deployment.yaml"} {
		raw, err := os.ReadFile(filepath.Join(dir, f))
		require.NoError(t, err)
		s := string(raw)
		assert.Contains(t, s, "claimName: "+aiMemoryBackupPVC, f)
		assert.NotContains(t, s, "claimName: "+aiMemoryFrozenPVC+"\n", f)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "cronjob.yaml"))
	require.NoError(t, err)
	assert.Contains(t, string(raw), "tail -n +8", "7 tars locais: P2 (7->2) foi vetado")
}

// O servidor gera o tar do backup. Na danebola (1 vCPU) esse trabalho disputa
// CPU com o K3s; o pod tem de preferir a regulus.
func TestAIMemoryServerPrefersControlPlaneNode(t *testing.T) {
	t.Parallel()
	docs := decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", "ai-memory", "deployment.yaml"))
	require.Len(t, docs, 1)
	podSpec := docs[0]["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)
	affinity, ok := podSpec["affinity"].(map[string]any)
	require.True(t, ok, "Deployment sem affinity")
	na := affinity["nodeAffinity"].(map[string]any)
	assert.NotContains(t, na, "requiredDuringSchedulingIgnoredDuringExecution", "obrigatorio deixaria o ai-memory fora do ar sem a regulus")
	prefs := na["preferredDuringSchedulingIgnoredDuringExecution"].([]any)
	require.Len(t, prefs, 1)
	expr := prefs[0].(map[string]any)["preference"].(map[string]any)["matchExpressions"].([]any)[0].(map[string]any)
	assert.Equal(t, "node-role.kubernetes.io/control-plane", expr["key"])
	assert.Equal(t, []any{"true"}, expr["values"])
}

// Liveness nao pode executar `ai-memory status`: esse comando consulta o store
// e pode exceder o timeout durante consolidacao ou backup, matando um servidor
// que ainda responde HTTP. O endpoint raso /healthz e a fonte correta.
func TestAIMemoryLivenessUsesHTTPHealthz(t *testing.T) {
	t.Parallel()
	docs := decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", "ai-memory", "deployment.yaml"))
	require.Len(t, docs, 1)
	podSpec := docs[0]["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)
	containers := podSpec["containers"].([]any)
	require.Len(t, containers, 1)
	probe := containers[0].(map[string]any)["livenessProbe"].(map[string]any)
	assert.NotContains(t, probe, "exec")
	httpGet := probe["httpGet"].(map[string]any)
	assert.Equal(t, "/healthz", httpGet["path"])
	assert.Equal(t, "http", httpGet["port"])

	// The kubelet sends Host: <podIP>:<port>, rejected (403) by the
	// AI_MEMORY_ALLOWED_HOSTS allowlist; the probe must pin an allowed Host.
	headers, ok := httpGet["httpHeaders"].([]any)
	require.True(t, ok, "liveness httpGet must set httpHeaders with an allowed Host")
	host := ""
	for _, h := range headers {
		hm := h.(map[string]any)
		if hm["name"] == "Host" {
			host, _ = hm["value"].(string)
		}
	}
	require.NotEmpty(t, host, "liveness httpGet must set a Host header")
	var allowed string
	for _, e := range containers[0].(map[string]any)["env"].([]any) {
		em := e.(map[string]any)
		if em["name"] == "AI_MEMORY_ALLOWED_HOSTS" {
			allowed, _ = em["value"].(string)
		}
	}
	assert.Contains(t, strings.Split(allowed, ","), host)
}
