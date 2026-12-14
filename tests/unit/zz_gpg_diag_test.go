//go:build unit

package unit

// TEMPORARIO: diagnostico do gpg no runner (ubuntu-26.04). Remover antes do merge.

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

const gpgDiag2 = `
set -u
K=$1; OBJ=$2; P=pw-teste
H=$(mktemp -d /tmp/gh.XXXXXX); chmod 700 $H; export GNUPGHOME=$H
head -c 300 $K/private.asc | head -5
gpg --batch --list-packets $K/private.asc 2>&1 | grep -E 'secret|protect|s2k|keyid|algo' | head -12
gpg --batch --quiet --import $K/pub.asc
gpg --batch --pinentry-mode loopback --passphrase-fd 3 --import $K/private.asc 3< <(printf '%s\n' $P); echo "import rc=$?"
gpg --batch --with-colons --list-secret-keys | grep -E '^(sec|ssb)' | cut -d: -f1,5,12,15
echo "== objeto do script"
timeout 20 gpg --batch --quiet --no-tty --pinentry-mode loopback --passphrase-fd 3 --decrypt $OBJ 3< <(printf '%s\n' $P) | head -c 20 | od -c | head -1; echo "rc=${PIPESTATUS[0]}"
echo "== mensagem nova"
echo segredo | gpg --batch --trust-model always -r $(gpg --with-colons --list-keys | awk -F: '/^fpr:/{print $10; exit}') --encrypt >$H/m.gpg
timeout 20 gpg --batch --quiet --no-tty --pinentry-mode loopback --passphrase-fd 3 --decrypt $H/m.gpg 3< <(printf '%s\n' $P); echo "rc=$?"
gpgconf --kill gpg-agent
`

func TestZZGpgDiag(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") == "" {
		t.Skip("so no CI")
	}
	e := newMercurioBackupEnv(t)
	out, err := e.run(t, nil, "backup")
	t.Logf("backup err=%v", err)
	o, _ := exec.Command("bash", "-c", gpgDiag2, "_", e.keys,
		filepath.Join(e.bucket, "daily/mercurio-20261214T041700Z.tar.zst.gpg")).CombinedOutput()
	t.Logf("%s\n%s", out[:0], o)
	t.Fail()
}
