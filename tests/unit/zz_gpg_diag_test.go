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
gpg --version | head -2
R=$(mktemp -d /tmp/gd.XXXXXX); A=$R/a; mkdir -m700 $A
P=pw-teste
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --quick-gen-key "t <t@x.invalid>" ed25519 sign never 2>&1 | tail -1
F=$(gpg --homedir $A --batch --with-colons --list-keys | awk -F: '/^fpr:/{print $10; exit}')
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --quick-add-key $F cv25519 encr never 2>&1 | tail -1
gpg --homedir $A --batch --armor --export $F >$R/pub.asc
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --armor --export-secret-keys $F >$R/priv.asc
echo segredo | gpg --homedir $A --batch --trust-model always -r $F --encrypt >$R/m.gpg
try() {
  local name=$1 B=$R/$1; mkdir -m700 $B; shift
  echo "== $name"
  "$@"
  timeout 20 gpg --homedir $B --batch --no-tty --pinentry-mode loopback --passphrase-fd 3 --decrypt $R/m.gpg 3< <(printf '%s\n' $P) 2>&1
  echo "decrypt rc=$?"
  gpgconf --homedir $B --kill gpg-agent
}
imp_fd() { gpg --homedir $R/fd --batch --pinentry-mode loopback --passphrase-fd 3 --import $R/priv.asc 3< <(printf '%s\n' $P) 2>&1; echo "import rc=$?"; }
imp_plain() { gpg --homedir $R/plain --batch --import $R/priv.asc 2>&1; echo "import rc=$?"; }
imp_file() { printf '%s\n' $P >$R/pp; gpg --homedir $R/file --batch --pinentry-mode loopback --passphrase-file $R/pp --import $R/priv.asc 2>&1; echo "import rc=$?"; }
try fd imp_fd
try plain imp_plain
try file imp_file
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
