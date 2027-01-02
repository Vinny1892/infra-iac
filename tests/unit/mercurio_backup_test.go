//go:build unit

package unit

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

const mercurioBackupDir = "oci/tenancy/regulus/us_ashburn_1/applications/compute/mercurio/scripts/mercurio-backup"

const mercurioBackupSecret = "OP_SERVICE_ACCOUNT_TOKEN=ops_SEGREDO_DE_TESTE_123"

// OCI CLI falso: um diretorio faz papel de bucket. Recusa sobrescrever
// (--no-overwrite) e falha alto em qualquer subcomando nao previsto, como
// delete. Toda chamada vai para $CALLS.
const fakeOCI = `#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$CALLS"
args=("$@")
get() { local i; for ((i=0;i<${#args[@]};i++)); do [[ ${args[$i]} == "$1" ]] && { echo "${args[$((i+1))]}"; return; }; done; }
case "$*" in
  *"os ns get"*) echo testns ;;
  *"os object list"*)
    p=$(get --prefix)
    (cd "$FAKE_BUCKET_DIR" && find . -type f ! -name '*.meta' | sed 's,^\./,,' | sort) |
      awk -v p="$p" 'index($0,p)==1' | jq -R . | jq -s '{data: map({name: .})}' ;;
  *"os object put"*)
    n=$(get --name); f=$(get --file)
    # Como o oci-cli 3.98 real: --no-overwrite com nome ocupado sai 0 sem enviar.
    [[ -e $FAKE_BUCKET_DIR/$n ]] && exit 0
    mkdir -p "$FAKE_BUCKET_DIR/$(dirname "$n")"
    cp "$f" "$FAKE_BUCKET_DIR/$n"; get --metadata >"$FAKE_BUCKET_DIR/$n.meta" ;;
  *"os object head"*)
    n=$(get --name)
    jq -n --argjson s "$(stat -c %s "$FAKE_BUCKET_DIR/$n")" --slurpfile m "$FAKE_BUCKET_DIR/$n.meta" \
      '{"content-length": ($s|tostring), "opc-meta-sha256": $m[0].sha256, "opc-meta-files": $m[0].files}' ;;
  *"os object get"*) cp "$FAKE_BUCKET_DIR/$(get --name)" "$(get --file)" ;;
  *) echo "subcomando inesperado: $*" >&2; exit 99 ;;
esac
`

// 1Password CLI falso: entrega a chave privada e a passphrase de teste.
const fakeOP = `#!/usr/bin/env bash
case "$2" in
  */private_key) cat "$TEST_KEYS/private.asc" ;;
  */passphrase) printf '%s\n' "$TEST_PASSPHRASE" ;;
  *) echo "ref inesperada: $2" >&2; exit 1 ;;
esac
`

type mercurioBackupEnv struct {
	root, src, bucket, calls, keys, gnupg, fpr string
}

func requireTools(t *testing.T, tools ...string) {
	t.Helper()
	for _, tool := range tools {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s ausente no PATH", tool)
		}
	}
}

func writeExec(t *testing.T, path, body string) {
	t.Helper()
	require.NoError(t, os.WriteFile(path, []byte(body), 0o755))
}

func runIn(t *testing.T, env []string, name string, args ...string) string {
	t.Helper()
	cmd := exec.Command(name, args...)
	cmd.Env = append(os.Environ(), env...)
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, "%s %v: %s", name, args, out)
	return string(out)
}

