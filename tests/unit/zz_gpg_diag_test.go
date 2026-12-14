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
printf '#!/usr/bin/env bash\ncase "$2" in */private_key) cat %s/priv.asc ;; */passphrase) printf "%%s\\n" pw-teste ;; esac\n' $R >$R/op; chmod +x $R/op
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --quick-gen-key "t <t@x.invalid>" ed25519 sign never >/dev/null 2>&1
F=$(gpg --homedir $A --batch --with-colons --list-keys | awk -F: '/^fpr:/{print $10; exit}')
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --quick-add-key $F cv25519 encr never >/dev/null 2>&1
gpg --homedir $A --batch --armor --export $F >$R/pub.asc
gpg --homedir $A --batch --pinentry-mode loopback --passphrase $P --armor --export-secret-keys $F >$R/priv.asc
echo segredo | gpg --homedir $A --batch --trust-model always -r $F --encrypt >$R/m.gpg
$R/op read x/passphrase | od -c | head -2
try() {
  local n=$1 imp=$2 dec=$3 B=$R/$1; mkdir -m700 $B; echo "== $n"
  export GNUPGHOME=$B
  gpg --batch --quiet --import $R/pub.asc 2>/dev/null
  case $imp in
    opfd) $R/op read x/private_key | gpg --batch --quiet --pinentry-mode loopback --passphrase-fd 3 --import 3< <($R/op read x/passphrase) ;;
    pfd) $R/op read x/private_key | gpg --batch --quiet --pinentry-mode loopback --passphrase-fd 3 --import 3< <(printf '%s\n' $P) ;;
    file) $R/op read x/passphrase >$B/pp; $R/op read x/private_key | gpg --batch --quiet --pinentry-mode loopback --passphrase-file $B/pp --import ;;
    plain) $R/op read x/private_key | gpg --batch --quiet --import ;;
  esac
  echo "import rc=$?"
  case $dec in
    opfd) timeout 20 gpg --batch --quiet --no-tty --pinentry-mode loopback --passphrase-fd 3 --decrypt $R/m.gpg 3< <($R/op read x/passphrase) ;;
    pfd) timeout 20 gpg --batch --quiet --no-tty --pinentry-mode loopback --passphrase-fd 3 --decrypt $R/m.gpg 3< <(printf '%s\n' $P) ;;
    file) $R/op read x/passphrase >$B/pp; timeout 20 gpg --batch --quiet --no-tty --pinentry-mode loopback --passphrase-file $B/pp --decrypt $R/m.gpg ;;
  esac
  echo "decrypt rc=$?"
  gpgconf --kill gpg-agent; unset GNUPGHOME
}
try v5-opfd-opfd opfd opfd
try v6-pfd-pfd pfd pfd
try v7-file-file file file
try v8-plain-file plain file
try v9-plain-opfd plain opfd
try v10-opfd-file opfd file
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
