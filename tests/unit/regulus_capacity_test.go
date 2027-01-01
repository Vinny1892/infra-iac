//go:build unit

package unit

import (
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

// TestRegulusCapacityScripts roda a suite offline (Python + bash -n) do runner
// de capacidade da Regulus (t_c0b5a66b). Nao toca rede nem host.
func TestRegulusCapacityScripts(t *testing.T) {
	script, err := filepath.Abs("../regulus_capacity_test.sh")
	require.NoError(t, err)
	out, err := exec.Command("bash", script).CombinedOutput()
	require.NoError(t, err, string(out))
}