func newMercurioBackupEnv(t *testing.T) mercurioBackupEnv {
	t.Helper()
	requireTools(t, "bash", "gpg", "gpgconf", "zstd", "sqlite3", "tar", "jq", "flock")
	// Caminho curto: o socket do gpg-agent nao aceita caminhos longos.
	root, err := os.MkdirTemp("/tmp", "mb")
	require.NoError(t, err)
	e := mercurioBackupEnv{
		root:   root,
		src:    filepath.Join(root, "data"),
		bucket: filepath.Join(root, "bucket"),
		calls:  filepath.Join(root, "calls"),
		keys:   filepath.Join(root, "keys"),
		gnupg:  filepath.Join(root, "g"),
	}
	t.Cleanup(func() {
		_ = exec.Command("gpgconf", "--homedir", e.gnupg, "--kill", "gpg-agent").Run()
		_ = os.RemoveAll(root)
	})
	for _, d := range []string{e.bucket, e.keys, e.gnupg, filepath.Join(root, "bin")} {
		require.NoError(t, os.MkdirAll(d, 0o700))
	}
	writeExec(t, filepath.Join(root, "bin", "oci"), fakeOCI)
	writeExec(t, filepath.Join(root, "bin", "op"), fakeOP)

	// Par de chaves de teste (ed25519 + cv25519) com passphrase, como o do cofre.
	g := []string{"GNUPGHOME=" + e.gnupg}
	runIn(t, g, "gpg", "--batch", "--pinentry-mode", "loopback", "--passphrase", "pw-teste",
		"--quick-gen-key", "teste <t@example.invalid>", "ed25519", "sign", "never")
	listing := runIn(t, g, "gpg", "--batch", "--with-colons", "--list-keys")
	for _, l := range strings.Split(listing, "\n") {
		if strings.HasPrefix(l, "fpr:") {
			e.fpr = strings.Split(l, ":")[9]
			break
		}
	}
	require.NotEmpty(t, e.fpr)
	runIn(t, g, "gpg", "--batch", "--pinentry-mode", "loopback", "--passphrase", "pw-teste",
		"--quick-add-key", e.fpr, "cv25519", "encr", "never")
	pub := runIn(t, g, "gpg", "--batch", "--armor", "--export", e.fpr)
	require.NoError(t, os.WriteFile(filepath.Join(e.keys, "pub.asc"), []byte(pub), 0o600))
	priv := runIn(t, g, "gpg", "--batch", "--pinentry-mode", "loopback", "--passphrase", "pw-teste",
		"--armor", "--export-secret-keys", e.fpr)
	require.NoError(t, os.WriteFile(filepath.Join(e.keys, "private.asc"), []byte(priv), 0o600))

	// /opt/data de mentira: estado essencial + tudo que deve ficar de fora.
	files := map[string]string{
		".env":                                 mercurioBackupSecret + "\n",
		"auth.json":                            `{"token":"x"}`,
		"config.yaml":                          "model: x\n",
		"memories/MEMORY.md":                   "nota\n",
		"profiles/leo/skills/s/SKILL.md":       "skill\n",
		"profiles/leo/config.yaml":             "a: b\n",
		"workspace/repo/big.bin":               "workspace\n",
		"profiles/leo/cache/scratch/tmp.txt":   "cache\n",
		"profiles/leo/workspace/.worktrees/x":  "wt\n",
		"skills/node_modules/m/index.js":       "nm\n",
		".cache/uv/x":                          "uv\n",
		".local/bin/oci":                       "bin\n",
		"profiles/leo/lsp/server":              "lsp\n",
		"state.db.bak-20261208":                "bak\n",
		"profiles/leo/.venv/bin/python":        "venv\n",
		"logs/agent.log":                       "log atual\n",
		"logs/agent.log.1":                     "log rotacionado\n",
		"bin/tirith":                           "binario\n",
		"skills/.hub/index-cache/hub.json":     "{}\n",
		"skills/.hub/taps.json":                "{}\n",
		"skills/.curator_backups/t/skills.tgz": "tgz\n",
		// Regressao t_e4a3a1f3: estes estouraram o teto de 15/12 a 30/12.
		"kanban/boards/core-team/workspaces/t_x/repo/.git/objects/pack/p.pack": "pack\n",
		"kanban/boards/core-team/attachments/t_x/nota.md":                      "anexo\n",
		"backups/hermes-20261214-pre103/data-config.tar.zst":                   "snapshot\n",
		"backups/config/config.yaml.good.20261230":                             "a: b\n",
		"state.db.pre-fts-rebuild":                                             "copia\n",
		"bin/render-engine":                                                    "atual\n",
		"bin/render-engine.v0.2.0":                                             "versao velha\n",
		"bin/render-worker.v0.3.0":                                             "versao velha\n",
		".disk_reserve":                                                        "reserva\n",
		"Documents/Mascote/videos/v1/build/video.mp4":                          "render intermediario\n",
		"Documents/Mascote/videos/v1/out/v1.mp4":                               "render final\n",
		"Documents/Mascote/videos/v1/timeline.js":                              "fonte\n",
		"Documents/Mascote/prontos/v1.mp4":                                     "entregue\n",
	}
	for rel, body := range files {
		p := filepath.Join(e.src, rel)
		require.NoError(t, os.MkdirAll(filepath.Dir(p), 0o700))
		require.NoError(t, os.WriteFile(p, []byte(body), 0o600))
	}
	for _, db := range []string{"state.db", "kanban.db", "profiles/leo/state.db"} {
		runIn(t, nil, "sqlite3", filepath.Join(e.src, db),
			"PRAGMA journal_mode=WAL; CREATE TABLE t(x); INSERT INTO t VALUES ('linha');")
	}
	return e
}

