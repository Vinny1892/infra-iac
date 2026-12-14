//go:build unit

package unit

import (
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Timer orfao do BackupTarget (t_de724076 -> t_5b159b89).
//
// longhorn-manager v1.12.1 (e v1.12.2/v1.13.1) retorna em `!isResponsible`
// antes do stopTimer: o manager que perde a posse do BackupTarget mantem o
// BackupStoreTimer antigo para sempre. Com o timer de 5m que sobrou da config
// S3, isso dava ~160 requisicoes OCI a cada 5 min (1,38 M/mes, 27x a franquia).
// A correcao: nenhum timer em memoria (pollInterval 0s) e a cadencia de 6h
// vinda de um CronJob que so toca spec.syncRequestedAt.

const lhBackupConfigDir = "longhorn-backup-config"

func lhBackupConfigDocs(t *testing.T, file string) []map[string]any {
	t.Helper()
	return decodeYAMLDocs(t, k3sPath(t, "argocd", "manifests", lhBackupConfigDir, file))
}

func docsByKind(docs []map[string]any, kind string) []map[string]any {
	var out []map[string]any
	for _, d := range docs {
		if d["kind"] == kind {
			out = append(out, d)
		}
	}
	return out
}

func strList(v any) []string {
	items, _ := v.([]any)
	out := make([]string, 0, len(items))
	for _, i := range items {
		out = append(out, i.(string))
	}
	return out
}

func nested(t *testing.T, doc map[string]any, path ...string) map[string]any {
	t.Helper()
	cur := doc
	for _, p := range path {
		next, ok := cur[p].(map[string]any)
		require.True(t, ok, "campo %s ausente", strings.Join(path, "."))
		cur = next
	}
	return cur
}

func podSpecOf(t *testing.T, doc map[string]any) map[string]any {
	t.Helper()
	if doc["kind"] == "CronJob" {
		return nested(t, doc, "spec", "jobTemplate", "spec", "template", "spec")
	}
	return nested(t, doc, "spec", "template", "spec")
}

func containerScript(t *testing.T, podSpec map[string]any) string {
	t.Helper()
	containers := podSpec["containers"].([]any)
	require.Len(t, containers, 1)
	c := containers[0].(map[string]any)
	return strings.Join(strList(c["command"]), "\n")
}

// Toda regra da Role precisa ser nominal: nada de list/watch/create nem
// recurso generico. Devolve "grupo/recurso" -> verbos ordenados.
func nominalRules(t *testing.T, role map[string]any) map[string][]string {
	t.Helper()
	out := map[string][]string{}
	for _, raw := range role["rules"].([]any) {
		rule := raw.(map[string]any)
		names := strList(rule["resourceNames"])
		require.Len(t, names, 1, "Role %v: toda regra precisa de exatamente um resourceName", role["metadata"])
		for _, g := range strList(rule["apiGroups"]) {
			for _, r := range strList(rule["resources"]) {
				verbs := strList(rule["verbs"])
				sort.Strings(verbs)
				out[g+"/"+r+"/"+names[0]] = verbs
			}
		}
	}
	return out
}

func TestLonghornBackupTargetHasNoInMemoryTimer(t *testing.T) {
	t.Parallel()
	docs := lhBackupConfigDocs(t, "backup-target.yaml")
	require.Len(t, docs, 1)
	spec := docs[0]["spec"].(map[string]any)
	assert.Equal(t, "0s", spec["pollInterval"],
		"qualquer pollInterval > 0 cria BackupStoreTimer em memoria; na troca de owner ele fica orfao (bug upstream)")
	_, hasSync := spec["syncRequestedAt"]
	assert.False(t, hasSync, "syncRequestedAt e do CronJob/deploy.sh; no git o selfHeal brigaria com ele")
}

func TestLonghornBackupTargetSyncCronJobEverySixHours(t *testing.T) {
	t.Parallel()
	docs := lhBackupConfigDocs(t, "backup-target-sync.yaml")
	crons := docsByKind(docs, "CronJob")
	require.Len(t, crons, 1)
	cron := crons[0]
	spec := cron["spec"].(map[string]any)

	assert.Equal(t, "longhorn-system", nested(t, cron, "metadata")["namespace"])
	assert.Equal(t, "0 */6 * * *", spec["schedule"], "6h preserva a cadencia anterior (~19 mil req/mes)")
	assert.Equal(t, "Etc/UTC", spec["timeZone"])
	assert.Equal(t, "Forbid", spec["concurrencyPolicy"])

	pod := podSpecOf(t, cron)
	assert.Equal(t, "longhorn-backuptarget-sync", pod["serviceAccountName"])
	assert.Equal(t, "Never", pod["restartPolicy"])
	script := containerScript(t, pod)
	assert.Contains(t, script, "patch backuptarget default --type=merge")
	assert.Contains(t, script, "syncRequestedAt")
	for _, forbidden := range []string{"delete", "pollInterval\\\":", "backupTargetURL", "credentialSecret"} {
		assert.NotContains(t, script, forbidden, "o CronJob so pede sync; nunca reconfigura nem apaga")
	}
	assertHardenedPod(t, pod)
}

func TestLonghornBackupTargetSyncRBACOnlyTouchesDefaultCR(t *testing.T) {
	t.Parallel()
	docs := lhBackupConfigDocs(t, "backup-target-sync.yaml")
	roles := docsByKind(docs, "Role")
	require.Len(t, roles, 1)
	assert.Empty(t, docsByKind(docs, "ClusterRole"))
	assert.Empty(t, docsByKind(docs, "ClusterRoleBinding"))

	rules := nominalRules(t, roles[0])
	assert.Equal(t, map[string][]string{
		"longhorn.io/backuptargets/default": {"get", "patch"},
	}, rules)

	bindings := docsByKind(docs, "RoleBinding")
	require.Len(t, bindings, 1)
	subjects := bindings[0]["subjects"].([]any)
	require.Len(t, subjects, 1)
	assert.Equal(t, "longhorn-backuptarget-sync", subjects[0].(map[string]any)["name"])
}

func TestLonghornManagerRestartJobIsOneShotAndNominal(t *testing.T) {
	t.Parallel()
	docs := lhBackupConfigDocs(t, "restart-danebola-manager.yaml")
	assert.Empty(t, docsByKind(docs, "ClusterRole"))
	assert.Empty(t, docsByKind(docs, "ClusterRoleBinding"))

	jobs := docsByKind(docs, "Job")
	require.Len(t, jobs, 1)
	job := jobs[0]
	meta := nested(t, job, "metadata")
	assert.Equal(t, "longhorn-manager-restart-wrfvl-t5b159b89", meta["name"], "nome fixo e auditavel")
	annotations, _ := meta["annotations"].(map[string]any)
	for k := range annotations {
		assert.NotContains(t, k, "hook", "hook reroda a cada sync; o restart e one-shot")
	}
	assert.Equal(t, "1", annotations["argocd.argoproj.io/sync-wave"],
		"so depois do BackupTarget (wave 0) com pollInterval 0s; antes disso o restart nao impede novo timer")

	spec := job["spec"].(map[string]any)
	_, hasTTL := spec["ttlSecondsAfterFinished"]
	assert.False(t, hasTTL, "TTL apagaria o Job e o selfHeal o recriaria: restart em loop")
	assert.Equal(t, 0, spec["backoffLimit"])

	pod := podSpecOf(t, job)
	assert.Equal(t, "longhorn-manager-restart", pod["serviceAccountName"])
	script := containerScript(t, pod)
	assert.Contains(t, script, `POD=longhorn-manager-wrfvl`)
	assert.Contains(t, script, `NODE=danebola-vnic`)
	assert.Contains(t, script, `"$poll" != "0s"`, "recusa reiniciar enquanto o pollInterval criar timer")
	for _, forbidden := range []string{"instance-manager", "engine", "volume", "pvc", "replica", "rollout restart", "delete backup"} {
		assert.NotContains(t, strings.ToLower(script), forbidden, "restart toca so o longhorn-manager da danebola")
	}
	assertHardenedPod(t, pod)

	roles := docsByKind(docs, "Role")
	require.Len(t, roles, 1)
	assert.Equal(t, map[string][]string{
		"/pods/longhorn-manager-wrfvl":      {"delete", "get"},
		"apps/daemonsets/longhorn-manager":  {"get"},
		"longhorn.io/backuptargets/default": {"get"},
	}, nominalRules(t, roles[0]), "token so apaga o pod com o timer orfao, nada mais")
}

func assertHardenedPod(t *testing.T, pod map[string]any) {
	t.Helper()
	psc := pod["securityContext"].(map[string]any)
	assert.Equal(t, true, psc["runAsNonRoot"])
	assert.Equal(t, "RuntimeDefault", psc["seccompProfile"].(map[string]any)["type"])
	c := pod["containers"].([]any)[0].(map[string]any)
	assert.Contains(t, c["image"], "@sha256:", "imagem por digest (M8a)")
	sc := c["securityContext"].(map[string]any)
	assert.Equal(t, false, sc["allowPrivilegeEscalation"])
	assert.Equal(t, true, sc["readOnlyRootFilesystem"])
	assert.Equal(t, []string{"ALL"}, strList(sc["capabilities"].(map[string]any)["drop"]))
	_, hasLimits := c["resources"].(map[string]any)["limits"]
	assert.True(t, hasLimits)
}

func TestLonghornBackupConfigAppStillDoesNotPrune(t *testing.T) {
	t.Parallel()
	// O rollback documentado depende disto: reverter o PR nao apaga nada
	// sozinho; a remocao do CronJob/RBAC e um sync com prune explicito.
	docs := decodeYAMLDocs(t, filepath.Join(k3sPath(t, "argocd", "apps"), "longhorn-backup-config.yaml"))
	require.Len(t, docs, 1)
	auto := nested(t, docs[0], "spec", "syncPolicy", "automated")
	assert.Equal(t, false, auto["prune"])
}
