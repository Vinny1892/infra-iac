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

// Executa bastion_plan_guard com `tg` falso: plan acusa mudanca (rc=2) e o
// `show -json` segue o modo pedido. A guarda roda sob `|| brc=$?` (errexit
// desligado), entao qualquer falha precisa matar o script, senao --yes
// seguiria direto para o apply.
func runBastionGuard(t *testing.T, showMode string) (string, error) {
	t.Helper()
	cmd := exec.Command("bash", "-c", `
set -euo pipefail
export OCI_OWNER_APPLY_LIB_ONLY=1
SCRIPT="$0" SHOW_MODE="$1"
set --
source "$SCRIPT"
one='{"resource_changes":[{"address":"oci_bastion_bastion.this","change":{"actions":["create"]}}]}'
two='{"resource_changes":[{"address":"oci_bastion_bastion.this","change":{"actions":["create"]}},{"address":"oci_bastion_bastion.this2","change":{"actions":["create"]}}]}'
upd='{"resource_changes":[{"address":"oci_bastion_bastion.this","change":{"actions":["update"]}}]}'
tg() {
  case "$2" in
    plan) return 2 ;;
    show)
      case "$SHOW_MODE" in
        one) printf '%s\n' "$one" ;;
        two) printf '%s\n' "$two" ;;
        update) printf '%s\n' "$upd" ;;
        fail) return 1 ;;
        garbage) printf 'INFO terragrunt: lendo config\n' ;;
        no-changes-key) printf '%s\n' '{"format_version":"1.2"}' ;;
      esac ;;
    *) return 99 ;;
  esac
}
brc=0
bastion_plan_guard || brc=$?
echo "BRC=$brc"
`, filepath.Join(repoRoot(t), ownerApplyEntrypoint), showMode)
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func TestOCIOwnerApplyBastionGuardAcceptsOnlyOneCreate(t *testing.T) {
	t.Parallel()
	out, err := runBastionGuard(t, "one")
	require.NoError(t, err, "1 create do Bastion deve passar: %s", out)
	assert.Contains(t, out, "BRC=2")
}

func TestOCIOwnerApplyBastionGuardFailsClosed(t *testing.T) {
	t.Parallel()
	for _, mode := range []string{"two", "update", "fail", "garbage", "no-changes-key"} {
		mode := mode
		t.Run(mode, func(t *testing.T) {
			t.Parallel()
			out, err := runBastionGuard(t, mode)
			require.Error(t, err, "guarda do Bastion (%s) precisa abortar: %s", mode, out)
			assert.NotContains(t, out, "BRC=", "a guarda nao pode retornar para o fluxo de apply (%s)", mode)
			assert.Contains(t, out, "nada aplicado")
		})
	}
}

// A prova do passo 5 nao usa o get-kubeconfig.sh legado nem desliga a
// verificacao de host key.
func TestOCIOwnerApplyAdminProofChecksHostKeys(t *testing.T) {
	t.Parallel()
	script, err := os.ReadFile(filepath.Join(repoRoot(t), ownerApplyEntrypoint))
	require.NoError(t, err)
	s := string(script)
	assert.NotContains(t, s, "StrictHostKeyChecking=no")
	assert.NotContains(t, s, `bash "$GET_KUBECONFIG"`)
	assert.Contains(t, s, `UserKnownHostsFile="$WORK_DIR/known_hosts"`)
}