func (e mercurioBackupEnv) run(t *testing.T, extraEnv []string, args ...string) (string, error) {
	t.Helper()
	cmd := exec.Command("bash", append([]string{filepath.Join(repoRoot(t), mercurioBackupDir, "mercurio-backup.sh")}, args...)...)
	cmd.Env = append(os.Environ(),
		"PATH="+filepath.Join(e.root, "bin")+":"+os.Getenv("PATH"),
		"CALLS="+e.calls,
		"FAKE_BUCKET_DIR="+e.bucket,
		"TEST_KEYS="+e.keys,
		"TEST_PASSPHRASE=pw-teste",
		"OP_SERVICE_ACCOUNT_TOKEN=dummy",
		"XDG_RUNTIME_DIR=",
		"MERCURIO_BACKUP_SRC="+e.src,
		"MERCURIO_BACKUP_WORK="+filepath.Join(e.root, "w"),
		"MERCURIO_BACKUP_STATE="+filepath.Join(e.root, "state"),
		"MERCURIO_BACKUP_PUBKEY="+filepath.Join(e.keys, "pub.asc"),
		"MERCURIO_BACKUP_KEY_FPR="+e.fpr,
		"MERCURIO_BACKUP_MIN_FREE_KB=1",
		"MERCURIO_BACKUP_ZSTD_LEVEL=3",
		"MERCURIO_BACKUP_NOW=20261214T041700Z",
	)
	cmd.Env = append(cmd.Env, extraEnv...)
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func (e mercurioBackupEnv) callLog(t *testing.T) string {
	b, _ := os.ReadFile(e.calls)
	return string(b)
}

// Decifra com a chave de teste e lista os membros do tar.
func (e mercurioBackupEnv) members(t *testing.T, object string) []string {
	t.Helper()
	cmd := exec.Command("bash", "-c", `gpg --batch --quiet --pinentry-mode loopback --passphrase pw-teste --decrypt "$1" | zstd -q -d --long=27 | tar -tf -`, "_", filepath.Join(e.bucket, object))
	cmd.Env = append(os.Environ(), "GNUPGHOME="+e.gnupg)
	out, err := cmd.Output()
	require.NoError(t, err)
	var names []string
	for _, l := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		names = append(names, strings.TrimPrefix(l, "./"))
	}
	return names
}

func TestMercurioBackupAppendOnlyEncryptedAndSelective(t *testing.T) {
	e := newMercurioBackupEnv(t)
	out, err := e.run(t, nil, "backup")
	require.NoError(t, err, out)

	daily := "daily/mercurio-20261214T041700Z.tar.zst.gpg"
	weekly := "weekly/mercurio-20261214T041700Z.tar.zst.gpg"
	require.FileExists(t, filepath.Join(e.bucket, daily))
	require.FileExists(t, filepath.Join(e.bucket, weekly), "primeira execucao sem weekly/ deve gerar a copia semanal")

	calls := e.callLog(t)
	for _, l := range strings.Split(strings.TrimSpace(calls), "\n") {
		assert.True(t, strings.HasPrefix(l, "--auth instance_principal "), "toda chamada usa instance principal: %s", l)
		if strings.Contains(l, "os object put") {
			assert.Contains(t, l, "--no-multipart", "multipart exigiria OBJECT_OVERWRITE")
			assert.Contains(t, l, "--no-overwrite")
		}
		assert.NotContains(t, l, "delete")
	}

	raw, err := os.ReadFile(filepath.Join(e.bucket, daily))
	require.NoError(t, err)
	assert.False(t, bytes.Contains(raw, []byte("SEGREDO_DE_TESTE")), "segredo em claro no objeto")
	assert.False(t, bytes.Contains(raw, []byte("SQLite format 3")), "banco em claro no objeto")

	m := e.members(t, daily)
	for _, want := range []string{".env", "auth.json", "config.yaml", "memories/MEMORY.md",
		"profiles/leo/skills/s/SKILL.md", "state.db", "kanban.db", "profiles/leo/state.db",
		"logs/agent.log", "skills/.hub/taps.json", "kanban/boards/core-team/attachments/t_x/nota.md",
		"backups/config/config.yaml.good.20261230", "bin/render-engine",
		"Documents/Mascote/videos/v1/timeline.js", "Documents/Mascote/prontos/v1.mp4"} {
		assert.Contains(t, m, want)
	}
	for _, name := range m {
		for _, banned := range []string{"workspace", "cache", ".worktrees", "node_modules", ".local",
			"lsp", ".bak", ".venv", "-wal", "-shm", "snap/", "tmp/", "agent.log.1", "tirith",
			"curator_backups", "hermes-20261214", "pre-fts", "render-engine.v", "render-worker.v",
			"disk_reserve", "v1/build", "v1/out"} {
			assert.NotContains(t, name, banned, "%s nao deveria estar no backup", name)
		}
	}

	st, err := os.ReadFile(filepath.Join(e.root, "state", "last.json"))
	require.NoError(t, err)
	assert.Contains(t, string(st), `"status": "ok"`)

	// Restore de teste pelo proprio script: integrity_check e contagem.
	out, err = e.run(t, nil, "verify")
	require.NoError(t, err, out)
	assert.Contains(t, out, "integrity_check ok: profiles/leo/state.db")
	assert.Contains(t, out, "OK: restore de "+daily+" verificado")
	assert.NotContains(t, out, "SEGREDO_DE_TESTE")
}

