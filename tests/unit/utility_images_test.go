//go:build unit

package unit

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// kubectl dos CronJobs: skew suportado e +-1 minor contra o apiserver. 1.37
// atende a v1.36 atual/D1 e a v1.37 do futuro D2 (t_390d1e98, t_52e6f121).
const kubectlUtilityImage = "alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887"

// Digest antigo, mantido so no Job one-shot (ver teste abaixo).
const legacyKubectlImage = "alpine/k8s:1.33.1@sha256:7f8133af0dd210cb5b168f889c5bc77dd65ecc935f3e3cb72d1b98ff96bfed40"

func singleContainerImage(t *testing.T, doc map[string]any) string {
	t.Helper()
	containers := podSpecOf(t, doc)["containers"].([]any)
	require.Len(t, containers, 1)
	return containers[0].(map[string]any)["image"].(string)
}

func TestKubectlCronJobsUseImageWithinSkew(t *testing.T) {
	t.Parallel()

	for _, m := range []struct{ dir, file string }{
		{"longhorn-backup-config", "backup-target-sync.yaml"},
		{"minecraft", "backup-cronjob.yaml"},
	} {
		m := m
		t.Run(m.file, func(t *testing.T) {
			t.Parallel()
			crons := docsByKind(decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", m.dir, m.file)), "CronJob")
			require.Len(t, crons, 1)
			assert.Equal(t, kubectlUtilityImage, singleContainerImage(t, crons[0]))
		})
	}
}

// spec.template de Job e imutavel: trocar a imagem do Job ja concluido faz o
// apiserver recusar o apply ("field is immutable", conferido com dry-run
// server-side em 16/12/2026) e deixa o app longhorn-backup-config SyncFailed.
// O Job nao roda de novo (sem TTL, succeeded=1), entao o kubectl dele nunca
// mais conversa com o apiserver.
func TestLonghornManagerRestartJobKeepsImmutableImage(t *testing.T) {
	t.Parallel()

	jobs := docsByKind(lhBackupConfigDocs(t, "restart-danebola-manager.yaml"), "Job")
	require.Len(t, jobs, 1)
	assert.Equal(t, legacyKubectlImage, singleContainerImage(t, jobs[0]))
}

func TestCowrieImagesPinnedToReviewedVersions(t *testing.T) {
	t.Parallel()

	docs := decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", "cowrie", "deployment.yaml"))
	require.Len(t, docs, 1)
	pod := podSpecOf(t, docs[0])

	assert.Equal(t,
		"cowrie/cowrie:3.1.12@sha256:c1eb55a0c1786fb7e29dad77b51974c50ddc8363c6fbcc876cdcfbd79bedf284",
		singleContainerImage(t, docs[0]),
	)
	// busybox fica na linha stable (tag `stable` do Docker Hub = 1.36.1, mesmo
	// digest da 1.36); 1.37/1.38 sao a linha unstable upstream.
	inits := pod["initContainers"].([]any)
	require.Len(t, inits, 1)
	assert.Equal(t,
		"busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662",
		inits[0].(map[string]any)["image"],
	)
}
