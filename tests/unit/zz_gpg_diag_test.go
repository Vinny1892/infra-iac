//go:build unit

package unit

// TEMPORARIO: diagnostico do gpg no runner (ubuntu-26.04). Remover antes do merge.

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestZZGpgDiag(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") == "" {
		t.Skip("so no CI")
	}
	e := newMercurioBackupEnv(t)
	out, err := e.run(t, nil, "backup")
	t.Logf("backup err=%v", err)
	cmd := exec.Command("bash", "-c", `"$1" read "op://Lab-IAC/AI Memory Backup GPG/passphrase" | od -c | head -3; env | grep -E '^(TEST_|GNUPG|GPG_|OP_)' | cut -c1-40; which -a op gpg gpg-agent`, "_", filepath.Join(e.root, "bin", "op"))
	cmd.Env = append(os.Environ(), "TEST_PASSPHRASE=pw-teste", "TEST_KEYS="+e.keys)
	o2, _ := cmd.CombinedOutput()
	t.Logf("op:\n%s", o2)
	out, err = e.run(t, []string{"SHELLOPTS=xtrace"}, "verify")
	t.Logf("verify err=%v\n%s", err, out)
	t.Fail()
}
