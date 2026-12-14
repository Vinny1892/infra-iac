//go:build unit

package unit

// TEMPORARIO: diagnostico do gpg no runner (ubuntu-26.04). Remover antes do merge.

import (
	"os"
	"os/exec"
	"testing"
)

const gpgDiag = `
set -u
R=$(mktemp -d /tmp/gd.XXXXXX); A=$R/a; mkdir -m700 $A
P=pw-teste
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --quick-gen-key "t <t@x.invalid>" ed25519 sign never >/dev/null 2>&1
F=$(gpg --homedir $A --batch --with-colons --list-keys | awk -F: '/^fpr:/{print $10; exit}')
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --quick-add-key $F cv25519 encr never >/dev/null 2>&1
gpg --homedir $A --batch --armor --export $F >$R/pub.asc
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --armor --export-secret-keys $F >$R/priv.asc
echo segredo | gpg --homedir $A --batch --trust-model always -r $F --encrypt >$R/m.gpg
dec() { timeout 20 gpg --homedir $1 --batch --quiet --no-tty --pinentry-mode loopback --passphrase-fd 3 --decrypt $R/m.gpg 3< <(printf '%s\n' $P) 2>&1; echo "decrypt rc=$?"; }
pub() { gpg --homedir $1 --batch --quiet --import $R/pub.asc 2>/dev/null; }
lp() { gpg --homedir $1 --batch --list-packets $R/m.gpg >/dev/null 2>&1; echo "list-packets rc=$?"; }
privstdin() { cat $R/priv.asc | gpg --homedir $1 --batch --quiet --pinentry-mode loopback --passphrase-fd 3 --import 3< <(printf '%s\n' $P); echo "import rc=$?"; }
run() { local B=$R/$1; mkdir -m700 $B; echo "== $1"; shift; for s in "$@"; do $s $B; done; dec $B; gpgconf --homedir $B --kill gpg-agent; }
run v1-stdin privstdin
run v2-pub-stdin pub privstdin
run v3-pub-lp-stdin pub lp privstdin
run v4-pub-lp-pub-stdin pub lp pub privstdin
gpgconf --homedir $A --kill gpg-agent
`

func TestZZGpgDiag(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") == "" {
		t.Skip("so no CI")
	}
	out, err := exec.Command("bash", "-c", gpgDiag).CombinedOutput()
	t.Logf("err=%v\n%s", err, out)
	t.Fail()
}
