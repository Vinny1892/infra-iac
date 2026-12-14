//go:build unit

package unit

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

// O vlsingle-vmks ficou 10 dias em ContainerCreating sem alerta porque a
// stack de alertas estava toda desligada. Estes testes impedem que a cobertura
// minima exigida pelo Vinicius (2026-12-14) seja removida ou desligada sem o CI
// reclamar.

type vmRuleDoc struct {
	Kind string `yaml:"kind"`
	Spec struct {
		Groups []struct {
			Name  string `yaml:"name"`
			Rules []struct {
				Alert       string            `yaml:"alert"`
				Expr        string            `yaml:"expr"`
				For         string            `yaml:"for"`
				Labels      map[string]string `yaml:"labels"`
				Annotations map[string]string `yaml:"annotations"`
			} `yaml:"rules"`
		} `yaml:"groups"`
	} `yaml:"spec"`
}

var requiredClusterHealthAlerts = []string{
	// pod Pending/ContainerCreating/ImagePullBackOff/CreateContainerConfigError > 15 min
	"PodStuckWaiting",
	"PodPendingTooLong",
	"PodCrashLooping",
	"ContainerRestartLoop",
	// Deployment/StatefulSet/DaemonSet com replicas indisponiveis
	"DeploymentReplicasUnavailable",
	"StatefulSetReplicasUnavailable",
	"DaemonSetPodsUnavailable",
	// PVC, VolumeAttachment, Longhorn
	"PersistentVolumeClaimPending",
	"VolumeAttachmentFailed",
	"LonghornVolumeDegraded",
	"LonghornVolumeFaulted",
	"LonghornVolumeNotAttachedWhileInUse",
	// ArgoCD Degraded/OutOfSync/Missing > 30 min
	"ArgoCDAppUnhealthy",
	"ArgoCDAppOutOfSync",
	// node
	"NodeNotReady",
	// backup
	"CronJobLastRunFailed",
	"BackupNoRecentSuccess",
	"LonghornBackupFailed",
	"BackupJobFailed",
	// VictoriaLogs (incidente vlsingle 04/12-14/12)
	"VictoriaLogsNoIngestion",
	"VictoriaLogsNotReady",
	"VlagentQueueGrowing",
	"VlagentDroppingLogs",
	// storageReserved do Longhorn fora do git (ver values/longhorn.yaml)
	"LonghornDiskReservationDrift",
}

func TestClusterHealthAlertRulesCoverRequiredFailures(t *testing.T) {
	t.Parallel()

	path := filepath.Join(ociArgoCDDir(t), "manifests", "monitoring", "vmrule-cluster-health.yaml")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var doc vmRuleDoc
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	if doc.Kind != "VMRule" {
		t.Fatalf("%s: kind %q, want VMRule", path, doc.Kind)
	}

	seen := map[string]bool{}
	for _, g := range doc.Spec.Groups {
		for _, r := range g.Rules {
			if r.Alert == "" {
				continue
			}
			if seen[r.Alert] {
				t.Errorf("alert %s declared twice", r.Alert)
			}
			seen[r.Alert] = true
			if strings.TrimSpace(r.Expr) == "" {
				t.Errorf("alert %s has empty expr", r.Alert)
			}
			if sev := r.Labels["severity"]; sev != "warning" && sev != "critical" {
				t.Errorf("alert %s: severity %q, want warning|critical (other values are not routed to Telegram)", r.Alert, sev)
			}
			if r.Annotations["summary"] == "" {
				t.Errorf("alert %s has no summary annotation", r.Alert)
			}
		}
	}
	for _, name := range requiredClusterHealthAlerts {
		if !seen[name] {
			t.Errorf("required alert %s is missing from %s", name, path)
		}
	}

	// Janelas pedidas explicitamente: 15 min para pod preso, 30 min para ArgoCD.
	wantFor := map[string]string{
		"PodStuckWaiting":    "15m",
		"PodPendingTooLong":  "15m",
		"ArgoCDAppUnhealthy": "30m",
		"ArgoCDAppOutOfSync": "30m",
	}
	for _, g := range doc.Spec.Groups {
		for _, r := range g.Rules {
			if want, ok := wantFor[r.Alert]; ok && r.For != want {
				t.Errorf("alert %s: for=%q, want %q", r.Alert, r.For, want)
			}
		}
	}

	// O caso real: ContainerCreating e CreateContainerConfigError tem de estar
	// no filtro de motivos do PodStuckWaiting.
	for _, g := range doc.Spec.Groups {
		for _, r := range g.Rules {
			if r.Alert != "PodStuckWaiting" {
				continue
			}
			for _, reason := range []string{"ContainerCreating", "ImagePullBackOff", "CreateContainerConfigError"} {
				if !strings.Contains(r.Expr, reason) {
					t.Errorf("PodStuckWaiting does not match reason %s", reason)
				}
			}
		}
	}
}

// Regra sem avaliador nao alerta: vmalert, alertmanager, vmagent e vmsingle
// precisam estar ligados nos values do chart.
func TestVictoriaMetricsAlertingStackEnabled(t *testing.T) {
	t.Parallel()

	path := filepath.Join(ociArgoCDDir(t), "values", "victoria-metrics.yaml")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var values map[string]any
	if err := yaml.Unmarshal(raw, &values); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	for _, component := range []string{"vmsingle", "vmagent", "vmalert", "alertmanager"} {
		section, ok := values[component].(map[string]any)
		if !ok {
			t.Errorf("%s: section %s missing", path, component)
			continue
		}
		if enabled, _ := section["enabled"].(bool); !enabled {
			t.Errorf("%s: %s.enabled must be true (without it no alert is ever evaluated or sent)", path, component)
		}
	}
	am, _ := values["alertmanager"].(map[string]any)
	spec, _ := am["spec"].(map[string]any)
	if v, _ := spec["disableNamespaceMatcher"].(bool); !v {
		t.Errorf("%s: alertmanager.spec.disableNamespaceMatcher must be true, or VMAlertmanagerConfig routes only match alerts from namespace monitoring", path)
	}
}
