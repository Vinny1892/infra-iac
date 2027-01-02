//go:build unit

package unit

import (
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

// TestRegulusZramCtl exercita o controlador de zram da Regulus (t_c0b5a66b) em
// fake root: swapoff so com MemAvailable >= usado+1536 MiB em 5 leituras de
// 60 s, aborto sem humano, e revert sem swapoff implicito. Sem root, sem swap.
func TestRegulusZramCtl(t *testing.T) {
	script, err := filepath.Abs("../regulus_zram_ctl_test.sh")
	require.NoError(t, err)
	out, err := exec.Command("bash", script).CombinedOutput()
	require.NoError(t, err, string(out))
}
