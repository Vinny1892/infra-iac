//go:build unit

package unit

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"gopkg.in/yaml.v3"
)

// Testes comportamentais do script do CronJob minecraft-longhorn-backup.
// O script real (extraido do YAML) roda contra um kubectl falso que simula o
// controller do Longhorn: snapshot de volume desanexado reporta status.error
// transitorio ate o volume anexar, e entao fica readyToUse.

type cronJobScriptDoc struct {
	Spec struct {
		JobTemplate struct {
			Spec struct {
				ActiveDeadlineSeconds int `yaml:"activeDeadlineSeconds"`
				Template              struct {
					Spec struct {
						Containers []struct {
							Name    string   `yaml:"name"`
							Command []string `yaml:"command"`
						} `yaml:"containers"`
					} `yaml:"spec"`
				} `yaml:"template"`
			} `yaml:"spec"`
		} `yaml:"jobTemplate"`
	} `yaml:"spec"`
}

func minecraftBackupCronJob(t *testing.T) cronJobScriptDoc {
	t.Helper()
	var doc cronJobScriptDoc
	if err := yaml.Unmarshal([]byte(readMinecraftManifest(t, "backup-cronjob.yaml")), &doc); err != nil {
		t.Fatalf("parse backup-cronjob.yaml: %v", err)
	}
	return doc
}

func minecraftBackupScript(t *testing.T) string {
	t.Helper()
	for _, c := range minecraftBackupCronJob(t).Spec.JobTemplate.Spec.Template.Spec.Containers {
		if c.Name == "backup" {
			if len(c.Command) != 3 || c.Command[0] != "/bin/sh" || c.Command[1] != "-ec" {
				t.Fatalf("backup container must run `/bin/sh -ec <script>`, got %q", c.Command[:min(2, len(c.Command))])
			}
			return c.Command[2]
		}
	}
	t.Fatal("backup container not found")
	return ""
}

// kubectl falso. Estado em $STATE:
//   snapshot_error_polls: quantos polls devolvem status.error antes de ficar pronto
//                         ("never" = nunca fica pronto, erro permanente)
//   backup_state:         estado final do Backup (Completed/Error)
//   existing:             snapshots ja existentes "nome ts volume" (para a varredura)
//   log:                  chamadas mutaveis (create/delete)
const fakeKubectl = `#!/bin/sh
set -e
S="$STATE"
args="$*"
case "$args" in
  *"get deploy minecraft"*) echo 0 ;;
  *"get backuptarget default"*) echo true ;;
  *"get pvc minecraft-data"*) echo pvc-mine ;;
  *"get snapshots.longhorn.io -l app.kubernetes.io/managed-by=minecraft-backup"*)
    cat "$S/existing" ;;
  *"create -f -"*)
    body="$(cat)"
    kind="$(printf '%s\n' "$body" | sed -n 's/^kind: //p')"
    name="$(printf '%s\n' "$body" | sed -n 's/^  name: //p')"
    echo "create $kind $name" >>"$S/log"
    ;;
  *"get snapshot/"*)
    n=$(cat "$S/polls" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" >"$S/polls"
    limit="$(cat "$S/snapshot_error_polls")"
    if [ "$limit" = never ] || [ "$n" -le "$limit" ]; then
      echo "false|failed to take snapshot because the volume engine pvc-mine-e-0 is not running. Waiting for the volume to be attached"
    else
      echo "true|"
    fi
    ;;
  *"get backup/"*) cat "$S/backup_state" ;;
  *"delete snapshot/"*)
    name="$(printf '%s\n' "$args" | sed -n 's/.*delete snapshot\/\([^ ]*\).*/\1/p')"
    echo "delete snapshot $name" >>"$S/log"
    ;;
  *) echo "fake kubectl: chamada inesperada: $args" >&2; exit 97 ;;
esac
`

type backupRun struct {
	exitCode int
	output   string
	log      []string
}