// Os indices FTS5 do Hermes sao derivados de `messages` e saem so da copia:
// o banco vivo continua com eles e o restore tem `messages` integro.
func TestMercurioBackupStripsDerivedFTSFromSnapshotOnly(t *testing.T) {
	e := newMercurioBackupEnv(t)
	live := filepath.Join(e.src, "profiles/leo/state.db")
	runIn(t, nil, "sqlite3", live, `CREATE TABLE messages(id INTEGER PRIMARY KEY, content TEXT);
CREATE VIRTUAL TABLE messages_fts USING fts5(content);
CREATE TRIGGER messages_fts_insert AFTER INSERT ON messages BEGIN
  INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
END;
INSERT INTO messages(content) VALUES ('ola mundo'), ('segunda');`)

	out, err := e.run(t, nil, "backup")
	require.NoError(t, err, out)
	out, err = e.run(t, nil, "verify", "--keep")
	require.NoError(t, err, out)
	assert.Contains(t, out, "integrity_check ok: profiles/leo/state.db")

	restored, err := filepath.Glob(filepath.Join(e.root, "w", "verify.*", "restore", "profiles/leo/state.db"))
	require.NoError(t, err)
	require.Len(t, restored, 1)
	q := `SELECT (SELECT count(*) FROM messages) || ' ' ||
  (SELECT count(*) FROM sqlite_master WHERE name GLOB 'messages_fts*');`
	assert.Equal(t, "2 0", strings.TrimSpace(runIn(t, nil, "sqlite3", restored[0], q)),
		"restore com messages e sem FTS")
	assert.NotEqual(t, "2 0", strings.TrimSpace(runIn(t, nil, "sqlite3", live, q)),
		"o banco vivo nao pode perder o FTS")
}

// Arquivo que o find lista mas o tar nao consegue ler (sessao efemera apagada
// no meio, ou sem permissao) nao pode entrar na contagem da metadata; senao o
// verify reprova um backup bom.
func TestMercurioBackupCountsOnlyWhatTarWrote(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root le arquivo com modo 000")
	}
	e := newMercurioBackupEnv(t)
	gone := filepath.Join(e.src, "profiles/leo/sessions/efemera.json")
	require.NoError(t, os.MkdirAll(filepath.Dir(gone), 0o700))
	require.NoError(t, os.WriteFile(gone, []byte("x\n"), 0o000))
	t.Cleanup(func() { _ = os.Chmod(gone, 0o600) })

	out, err := e.run(t, nil, "backup")
	require.NoError(t, err, out)
	daily := "daily/mercurio-20261214T041700Z.tar.zst.gpg"
	assert.NotContains(t, e.members(t, daily), "profiles/leo/sessions/efemera.json")

	out, err = e.run(t, nil, "verify")
	require.NoError(t, err, out)
	assert.Contains(t, out, "OK: restore de "+daily+" verificado")
}

// Nome ja ocupado: o PUT --no-overwrite "passa" sem enviar; o HEAD tem de
// pegar a divergencia de sha256 e falhar alto.
func TestMercurioBackupDetectsSilentNoOverwrite(t *testing.T) {
	e := newMercurioBackupEnv(t)
	out, err := e.run(t, nil, "backup")
	require.NoError(t, err, out)
	require.NoError(t, os.WriteFile(filepath.Join(e.src, "memories/novo.md"), []byte("mudou\n"), 0o600))
	out, err = e.run(t, nil, "backup", "--force")
	require.Error(t, err, out)
	// Tamanho ou sha256: o que divergir primeiro.
	assert.Regexp(t, `ERRO: daily/mercurio-20261214T041700Z\.tar\.zst\.gpg no bucket com`, out)
	assert.NotContains(t, out, "OK: daily/")
}

