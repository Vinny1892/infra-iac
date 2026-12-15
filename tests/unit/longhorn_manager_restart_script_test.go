//go:build unit

package unit

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Testes comportamentais do Job longhorn-manager-restart-wrfvl-t5b159b89: o
// script real (extraido do YAML) roda contra um kubectl falso. O que importa
// e que ele so apaga o pod alvo quando e seguro, e que falha alto quando o
// DaemonSet nao volta.

const fakeRestartKubectl = `#!/bin/sh
S="$STATE"
args="$*"
case "$args" in
  *"get backuptarget default"*) cat "$S/poll" ;;
  *"get daemonset longhorn-manager"*)
    if [ -f "$S/deleted" ] && [ -f "$S/ds_after" ]; then cat "$S/ds_after"; else echo "2 2 2"; fi ;;
  *"get pod longhorn-manager-wrfvl"*)
    if [ -f "$S/deleted" ] || [ ! -s "$S/node" ]; then
      echo 'Error from server (NotFound): pods "longhorn-manager-wrfvl" not found' >&2; exit 1
    fi
    case "$args" in *jsonpath*) cat "$S/node" ;; *) echo pod ;; esac ;;
  *"delete pod longhorn-manager-wrfvl"*) echo "delete pod longhorn-manager-wrfvl" >>"$S/log"; touch "$S/deleted" ;;
  *) echo "fake kubectl: chamada inesperada: $args" >&2; exit 97 ;;
esac
`

func restartJobScript(t *testing.T) string {
	t.Helper()
	docs := lhBackupConfigDocs(t, "restart-danebola-manager.yaml")
	jobs := docsByKind(docs, "Job")
	require.Len(t, jobs, 1)
	cmd := strList(podSpecOf(t, jobs[0])["containers"].([]any)[0].(map[string]any)["command"])
	require.Len(t, cmd, 3)
	require.Equal(t, []string{"/bin/sh", "-ec"}, cmd[:2])
	return cmd[2]
}

type restartRun struct {
	exit   int
	output string
	log    string
}

func runRestartScript(t *testing.T, poll, node, dsAfter string) restartRun {
	t.Helper()
	dir := t.TempDir()
	bin, state := filepath.Join(dir, "bin"), filepath.Join(dir, "state")
	require.NoError(t, os.MkdirAll(bin, 0o755))
	require.NoError(t, os.MkdirAll(state, 0o755))
	write := func(p, c string, m os.FileMode) { require.NoError(t, os.WriteFile(p, []byte(c), m)) }
	write(filepath.Join(bin, "kubectl"), fakeRestartKubectl, 0o755)
	write(filepath.Join(bin, "sleep"), "#!/bin/sh\nexit 0\n", 0o755) // sem esperas reais
	write(filepath.Join(state, "poll"), poll, 0o644)
	write(filepath.Join(state, "node"), node, 0o644)
	if dsAfter != "" {
		write(filepath.Join(state, "ds_after"), dsAfter, 0o644)
	}
	cmd := exec.Command("/bin/sh", "-ec", restartJobScript(t))
	cmd.Env = append(os.Environ(), "PATH="+bin+":"+os.Getenv("PATH"), "STATE="+state)
	out, _ := cmd.CombinedOutput()
	log, _ := os.ReadFile(filepath.Join(state, "log"))
	return restartRun{exit: cmd.ProcessState.ExitCode(), output: string(out), log: string(log)}
}

func TestLonghornManagerRestartScript(t *testing.T) {
	t.Parallel()
	const deleted = "delete pod longhorn-manager-wrfvl\n"

	t.Run("happy path restarts only the danebola pod and waits 2/2", func(t *testing.T) {
		r := runRestartScript(t, "0s", "danebola-vnic", "")
		assert.Equal(t, 0, r.exit, r.output)
		assert.Equal(t, deleted, r.log)
		assert.Contains(t, r.output, "OK: longhorn-manager-wrfvl reiniciado")
	})
	t.Run("refuses while a poll timer would be recreated", func(t *testing.T) {
		r := runRestartScript(t, "6h0m0s", "danebola-vnic", "")
		assert.Equal(t, 1, r.exit, r.output)
		assert.Empty(t, r.log)
	})
	t.Run("rebuilt cluster without the pod is a clean no-op", func(t *testing.T) {
		r := runRestartScript(t, "0s", "", "")
		assert.Equal(t, 0, r.exit, r.output)
		assert.Empty(t, r.log)
		assert.Contains(t, r.output, "nao ha timer orfao")
	})
	t.Run("refuses if the pod is on another node", func(t *testing.T) {
		r := runRestartScript(t, "0s", "vm-regulus-vnic", "")
		assert.Equal(t, 1, r.exit, r.output)
		assert.Empty(t, r.log)
	})
	t.Run("fails loudly if the DaemonSet does not come back", func(t *testing.T) {
		r := runRestartScript(t, "0s", "danebola-vnic", "2 1 1")
		assert.Equal(t, 1, r.exit, r.output)
		assert.Equal(t, deleted, r.log)
		assert.True(t, strings.Contains(r.output, "nao voltou a 2/2"), r.output)
	})
}
