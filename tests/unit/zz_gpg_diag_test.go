//go:build unit

package unit

// TEMPORARIO: diagnostico do gpg no runner (ubuntu-26.04). Remover antes do merge.

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

const gpgDiag3 = `
set -u
SCRIPT=$1; OBJ=$2; ROOT=$3
export MERCURIO_BACKUP_LIB_ONLY=1
source "$SCRIPT"
set +e
step() {
  local n=$1 lp=$2 umsk=$3
  echo "== $n (assert=$lp umask=$umsk)"
  umask $umsk
  local gh; gh=$(mktemp -d "$ROOT/gpg.XXXXXX")
  gpg_pub_home "$gh"
  [[ $lp == 1 ]] && assert_encrypted "$OBJ" "$gh" && echo "assert ok"
  gpg_secret_home "$gh"; echo "secret rc=$?"
  ls -la "$gh" "$gh/private-keys-v1.d" | head -12
  GNUPGHOME=$gh timeout 20 gpg --batch --quiet --no-tty --pinentry-mode loopback --passphrase-fd 3 --decrypt "$OBJ" 3< <(printf '%s\n' pw-teste) | head -c 4 | od -c | head -1
  echo "fd rc=${PIPESTATUS[0]}"
  timeout 20 bash -c "$(declare -f decrypt_to); OP_BIN=$OP_BIN KEY_ITEM='$KEY_ITEM' GPG_BIN=$GPG_BIN decrypt_to $gh $OBJ" | head -c 4 | od -c | head -1
  echo "decrypt_to rc=${PIPESTATUS[0]}"
  GNUPGHOME=$gh gpgconf --kill gpg-agent
}
step a 1 077
step b 0 077
step c 1 022
step d 0 022
`

func TestZZGpgDiag(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") == "" {
		t.Skip("so no CI")
	}
	e := newMercurioBackupEnv(t)
	out, err := e.run(t, nil, "backup")
	t.Logf("backup err=%v %d", err, len(out))
	cmd := exec.Command("bash", "-c", gpgDiag3, "_",
		filepath.Join(repoRoot(t), mercurioBackupDir, "mercurio-backup.sh"),
		filepath.Join(e.bucket, "daily/mercurio-20261214T041700Z.tar.zst.gpg"), e.root)
	cmd.Env = append(os.Environ(),
		"PATH="+filepath.Join(e.root, "bin")+":"+os.Getenv("PATH"),
		"TEST_KEYS="+e.keys, "TEST_PASSPHRASE=pw-teste", "XDG_RUNTIME_DIR=",
		"MERCURIO_BACKUP_PUBKEY="+filepath.Join(e.keys, "pub.asc"),
		"MERCURIO_BACKUP_KEY_FPR="+e.fpr)
	o, _ := cmd.CombinedOutput()
	t.Logf("\n%s", o)
	t.Fail()
}