// Passphrase errada: o verify para no canario, com erro claro, sem extrair
// nada e sem travar (o gnupg 2.4.4 com loopback espera para sempre).
func TestMercurioBackupVerifyFailsOnWrongPassphrase(t *testing.T) {
	e := newMercurioBackupEnv(t)
	out, err := e.run(t, nil, "backup")
	require.NoError(t, err, out)
	out, err = e.run(t, []string{"TEST_PASSPHRASE=errada", "MERCURIO_BACKUP_SELFTEST_TIMEOUT=5"}, "verify")
	require.Error(t, err, out)
	assert.Contains(t, out, "nao decifra mensagens")
	assert.NotContains(t, out, "decifrando e extraindo")
}

func TestMercurioBackupIsIdempotentPerDayAndWeekly(t *testing.T) {
	e := newMercurioBackupEnv(t)
	out, err := e.run(t, nil, "backup")
	require.NoError(t, err, out)

	out, err = e.run(t, []string{"MERCURIO_BACKUP_NOW=20261214T120000Z"}, "backup")
	require.NoError(t, err, out)
	assert.Contains(t, out, "ja existe backup diario de 20261214")

	// Dia seguinte: novo daily, mas o weekly de ontem ainda vale.
	out, err = e.run(t, []string{"MERCURIO_BACKUP_NOW=20261215T041700Z"}, "backup")
	require.NoError(t, err, out)
	assert.FileExists(t, filepath.Join(e.bucket, "daily/mercurio-20261215T041700Z.tar.zst.gpg"))
	assert.NoFileExists(t, filepath.Join(e.bucket, "weekly/mercurio-20261215T041700Z.tar.zst.gpg"))

	// Sete dias depois do weekly: nova copia semanal.
	out, err = e.run(t, []string{"MERCURIO_BACKUP_NOW=20261221T041700Z"}, "backup")
	require.NoError(t, err, out)
	assert.FileExists(t, filepath.Join(e.bucket, "weekly/mercurio-20261221T041700Z.tar.zst.gpg"))
}

func TestMercurioBackupFailsClosed(t *testing.T) {
	cases := map[string]struct {
		env  []string
		want string
	}{
		"teto":        {[]string{"MERCURIO_BACKUP_MAX_BYTES=10"}, "NADA enviado"},
		"fingerprint": {[]string{"MERCURIO_BACKUP_KEY_FPR=0000000000000000000000000000000000000000"}, "esperado 0000"},
	}
	for name, c := range cases {
		c := c
		t.Run(name, func(t *testing.T) {
			e := newMercurioBackupEnv(t)
			out, err := e.run(t, c.env, "backup")
			require.Error(t, err, out)
			assert.Contains(t, out, c.want)
			assert.NotContains(t, e.callLog(t), "os object put", "nada pode ser enviado")
		})
	}
}

func TestMercurioBackupUnitsAndInstaller(t *testing.T) {
	dir := filepath.Join(repoRoot(t), mercurioBackupDir)
	svc, err := os.ReadFile(filepath.Join(dir, "systemd", "mercurio-backup.service"))
	require.NoError(t, err)
	assert.Contains(t, string(svc), "ExecStart=%h/.local/lib/mercurio-backup/mercurio-backup.sh backup")
	assert.Contains(t, string(svc), "OCI_CLI_AUTH=instance_principal")
	timer, err := os.ReadFile(filepath.Join(dir, "systemd", "mercurio-backup.timer"))
	require.NoError(t, err)
	assert.Contains(t, string(timer), "Persistent=true")
	assert.Contains(t, string(timer), "WantedBy=timers.target")

	inst, err := os.ReadFile(filepath.Join(dir, "install-mercurio-backup.sh"))
	require.NoError(t, err)
	assert.Contains(t, string(inst), "oci-cli==$OCI_CLI_VERSION", "oci-cli com versao fixada")
	assert.NotContains(t, string(inst), "sudo", "o instalador roda sem root")

	pub, err := os.ReadFile(filepath.Join(dir, "backup-pubkey.asc"))
	require.NoError(t, err)
	assert.Contains(t, string(pub), "BEGIN PGP PUBLIC KEY BLOCK")
	assert.NotContains(t, string(pub), "PRIVATE", "so a chave publica vai para o repo")

	script, err := os.ReadFile(filepath.Join(dir, "mercurio-backup.sh"))
	require.NoError(t, err)
	for _, forbidden := range []string{"os object delete", "--force-overwrite", "bulk-delete"} {
		assert.NotContains(t, string(script), forbidden, fmt.Sprintf("append-only: %s", forbidden))
	}
}
