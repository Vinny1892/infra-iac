#!/usr/bin/env bash
# Backup remoto do estado essencial do mercurio (/opt/data) no bucket OCI
# lab-mercurio-backup. Desenho: parecer t_785ee072, secao 5. Restore:
# docs/MERCURIO-BACKUP.md.
#
#   mercurio-backup.sh backup [--force]       # diario, pelo timer
#   mercurio-backup.sh verify [--keep] [NOME] # restore de teste em scratch
#   mercurio-backup.sh list                   # o que entraria, sem enviar
#
# - Autentica no OCI por INSTANCE PRINCIPAL. Nenhuma chave estatica.
# - O arquivo inteiro (tar + zstd) e cifrado com gpg para a chave PUBLICA de
#   backup do lab (backup-pubkey.asc, par `Lab-IAC/AI Memory Backup GPG`,
#   fingerprint fixado abaixo). A privada e a passphrase ficam so no
#   1Password. .env, auth.json e tokens nunca chegam em claro ao bucket.
# - Append-only: um unico PUT com --no-multipart --no-overwrite. O Leo tem so
#   OBJECT_INSPECT/READ/CREATE no bucket; multipart exigiria OVERWRITE.
# - SQLite: snapshot consistente com `VACUUM INTO` (ver sqlite_snapshot); os
#   -wal/-shm vivos nunca entram no tar.
# - Teto: aborta, sem enviar, se o objeto passar de MAX_BYTES (200 MB). Com o
#   lifecycle (daily/ 8 d, weekly/ 29 d) ficam no maximo ~10 + 5 objetos:
#   15 x 200 MB = 3 GB.
# shellcheck disable=SC2016  # $var entre aspas simples sao variaveis do jq
set -euo pipefail
umask 077