func runMinecraftBackupScript(t *testing.T, shell, snapshotErrorPolls, backupState, existing string) backupRun {
	t.Helper()
	dir := t.TempDir()
	bin := filepath.Join(dir, "bin")
	state := filepath.Join(dir, "state")
	for _, d := range []string{bin, state} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write := func(path, contents string, mode os.FileMode) {
		if err := os.WriteFile(path, []byte(contents), mode); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(bin, "kubectl"), fakeKubectl, 0o755)
	// Os loops de espera nao devem custar tempo real no teste.
	write(filepath.Join(bin, "sleep"), "#!/bin/sh\nexit 0\n", 0o755)
	write(filepath.Join(state, "snapshot_error_polls"), snapshotErrorPolls, 0o644)
	write(filepath.Join(state, "backup_state"), backupState, 0o644)
	write(filepath.Join(state, "existing"), existing, 0o644)
	write(filepath.Join(state, "log"), "", 0o644)

	shellArgs := strings.Fields(shell)
	// No ash do busybox `sleep` e builtin e ignora o stub do PATH; uma funcao
	// de shell tem precedencia sobre builtins em ambos os shells.
	script := "sleep() { :; }\n" + minecraftBackupScript(t)
	cmd := exec.Command(shellArgs[0], append(shellArgs[1:], "-ec", script)...)
	cmd.Env = append(os.Environ(), "PATH="+bin+":"+os.Getenv("PATH"), "STATE="+state)
	out, err := cmd.CombinedOutput()
	code := 0
	if err != nil {
		exitErr, ok := err.(*exec.ExitError)
		if !ok {
			t.Fatalf("run script: %v", err)
		}
		code = exitErr.ExitCode()
	}
	raw, _ := os.ReadFile(filepath.Join(state, "log"))
	var log []string
	for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		if line != "" {
			log = append(log, line)
		}
	}
	return backupRun{exitCode: code, output: string(out), log: log}
}

func backupShells(t *testing.T) []string {
	shells := []string{"sh"}
	// A imagem alpine/k8s usa o ash do busybox; testa nele quando disponivel.
	if _, err := exec.LookPath("busybox"); err == nil {
		shells = append(shells, "busybox sh")
	}
	return shells
}

func logHasPrefix(log []string, prefix string) []string {
	var hits []string
	for _, line := range log {
		if strings.HasPrefix(line, prefix) {
			hits = append(hits, line)
		}
	}
	return hits
}

func createdSnapshot(t *testing.T, run backupRun) string {
	t.Helper()
	hits := logHasPrefix(run.log, "create Snapshot ")
	if len(hits) != 1 {
		t.Fatalf("expected exactly one Snapshot created, log=%v output=%s", run.log, run.output)
	}
	return strings.TrimPrefix(hits[0], "create Snapshot ")
}

func TestMinecraftBackupToleratesTransientSnapshotErrorWhileVolumeAttaches(t *testing.T) {
	for _, shell := range backupShells(t) {
		t.Run(shell, func(t *testing.T) {
			run := runMinecraftBackupScript(t, shell, "8", "Completed", "")
			if run.exitCode != 0 {
				t.Fatalf("transient status.error while the volume attaches must not fail the backup (exit %d):\n%s", run.exitCode, run.output)
			}
			snapshot := createdSnapshot(t, run)
			if len(logHasPrefix(run.log, "create Backup "+snapshot)) != 1 {
				t.Errorf("expected Backup %s to be created, log=%v", snapshot, run.log)
			}
			if len(logHasPrefix(run.log, "delete snapshot "+snapshot)) != 1 {
				t.Errorf("expected own snapshot %s deleted once after Completed, log=%v", snapshot, run.log)
			}
		})
	}
}

