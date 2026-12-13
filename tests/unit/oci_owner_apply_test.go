//go:build unit

package unit

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

const ownerApplyEntrypoint = "scripts/oci-owner-apply.sh"

// Saida real do OCI CLI 3.76 para `bastion session create-port-forwarding
// --wait-for-state SUCCEEDED`: o work request, nao a sessao. O id da sessao
// vem em .data.resources[].identifier.
const bastionSessionWorkRequest = `{"data":{"id":"ocid1.bastionworkrequest.oc1..wr","status":"SUCCEEDED","resources":[{"entity-type":"SessionResource","action-type":"CREATED","identifier":"ocid1.bastionsession.oc1..sess"}]}}`

// Executa open_tunnel com oci/ssh falsos. O tunel local nunca abre (nao ha
// listener), entao o caminho feliz termina em "tunel ... nao abriu" depois
// de extrair o id e esperar a sessao ACTIVE.
func runOpenTunnel(t *testing.T, createOut, sessionState string) (string, error, string) {
	t.Helper()
	calls := filepath.Join(t.TempDir(), "calls")
	cmd := exec.Command("bash", "-c", `
set -euo pipefail
export OCI_OWNER_APPLY_LIB_ONLY=1
SCRIPT="$0" CALLS="$1" CREATE_OUT="$2" SESSION_STATE="$3"
set --
source "$SCRIPT"
sleep() { :; }
oci_cli() {
  echo "OCI $*" >>"$CALLS"
  case "$*" in
    *"session create-port-forwarding"*) printf '%s' "$CREATE_OUT" ;;
    *"session get"*) printf '{"data":{"lifecycle-state":"%s"}}' "$SESSION_STATE" ;;
    *"session delete"*) return 0 ;;
    *) return 99 ;;
  esac
}
ssh() { echo "SSH $*" >>"$CALLS"; }
open_tunnel ocid1.bastion.oc1..b 10.20.1.10 62222 1
`, filepath.Join(repoRoot(t), ownerApplyEntrypoint), calls, createOut, sessionState)
	out, err := cmd.CombinedOutput()
	log, _ := os.ReadFile(calls)
	return string(out), err, string(log)
}

func TestOCIOwnerApplyBastionSessionUsesWorkRequestState(t *testing.T) {
	t.Parallel()
	out, err, calls := runOpenTunnel(t, bastionSessionWorkRequest, "ACTIVE")
	require.Error(t, err, "sem listener local o tunel nao abre: %s", out)
	assert.Contains(t, out, "tunel do Bastion para a porta 62222 nao abriu",
		"deve passar da extracao do id e da espera ACTIVE: %s", out)
	assert.Contains(t, calls, "--wait-for-state SUCCEEDED")
	assert.NotContains(t, calls, "--wait-for-state ACTIVE", "ACTIVE nao e estado de work request no OCI CLI")
	assert.Contains(t, calls, "session get --session-id ocid1.bastionsession.oc1..sess")
	assert.Contains(t, calls, "SSH ")
	assert.Contains(t, calls, "IdentitiesOnly=yes", "sem IdentitiesOnly o Bastion recusa por excesso de chaves do agente")
	assert.Contains(t, calls, "ocid1.bastionsession.oc1..sess@host.bastion")
	assert.Contains(t, calls, "session delete --session-id ocid1.bastionsession.oc1..sess",
		"trap precisa apagar a sessao criada")
}

func TestOCIOwnerApplyBastionSessionFailsClosed(t *testing.T) {
	t.Parallel()
	cases := map[string]struct {
		createOut, state, want string
	}{
		"usage-text":   {"Usage: oci bastion session create-port-forwarding", "ACTIVE", "sessao do Bastion sem id"},
		"no-session":   {`{"data":{"status":"SUCCEEDED","resources":[]}}`, "ACTIVE", "sessao do Bastion sem id"},
		"wr-failed":    {`{"data":{"status":"FAILED","resources":[{"entity-type":"SessionResource","identifier":"ocid1.bastionsession.oc1..sess"}]}}`, "ACTIVE", "nao terminou em SUCCEEDED"},
		"never-active": {bastionSessionWorkRequest, "CREATING", "nao ficou ACTIVE"},
	}
	for name, c := range cases {
		name, c := name, c
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			out, err, calls := runOpenTunnel(t, c.createOut, c.state)
			require.Error(t, err, "%s precisa abortar: %s", name, out)
			assert.Contains(t, out, c.want)
			assert.NotContains(t, calls, "SSH ", "nao abre tunel sem sessao ACTIVE valida")
		})
	}
}
