//go:build unit

package unit

import (
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
)

// Roda tests/oci_bootstrap_hardening_test.sh dentro do `make test-unit`, para
// que o CI cubra o hardening do bootstrap OCI (host keys, sha256 do instalador,
// kubeconfig 600 persistente no ExecStart do k3s e baseline pos-boot).
func TestOCIBootstrapHardeningScript(t *testing.T) {
	t.Parallel()
	_, filename, _, _ := runtime.Caller(0)
	script := filepath.Join(filepath.Dir(filepath.Dir(filename)), "oci_bootstrap_hardening_test.sh")
	out, err := exec.Command("bash", script).CombinedOutput()
	if err != nil {
		t.Fatalf("%s falhou: %v\n%s", script, err, out)
	}
	t.Logf("%s", out)
}