func TestMinecraftBackupDeletesOwnSnapshotWhenSnapshotNeverBecomesReady(t *testing.T) {
	for _, shell := range backupShells(t) {
		t.Run(shell, func(t *testing.T) {
			run := runMinecraftBackupScript(t, shell, "never", "Completed", "")
			if run.exitCode == 0 {
				t.Fatalf("persistent snapshot error must fail the Job:\n%s", run.output)
			}
			snapshot := createdSnapshot(t, run)
			if len(logHasPrefix(run.log, "create Backup ")) != 0 {
				t.Errorf("no Backup may be created without a ready snapshot, log=%v", run.log)
			}
			if len(logHasPrefix(run.log, "delete snapshot "+snapshot)) != 1 {
				t.Errorf("failed run must delete the snapshot it created (%s), log=%v", snapshot, run.log)
			}
			if !strings.Contains(run.output, "Waiting for the volume to be attached") {
				t.Errorf("timeout message must surface the last Longhorn error:\n%s", run.output)
			}
		})
	}
}

func TestMinecraftBackupDeletesOwnSnapshotWhenBackupFails(t *testing.T) {
	for _, shell := range backupShells(t) {
		t.Run(shell, func(t *testing.T) {
			run := runMinecraftBackupScript(t, shell, "0", "Error", "")
			if run.exitCode == 0 {
				t.Fatalf("Backup in Error must fail the Job:\n%s", run.output)
			}
			snapshot := createdSnapshot(t, run)
			if len(logHasPrefix(run.log, "delete snapshot "+snapshot)) != 1 {
				t.Errorf("failed run must delete the snapshot it created (%s), log=%v", snapshot, run.log)
			}
		})
	}
}

func TestMinecraftBackupSweepsOnlyStaleOwnSnapshotsOfMinecraftVolume(t *testing.T) {
	old := time.Now().UTC().Add(-26 * time.Hour).Format(time.RFC3339)
	recent := time.Now().UTC().Add(-30 * time.Minute).Format(time.RFC3339)
	existing := strings.Join([]string{
		"minecraft-20261210t223628z " + old + " pvc-mine",
		"minecraft-20261211t111502z " + old + " pvc-mine",
		// Pode ser de um Job concorrente ainda fazendo upload.
		"minecraft-recent " + recent + " pvc-mine",
		// Outro volume: nunca e tocado.
		"minecraft-other " + old + " pvc-other",
	}, "\n") + "\n"
	for _, shell := range backupShells(t) {
		t.Run(shell, func(t *testing.T) {
			run := runMinecraftBackupScript(t, shell, "0", "Completed", existing)
			if run.exitCode != 0 {
				t.Fatalf("backup must succeed (exit %d):\n%s", run.exitCode, run.output)
			}
			for _, name := range []string{"minecraft-20261210t223628z", "minecraft-20261211t111502z"} {
				if len(logHasPrefix(run.log, "delete snapshot "+name)) != 1 {
					t.Errorf("stale orphan %s from a previous failed run must be swept, log=%v", name, run.log)
				}
			}
			for _, name := range []string{"minecraft-recent", "minecraft-other"} {
				if len(logHasPrefix(run.log, "delete snapshot "+name)) != 0 {
					t.Errorf("%s must not be swept, log=%v", name, run.log)
				}
			}
		})
	}
}

func TestMinecraftBackupJobHasDeadlineShorterThanSweepAge(t *testing.T) {
	deadline := minecraftBackupCronJob(t).Spec.JobTemplate.Spec.ActiveDeadlineSeconds
	// A varredura so apaga snapshots com mais de 3h; nenhum Job pode viver
	// tanto, senao a varredura poderia apagar o snapshot de um upload ativo.
	if deadline <= 0 || deadline >= 3*3600 {
		t.Fatalf("activeDeadlineSeconds must be set and < 10800, got %d", deadline)
	}
	if !strings.Contains(minecraftBackupScript(t), "10800") {
		t.Error("sweep age (10800s) must be stated in the script")
	}
}