SRC=${MERCURIO_BACKUP_SRC:-/opt/data}
BUCKET=${MERCURIO_BACKUP_BUCKET:-lab-mercurio-backup}
HOST_TAG=${MERCURIO_BACKUP_HOST:-mercurio}
MAX_BYTES=${MERCURIO_BACKUP_MAX_BYTES:-200000000}
# Snapshots SQLite (~0,4 GB hoje) + objeto cifrado, sem levar o disco do
# gateway a zero.
MIN_FREE_KB=${MERCURIO_BACKUP_MIN_FREE_KB:-1000000}
# O parecer sugeria -19. Medido no mercurio (1 OCPU, ~30% de steal), em 64 MB
# do state.db: -19 levou 565 s e ficou em 16,3 MB; -12 levou 27 s e ficou em
# 16,7 MB (RSS 123 MB). A diferenca de 2,4% nao paga 20x de CPU.
ZSTD_LEVEL=${MERCURIO_BACKUP_ZSTD_LEVEL:-12}
ZSTD_LONG=${MERCURIO_BACKUP_ZSTD_LONG:-27}
WEEKLY_EVERY_DAYS=${MERCURIO_BACKUP_WEEKLY_EVERY_DAYS:-7}
# 1 = tira os indices FTS derivados da copia do SQLite (ver strip_derived_fts).
STRIP_FTS=${MERCURIO_BACKUP_STRIP_FTS:-1}
SELF_DIR=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
PUBKEY=${MERCURIO_BACKUP_PUBKEY:-$SELF_DIR/backup-pubkey.asc}
KEY_FPR=${MERCURIO_BACKUP_KEY_FPR:-84CD4CACE52813F9353E72FED8852DB6305FEB8C}
KEY_ITEM=${MERCURIO_BACKUP_KEY_ITEM:-op://Lab-IAC/AI Memory Backup GPG}
WORK_ROOT=${MERCURIO_BACKUP_WORK:-$SRC/.cache/mercurio-backup}
STATE_DIR=${MERCURIO_BACKUP_STATE:-$SRC/.local/state/mercurio-backup}
OCI_BIN=${OCI_BIN:-oci}
OP_BIN=${OP_BIN:-op}
GPG_BIN=${GPG_BIN:-gpg}
NOW=${MERCURIO_BACKUP_NOW:-$(date -u +%Y%m%dT%H%M%SZ)}
SUFFIX=tar.zst.gpg

log() { printf '%s mercurio-backup: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERRO: $*"; exit "${2:-1}"; }

oci_cli() { "$OCI_BIN" --auth instance_principal "$@"; }

namespace() {
  if [[ -z ${OCI_NAMESPACE:-} ]]; then
    OCI_NAMESPACE=$(oci_cli os ns get --query data --raw-output) ||
      die "nao consegui ler o namespace do Object Storage (instance principal?)"
    [[ -n $OCI_NAMESPACE ]] || die "namespace vazio"
  fi
  printf '%s' "$OCI_NAMESPACE"
}

# Nomes de objeto que comecam com PREFIX (um por linha).
list_names() {
  local out
  out=$(oci_cli os object list --bucket-name "$BUCKET" --namespace "$(namespace)" \
    --prefix "$1" --all --fields name --output json) || die "listar $1 falhou"
  [[ -z $out ]] || jq -r '.data[]?.name' <<<"$out"
}

# Tudo que fica de fora e reconstruivel (caches, toolchains, worktrees, venvs)
# ou e copia viva de SQLite (-wal/-shm), que entra via snapshot. Fonte unica:
# o tar so recebe o que este find imprimir.
select_paths() {
  (cd "$SRC" && find . -xdev \
    \( -name workspace -o -path ./.cache -o -path ./.npm -o -path ./go \
       -o -path ./.local -o -path ./tools -o -path ./.terraform.d \
       -o -path ./.rancher -o -path ./.tflint.d -o -path ./runtime \
       -o -path ./image_cache -o -path ./audio_cache -o -path ./.rustup \
       -o -path ./.cargo -o -path ./.npm-global -o -path ./.bun \
       -o -path ./bin/tirith -o -path '*/skills/.curator_backups' \
       -o -path './kanban/boards/*/workspaces' -o -path './backups/hermes-*' \
       -o -path './bin/render-engine.*' -o -path './bin/render-worker.*' \
       -o -path ./.disk_reserve -o -name '*.db.pre-*' \
       -o -path './Documents/*/videos/*/build' -o -path './Documents/*/videos/*/out' \
       -o -name cache -o -name scratch -o -name .worktrees -o -name worktrees \
       -o -name node_modules -o -name .venv -o -name venv -o -name lsp \
       -o -name index-cache -o -name scan-cache \
       -o -name state-snapshots -o -name __pycache__ -o -name '*.bak*' \
       -o -name '*.log.[0-9]*' \
       -o -name '*-wal' -o -name '*-shm' -o -name '*-journal' \
       -o -name models_dev_cache.json \) -prune \
    -o \( -type f -o -type l -o -type d \) -print0)
}

is_sqlite() {
  [[ -f $1 && ! -L $1 && -s $1 ]] || return 1
  [[ $(head -c 15 -- "$1") == "SQLite format 3" ]]
}

# Snapshot consistente de um SQLite vivo. `VACUUM INTO` le tudo numa unica
# transacao de leitura. O `.backup` do CLI copia em passos de 100 paginas e
# recomeca do zero a cada escrita de outra conexao: no state.db do Hermes,
# escrito o tempo todo, ele nunca terminou (medido em 2026-12-14).
sqlite_snapshot() {
  local src=$1 dst=$2
  rm -f -- "$dst"
  sqlite3 -readonly -bail -cmd '.timeout 60000' "$src" "VACUUM INTO '$dst';" ||
    die "snapshot falhou: $src"
  [[ $STRIP_FTS == 1 ]] && strip_derived_fts "$dst"
  return 0
}

# Indices FTS5 do Hermes (messages_fts e messages_fts_trigram) sao derivados
# de `messages`. Eles ocupavam 65% do state.db (376 MB -> 131 MB sem eles) e o
# trigram quase nao comprime: medido em 2026-12-30, o state.db cai de ~190 MB
# para 28,8 MB no objeto. Saem SO da copia; o banco vivo nao e tocado. No
# restore, o primeiro SessionDB() ve os triggers FTS faltando, recria as
# tabelas e reindexa a partir de `messages` (hermes_state.py, _init_schema:
# triggers_need_repair -> _rebuild_fts_indexes).
strip_derived_fts() {
  local db=$1 sql
  sql=$(sqlite3 -readonly -bail "$db" \
    "SELECT 'DROP TRIGGER IF EXISTS \"' || name || '\";' FROM sqlite_master
       WHERE type = 'trigger' AND name GLOB 'messages_fts*';
     SELECT 'DROP TABLE IF EXISTS \"' || name || '\";' FROM sqlite_master
       WHERE type = 'table' AND name GLOB 'messages_fts*'
         AND sql LIKE 'CREATE VIRTUAL TABLE%';") ||
    die "ler o schema FTS falhou: $db"
  [[ -n $sql ]] || return 0
  sqlite3 -bail "$db" "BEGIN; $sql COMMIT; VACUUM;" ||
    die "remover FTS derivado falhou: $db"
}

# Monta em $1:
#   paths.list  caminhos sem a barra inicial, para o tar com -C / (NUL)
#   counts      "<arquivos> <sqlite>"
# e fotografa cada SQLite em $1/snap/<caminho relativo a SRC>.
prepare() {
  local work=$1 rel src_rel snap_rel n_files=0 n_sqlite=0
  src_rel=${SRC#/}
  snap_rel=${work#/}/snap
  mkdir -p "$work/snap"
  : >"$work/paths.list"
  while IFS= read -r -d '' rel; do
    [[ $rel == . ]] && continue
    rel=${rel#./}
    case $rel in
      *.db | *.sqlite | *.sqlite3 | *.db3)
        if is_sqlite "$SRC/$rel"; then
          [[ $rel != *"'"* ]] || die "nome de banco com aspas simples: $rel"
          mkdir -p "$work/snap/$(dirname -- "$rel")"
          sqlite_snapshot "$SRC/$rel" "$work/snap/$rel"
          printf '%s\0' "$snap_rel/$rel" >>"$work/paths.list"
          n_sqlite=$((n_sqlite + 1))
          n_files=$((n_files + 1))
          continue
        fi
        ;;
    esac
    printf '%s\0' "$src_rel/$rel" >>"$work/paths.list"
    [[ -d $SRC/$rel && ! -L $SRC/$rel ]] || n_files=$((n_files + 1))
  done < <(select_paths)
  printf '%s %s\n' "$n_files" "$n_sqlite" >"$work/counts"
}

# Keyring descartavel so com a chave publica; confere o fingerprint fixado.
gpg_pub_home() {
  local home=$1 fpr
  mkdir -p "$home"
  chmod 700 "$home"
  GNUPGHOME=$home "$GPG_BIN" --batch --quiet --import "$PUBKEY" 2>/dev/null ||
    die "importar $PUBKEY falhou"
  fpr=$(GNUPGHOME=$home "$GPG_BIN" --batch --with-colons --list-keys 2>/dev/null |
    awk -F: '/^fpr:/{print $10; exit}')
  [[ $fpr == "$KEY_FPR" ]] || die "chave publica com fingerprint $fpr, esperado $KEY_FPR"
}

# Prova sem chave privada que o arquivo e uma mensagem OpenPGP cifrada para a
# subchave de cifragem da chave de backup.
assert_encrypted() {
  local file=$1 home=$2 subkey packets
  subkey=$(GNUPGHOME=$home "$GPG_BIN" --batch --with-colons --list-keys "$KEY_FPR" 2>/dev/null |
    awk -F: '$1=="sub" && $12 ~ /e/ {print $5; exit}')
  [[ -n $subkey ]] || die "chave de backup sem subchave de cifragem"
  # Sem a privada o gpg lista os pacotes e sai com 2 ("No secret key"): o
  # codigo de saida nao serve, o que vale e o pacote listado.
  packets=$(GNUPGHOME=$home "$GPG_BIN" --batch --list-packets "$file" 2>/dev/null || true)
  grep -q "^:pubkey enc packet: .*keyid $subkey\$" <<<"$packets" ||
    die "$file nao e uma mensagem cifrada para a subchave $subkey"
}

# tar (-C /, nomes relativos a $SRC) | zstd | gpg --encrypt > $3
pack() {
  local work=$1 home=$2 out=$3 src_rel snap_rel
  src_rel=${SRC#/}
  snap_rel=${work#/}/snap
  set +e
  # A ordem importa: o snapshot mora dentro de $SRC/.cache, entao o prefixo
  # dele sai antes do prefixo de $SRC.
  # --index-file registra o que o tar de fato gravou: arquivo listado pelo
  # find e apagado antes do tar (sessao efemera, lock) nao entra na contagem.
  tar -C / --null --no-recursion --numeric-owner --ignore-failed-read \
    --warning=no-file-changed --warning=no-file-removed \
    --transform="s,^${snap_rel}/,,S" --transform="s,^${src_rel}/,,S" \
    -v --index-file="$work/index" \
    -T "$work/paths.list" -cf - |
    zstd -q -"$ZSTD_LEVEL" --long="$ZSTD_LONG" -T1 |
    GNUPGHOME=$home "$GPG_BIN" --batch --quiet --no-tty --trust-model always \
      --compress-algo none --recipient "$KEY_FPR" --encrypt --output - >"$out"
  local st=("${PIPESTATUS[@]}")
  set -e
  # tar: 0 ok, 1 = arquivo mudou durante a leitura (log vivo). 2+ e fatal.
  ((st[0] <= 1)) || die "tar falhou (rc=${st[0]})"
  ((st[1] == 0)) || die "zstd falhou (rc=${st[1]})"
  ((st[2] == 0)) || die "gpg falhou (rc=${st[2]})"
}

write_state() {
  mkdir -p "$STATE_DIR"
  jq -n "$@" >"$STATE_DIR/last.json.tmp"
  mv -f "$STATE_DIR/last.json.tmp" "$STATE_DIR/last.json"
}

need() {
  local b
  for b in "$@"; do
    command -v "$b" >/dev/null || die "dependencia ausente: $b"
  done
}

preflight() {
  need "$OCI_BIN" "$GPG_BIN" zstd sqlite3 tar jq flock
  [[ -s $PUBKEY ]] || die "chave publica ausente: $PUBKEY"
  mkdir -p "$WORK_ROOT"
  local free_kb
  free_kb=$(df -Pk "$WORK_ROOT" | awk 'NR==2{print $4}')
  ((free_kb >= MIN_FREE_KB)) || die "pouco disco em $WORK_ROOT: ${free_kb} KB livres"
}

# WORK: scratch da execucao. GH: keyring com a chave privada (verify), sempre
# apagado. KEEP=1 preserva WORK (restore para inspecao).
cleanup_work() {
  local h
  for h in "${GH:-}" "${WORK:+$WORK/gnupg}"; do
    [[ -n $h && -d $h ]] || continue
    GNUPGHOME=$h gpgconf --kill gpg-agent 2>/dev/null || true
  done
  [[ -n ${GH:-} && -d $GH ]] && rm -rf -- "$GH"
  if [[ ${KEEP:-0} != 1 && -n ${WORK:-} && -d $WORK ]]; then
    rm -rf -- "$WORK"
  fi
  return 0
}

cmd_list() {
  preflight
  WORK=$(mktemp -d "$WORK_ROOT/list.XXXXXX")
  trap cleanup_work EXIT
  prepare "$WORK"
  tr '\0' '\n' <"$WORK/paths.list" | sed "s,^${WORK#/}/snap/,[sqlite] ,;s,^${SRC#/}/,,"
  log "selecionados (arquivos sqlite): $(cat "$WORK/counts")"
}

put_object() {
  local name=$1 file=$2 sha=$3 files=$4 n_sqlite=$5 got want
  want=$(stat -c %s "$file")
  oci_cli os object put --bucket-name "$BUCKET" --namespace "$(namespace)" \
    --name "$name" --file "$file" --no-multipart --no-overwrite \
    --content-type application/octet-stream \
    --metadata "$(jq -cn --arg s "$sha" --arg f "$files" --arg q "$n_sqlite" \
      '{sha256:$s,files:$f,sqlite:$q,format:"tar+zstd+gpg"}')" >/dev/null ||
    die "PUT de $name falhou"
  # O oci-cli 3.98 sai com 0 SEM enviar quando --no-overwrite encontra o nome
  # ja ocupado (medido em 2026-12-14). Por isso o HEAD confere tamanho E sha256.
  local head got_sha
  head=$(oci_cli os object head --bucket-name "$BUCKET" --namespace "$(namespace)" \
    --name "$name") || die "HEAD de $name falhou"
  got=$(jq -r '."content-length" // empty' <<<"$head")
  got_sha=$(jq -r '."opc-meta-sha256" // empty' <<<"$head")
  [[ $got == "$want" ]] || die "$name no bucket com '$got' bytes, esperado $want"
  [[ $got_sha == "$sha" ]] || die "$name no bucket com sha256 '$got_sha', esperado $sha (nome ja existia?)"
}

cmd_backup() {
  local force=0 day name weekly_name out size sha files n_sqlite cutoff recent existing
  [[ ${1:-} == --force ]] && force=1
  preflight
  exec 9>"$WORK_ROOT/.lock"
  flock -n 9 || die "outro backup em andamento"

  day=${NOW%%T*}
  name="daily/${HOST_TAG}-${NOW}.${SUFFIX}"
  existing=$(list_names "daily/${HOST_TAG}-${day}T")
  if ((force == 0)) && [[ -n $existing ]]; then
    log "ja existe backup diario de $day; nada a fazer (use --force)"
    return 0
  fi

  WORK=$(mktemp -d "$WORK_ROOT/run.XXXXXX")
  trap cleanup_work EXIT
  gpg_pub_home "$WORK/gnupg"
  out="$WORK/backup.${SUFFIX}"
  log "selecionando arquivos e fotografando SQLite em $SRC"
  prepare "$WORK"
  read -r files n_sqlite <"$WORK/counts"
  log "empacotando $files arquivos ($n_sqlite SQLite): zstd -$ZSTD_LEVEL --long=$ZSTD_LONG + gpg"
  pack "$WORK" "$WORK/gnupg" "$out"
  # Contagem real do que entrou no tar (diretorios terminam em /).
  files=$(grep -cv '/$' "$WORK/index" || true)
  ((files > 0)) || die "tar sem arquivos"
  assert_encrypted "$out" "$WORK/gnupg"
  size=$(stat -c %s "$out")
  sha=$(sha256sum "$out" | cut -d' ' -f1)
  if ((size > MAX_BYTES)); then
    write_state --arg s too_big --arg n "$name" --argjson b "$size" --argjson m "$MAX_BYTES" \
      '{status:$s,name:$n,bytes:$b,max_bytes:$m,at:(now|todate)}'
    die "objeto com $size bytes passa do teto de $MAX_BYTES; NADA enviado. Revise as exclusoes." 3
  fi

  log "enviando $name ($size bytes)"
  put_object "$name" "$out" "$sha" "$files" "$n_sqlite"

  # Copia semanal: se nao houver weekly/ dos ultimos WEEKLY_EVERY_DAYS dias.
  weekly_name=""
  cutoff=$(date -u -d "${day:0:4}-${day:4:2}-${day:6:2} -$((WEEKLY_EVERY_DAYS - 1)) days" +%Y%m%d)
  recent=$(list_names "weekly/${HOST_TAG}-" |
    sed -n "s,^weekly/${HOST_TAG}-\([0-9]\{8\}\)T.*,\1,p" | awk -v c="$cutoff" '$1 >= c' | head -1)
  if [[ -z $recent ]]; then
    weekly_name="weekly/${HOST_TAG}-${NOW}.${SUFFIX}"
    log "enviando copia semanal $weekly_name"
    put_object "$weekly_name" "$out" "$sha" "$files" "$n_sqlite"
  fi

  write_state --arg s ok --arg n "$name" --arg w "$weekly_name" --argjson b "$size" \
    --arg sha "$sha" --argjson f "$files" --argjson q "$n_sqlite" \
    '{status:$s,name:$n,weekly:$w,bytes:$b,sha256:$sha,files:$f,sqlite:$q,at:(now|todate)}'
  log "OK: $name ($size bytes, sha256 $sha, $files arquivos, $n_sqlite SQLite)"
}

load_op_token() {
  [[ -n ${OP_SERVICE_ACCOUNT_TOKEN:-} ]] && return 0
  local v
  v=$(grep -m1 '^OP_SERVICE_ACCOUNT_TOKEN=' "$SRC/.env" 2>/dev/null | cut -d= -f2-) || true
  v=${v%\"}
  v=${v#\"}
  v=${v%\'}
  v=${v#\'}
  [[ -n $v ]] || die "OP_SERVICE_ACCOUNT_TOKEN ausente (nem no ambiente nem em $SRC/.env)"
  export OP_SERVICE_ACCOUNT_TOKEN=$v
}

# Keyring descartavel com a chave PRIVADA, em tmpfs quando houver. A
# passphrase vai por fd, nunca por argv.
gpg_secret_home() {
  local home=$1
  gpg_pub_home "$home"
  "$OP_BIN" read "$KEY_ITEM/private_key" |
    GNUPGHOME=$home "$GPG_BIN" --batch --quiet --pinentry-mode loopback \
      --passphrase-fd 3 --import 3< <("$OP_BIN" read "$KEY_ITEM/passphrase") ||
    die "importar a chave privada de $KEY_ITEM falhou"
  key_selftest "$home"
}

decrypt_to() {
  local home=$1 enc=$2
  GNUPGHOME=$home timeout "${GPG_TIMEOUT:-600}" "$GPG_BIN" --batch --quiet --no-tty \
    --pinentry-mode loopback \
    --passphrase-fd 3 --decrypt "$enc" 3< <("$OP_BIN" read "$KEY_ITEM/passphrase")
}

# Prova que a chave importada decifra, antes de mexer no objeto real.
# Tambem forca a conversao da chave: o `--import --batch` guarda a chave no
# formato OpenPGP e so converte no primeiro uso. No gnupg 2.4.8 (runner
# ubuntu-26.04), esse primeiro uso com loopback falha com "Bad passphrase" e
# o segundo funciona; no 2.4.4 do mercurio, o primeiro ja funciona. Por isso
# sao duas tentativas. O timeout cobre a passphrase errada: com loopback, o
# 2.4.4 fica esperando para sempre.
key_selftest() {
  local home=$1 i got
  printf 'mercurio-backup-canario\n' |
    GNUPGHOME=$home "$GPG_BIN" --batch --quiet --trust-model always \
      --recipient "$KEY_FPR" --encrypt --output "$home/canary.gpg" ||
    die "cifrar o canario falhou"
  for i in 1 2; do
    got=$(GPG_TIMEOUT=${MERCURIO_BACKUP_SELFTEST_TIMEOUT:-60} decrypt_to "$home" "$home/canary.gpg" 2>/dev/null) || true
    [[ $got == mercurio-backup-canario ]] && return 0
    log "chave privada nao decifrou o canario (tentativa $i)"
  done
  die "a chave privada de $KEY_ITEM nao decifra mensagens para $KEY_FPR (passphrase?)"
}

cmd_verify() {
  local keep=0 name="" enc dest head want_sha want_files sha files_tar files_disk db
  local bad=0 checked=0 r gh
  while (($#)); do
    case $1 in
      --keep) keep=1 ;;
      *) name=$1 ;;
    esac
    shift
  done
  need "$OCI_BIN" "$GPG_BIN" "$OP_BIN" zstd sqlite3 tar jq
  mkdir -p "$WORK_ROOT"
  if [[ -z $name ]]; then
    name=$(list_names "daily/${HOST_TAG}-" | sort | tail -1)
    [[ -n $name ]] || die "nenhum objeto daily/ no bucket"
  fi
  KEEP=$keep
  WORK=$(mktemp -d "$WORK_ROOT/verify.XXXXXX")
  trap cleanup_work EXIT
  enc="$WORK/obj.${SUFFIX}"
  dest="$WORK/restore"
  mkdir -p "$dest"

  log "baixando $name"
  head=$(oci_cli os object head --bucket-name "$BUCKET" --namespace "$(namespace)" --name "$name") ||
    die "HEAD de $name falhou"
  want_sha=$(jq -r '."opc-meta-sha256" // ""' <<<"$head")
  want_files=$(jq -r '."opc-meta-files" // ""' <<<"$head")
  oci_cli os object get --bucket-name "$BUCKET" --namespace "$(namespace)" \
    --name "$name" --file "$enc" >/dev/null || die "GET de $name falhou"
  sha=$(sha256sum "$enc" | cut -d' ' -f1)
  [[ -z $want_sha || $sha == "$want_sha" ]] || die "sha256 diverge: $sha != $want_sha"

  # Keyring com a privada fora do disco persistente, se houver tmpfs.
  if [[ -n ${XDG_RUNTIME_DIR:-} && -d $XDG_RUNTIME_DIR && -w $XDG_RUNTIME_DIR ]]; then
    GH=$(mktemp -d "$XDG_RUNTIME_DIR/mercurio-backup-gpg.XXXXXX")
  else
    GH=$(mktemp -d "$WORK_ROOT/gpg.XXXXXX")
  fi
  gh=$GH
  gpg_pub_home "$gh"
  assert_encrypted "$enc" "$gh"
  load_op_token
  gpg_secret_home "$gh"

  log "decifrando e extraindo em $dest"
  set +e
  decrypt_to "$gh" "$enc" | zstd -q -d --long="$ZSTD_LONG" | tar -C "$dest" --numeric-owner -xf -
  local st=("${PIPESTATUS[@]}")
  set -e
  ((st[0] == 0 && st[1] == 0 && st[2] == 0)) ||
    die "restore falhou (gpg=${st[0]} zstd=${st[1]} tar=${st[2]})"

  files_tar=$(decrypt_to "$gh" "$enc" | zstd -q -d --long="$ZSTD_LONG" | tar -tvf - | grep -cv '^d')
  files_disk=$(find "$dest" \( -type f -o -type l \) | wc -l)
  while IFS= read -r -d '' db; do
    is_sqlite "$db" || continue
    checked=$((checked + 1))
    r=$(sqlite3 -readonly "$db" 'PRAGMA integrity_check;' 2>&1 | head -5)
    if [[ $r == ok ]]; then
      log "integrity_check ok: ${db#"$dest"/}"
    else
      bad=$((bad + 1))
      log "integrity_check FALHOU: ${db#"$dest"/}: $r"
    fi
  done < <(find "$dest" -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db3' \) -print0)

  log "arquivos: metadata=${want_files:-?} tar=$files_tar restaurados=$files_disk; sqlite verificados=$checked falhas=$bad"
  ((bad == 0)) || die "integrity_check falhou em $bad banco(s)"
  ((checked > 0)) || die "nenhum SQLite no restore"
  [[ $files_tar == "$files_disk" ]] || die "contagem diverge: tar=$files_tar disco=$files_disk"
  [[ -z $want_files || $want_files == "$files_disk" ]] ||
    die "contagem diverge da metadata: $want_files != $files_disk"
  [[ -f $dest/.env ]] || die ".env ausente no restore"
  ((keep)) && log "restore mantido em $dest (apague depois: contem segredos em claro)"
  log "OK: restore de $name verificado"
}

main() {
  local cmd=${1:-backup}
  shift || true
  case $cmd in
    backup) cmd_backup "$@" ;;
    verify) cmd_verify "$@" ;;
    list) cmd_list ;;
    *) die "uso: $0 {backup [--force]|verify [--keep] [NOME]|list}" 2 ;;
  esac
}

[[ ${MERCURIO_BACKUP_LIB_ONLY:-0} == 1 ]] || main "$@"
