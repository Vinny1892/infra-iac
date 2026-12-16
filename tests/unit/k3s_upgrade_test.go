//go:build unit

package unit

import (
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
)

// Roda tests/k3s_upgrade_test.sh dentro do `make test-unit`: pin do K3s
// consistente, sha256 do instalador e do binario, gates, janela 03:15-05:00Z,
// um node por chamada e rollback para a versao anterior pinada.
func TestK3sUpgradeScript(t *testing.T) {
	t.Parallel()
	_, filename, _, _ := runtime.Caller(0)
	script := filepath.Join(filepath.Dir(filepath.Dir(filename)), "k3s_upgrade_test.sh")
	out, err := exec.Command("bash", script).CombinedOutput()
	if err != nil {
		t.Fatalf("%s falhou: %v\n%s", script, err, out)
	}
	t.Logf("%s", out)
}
