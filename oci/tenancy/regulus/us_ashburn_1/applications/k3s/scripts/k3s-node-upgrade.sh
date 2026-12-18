#!/usr/bin/env bash
# Passo local (root, no node) do `deploy.sh upgrade-k3s` / `rollback-k3s`.
#
# Quem orquestra e o deploy.sh: gates, cordon, espera de Ready e uncordon
# acontecem la, pela API. Aqui ficam so as operacoes que exigem root no host:
#
#   status    imprime VERSION, BINARY_SHA256 e ACTIVE do k3s deste node
#   snapshot  (server) para o k3s, copia server/db/ + server/token para
#             $BACKUP_ROOT/<versao-antiga>-<ts>/ e sobe de novo
#   restore   (server) com o k3s parado, troca server/db/ e token pelos do
#             snapshot UPG_RESTORE_DIR; o k3s so volta no `install` seguinte
#   install   instala UPG_VERSION com o binario verificado por sha256
#
# Parametros por ambiente, com prefixo UPG_ de proposito: o instalador do k3s
# grava no .env do servico TODA variavel K3S_* do ambiente, e um parametro com
# esse prefixo viraria configuracao persistente do node.
set -euo pipefail
umask 077

BIN="${UPG_BIN:-/usr/local/bin/k3s}"
UNIT_DIR="${UPG_UNIT_DIR:-/etc/systemd/system}"
DATA_DIR="${UPG_DATA_DIR:-/var/lib/rancher/k3s}"
SERVER_DIR="$DATA_DIR/server"
BACKUP_ROOT="$DATA_DIR/upgrade-backup"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

UPG_ROLE="${UPG_ROLE:-}"
case "$UPG_ROLE" in
  server) SVC=k3s ;;
  agent) SVC=k3s-agent ;;
  *) die "UPG_ROLE deve ser server ou agent (veio '$UPG_ROLE')" ;;
esac
UNIT="$UNIT_DIR/$SVC.service"
# Mesmo caminho que o instalador usa (FILE_K3S_ENV=${SYSTEMD_DIR}/${SERVICE_K3S}.env).
ENV_FILE="$UNIT.env"

current_version() {
  "$BIN" --version | awk 'NR==1{print $3}'
}

binary_sha() {
  sha256sum "$BIN" | awk '{print $1}'
}

# Argumentos do ExecStart da unit, um por linha.
#
# "Mesmas flags" quer dizer as que o node roda HOJE, nao as que o repositorio
# acha que ele roda: a vm-regulus nasceu do user_data (get.k3s.io), e o
# configure-regulus-host.sh reescreveu depois o --write-kubeconfig-mode. Por
# isso as flags saem da unit instalada. O instalador grava cada argumento numa
# linha, entre aspas simples, com " \" no fim; a forma inline (tudo na linha do
# ExecStart) tambem e aceita.
unit_exec_args() {
  local unit="$1" line on=false
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$on" = false ]; then
      case "$line" in
        ExecStart=*) on=true ;;
        *) continue ;;
      esac
      line="${line#ExecStart=}"
      # Descarta o caminho do binario.
      line="${line#"${line%%[[:space:]]*}"}"
      local cont=false
      case "$line" in *\\) cont=true; line="${line%\\}" ;; esac
      local w
      for w in $line; do printf '%s\n' "$w"; done
      [ "$cont" = true ] || return 0
      continue
    fi
    local cont=false
    case "$line" in *\\) cont=true; line="${line%\\}" ;; esac
    # apara espacos e as aspas simples do formato do instalador
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    line="${line#\'}"
    line="${line%\'}"
    [ -n "$line" ] && printf '%s\n' "$line"
    [ "$cont" = true ] || return 0
  done < "$unit"
}

has_arg() {
  local want="$1" a
  shift
  for a in "$@"; do [ "$a" = "$want" ] && return 0; done
  return 1
}

# Le e valida as flags atuais. Aborta ANTES de tocar em qualquer coisa se a unit
# nao tiver o modo esperado ou tiver perdido alguma flag de que o cluster
# depende: reinstalar com flags erradas religaria o Traefik/ServiceLB embutidos
# (disputando hostPort 80/443 com o nosso Traefik) ou soltaria o Minecraft da
# danebola.
load_exec_args() {
  [ -f "$UNIT" ] || die "unit $UNIT nao existe; o k3s $UPG_ROLE nao esta instalado aqui."
  mapfile -t EXEC_ARGS < <(unit_exec_args "$UNIT")
  [ "${#EXEC_ARGS[@]}" -gt 0 ] || die "nao consegui ler o ExecStart de $UNIT."
  [ "${EXEC_ARGS[0]}" = "$UPG_ROLE" ] || die "unit em modo '${EXEC_ARGS[0]}', esperado '$UPG_ROLE'."
  if [ "$UPG_ROLE" = server ]; then
    has_arg --disable=traefik "${EXEC_ARGS[@]}" || die "ExecStart sem --disable=traefik."
    has_arg --disable=servicelb "${EXEC_ARGS[@]}" || die "ExecStart sem --disable=servicelb."
  else
    has_arg workload=minecraft "${EXEC_ARGS[@]}" || die "ExecStart sem --node-label workload=minecraft."
  fi
}

cmd_status() {
  echo "VERSION=$(current_version)"
  echo "BINARY_SHA256=$(binary_sha)"
  echo "ACTIVE=$(systemctl is-active "$SVC" 2>/dev/null || true)"
}

# Snapshot do datastore sqlite (kine). O parecer t_004d2f63 confirmou sqlite
# (sem --cluster-init nem --datastore-endpoint); com etcd embutido o caminho
# certo seria `k3s etcd-snapshot save`, e este script se recusa a seguir.
cmd_snapshot() {
  [ "$UPG_ROLE" = server ] || die "snapshot so existe no server."
  [ -f "$SERVER_DIR/db/state.db" ] || die "$SERVER_DIR/db/state.db ausente: datastore nao e sqlite."
  [ ! -e "$SERVER_DIR/db/etcd" ] || die "etcd embutido detectado: use 'k3s etcd-snapshot save'."
  [ -f "$SERVER_DIR/token" ] || die "$SERVER_DIR/token ausente."

  local old ts dir sums
  old=$(current_version)
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  dir="$BACKUP_ROOT/$old-$ts"
  install -d -m 700 "$BACKUP_ROOT" "$dir"

  # Copia com o k3s parado: o sqlite em uso pode estar no meio de um WAL e a
  # copia sairia inconsistente. KillMode=process mantem os containers vivos,
  # entao parar o k3s derruba so a API por alguns segundos.
  systemctl stop "$SVC"
  # O k3s volta mesmo se a copia falhar: deixar o control plane parado e pior
  # do que ficar sem snapshot (e sem snapshot o upgrade nao segue).
  trap 'systemctl start "$SVC"' EXIT
  cp -a "$SERVER_DIR/db" "$dir/db" || die "copia do db falhou"
  cp -a "$SERVER_DIR/token" "$dir/token" || die "copia do token falhou"
  cp -p "$BIN" "$dir/k3s-$old" || die "copia do binario falhou"
  sums=$(cd "$dir" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum)
  printf '%s\n' "$sums" > "$dir/SHA256SUMS"
  systemctl start "$SVC"
  trap - EXIT
  echo "SNAPSHOT_DIR=$dir"
}

# Restaura um snapshot tirado por cmd_snapshot. DESTRUTIVO: o estado do
# cluster volta ao momento do snapshot. O db/ e o token atuais nao sao
# apagados, so renomeados (*.pre-restore-<ts>), para o restore em si ter volta.
cmd_restore() {
  [ "$UPG_ROLE" = server ] || die "restore so existe no server."
  local dir ts
  dir=$(realpath -e "${UPG_RESTORE_DIR:?UPG_RESTORE_DIR obrigatorio}") || die "snapshot inexistente."
  case "$dir" in
    "$BACKUP_ROOT"/*) ;;
    *) die "$dir esta fora de $BACKUP_ROOT." ;;
  esac
  [ -f "$dir/db/state.db" ] || die "$dir sem db/state.db."
  [ -f "$dir/token" ] || die "$dir sem token."
  [ -f "$dir/SHA256SUMS" ] || die "$dir sem SHA256SUMS."
  (cd "$dir" && sha256sum --quiet -c SHA256SUMS) || die "snapshot $dir corrompido (SHA256SUMS nao confere)."

  ts=$(date -u +%Y%m%dT%H%M%SZ)
  systemctl stop "$SVC"
  mv "$SERVER_DIR/db" "$SERVER_DIR/db.pre-restore-$ts" || die "nao consegui guardar o db atual"
  cp -a "$dir/db" "$SERVER_DIR/db" || die "copia do db do snapshot falhou (o atual esta em db.pre-restore-$ts)"
  cp -a "$SERVER_DIR/token" "$SERVER_DIR/token.pre-restore-$ts"
  cp -a "$dir/token" "$SERVER_DIR/token"
  # O k3s fica parado de proposito: o `install` seguinte sobe a versao certa
  # sobre o datastore restaurado. Subir aqui seria rodar o binario novo sobre o
  # banco antigo.
  echo "RESTORED=$dir"
}

cmd_install() {
  : "${UPG_VERSION:?}" "${UPG_INSTALL_URL:?}" "${UPG_INSTALL_SHA256:?}" "${UPG_BINARY_SHA256:?}"
  [ "$(uname -m)" = aarch64 ] || die "arquitetura $(uname -m); o pin de binario e do k3s-arm64."
  load_exec_args

  local cur
  cur=$(current_version)
  # Idempotente: versao e binario ja batem com o pin. So garante o servico de
  # pe (depois de um restore ele fica parado ate aqui).
  if [ "$cur" = "$UPG_VERSION" ] && [ "$(binary_sha)" = "$UPG_BINARY_SHA256" ]; then
    systemctl is-active --quiet "$SVC" || systemctl start "$SVC"
    echo "ALREADY=$UPG_VERSION"
    return 0
  fi

  # Binario atual guardado como k3s-<versao>: e o caminho de volta mais curto.
  [ -e "$BIN-$cur" ] || cp -p "$BIN" "$BIN-$cur"

  local installer newbin cleanup_cmd
  installer=$(mktemp "${TMPDIR:-/tmp}/k3s-install.XXXXXX")
  newbin="$BIN.new.$$"
  # O trap EXIT roda depois de cmd_install retornar, quando os locais ja sairam
  # de escopo (sob `set -u` isso dava "installer: unbound variable" e rc=1 apos
  # o INSTALLED). Os caminhos entram no trap ja expandidos e escapados.
  printf -v cleanup_cmd 'rm -f -- %q %q' "$installer" "$newbin"
  # shellcheck disable=SC2064 # expandir agora e o objetivo
  trap "$cleanup_cmd" EXIT
  curl -fsSL "$UPG_INSTALL_URL" -o "$installer"
  printf '%s  %s\n' "$UPG_INSTALL_SHA256" "$installer" | sha256sum -c -

  # O sha do install.sh nao pina o binario: o instalador confere o download
  # contra o sha256sum-arm64.txt baixado da MESMA release, entao quem troca um
  # troca o outro. Aqui o binario e baixado e conferido contra o hash fixado no
  # repositorio, e o instalador roda com INSTALL_K3S_SKIP_DOWNLOAD.
  curl -fsSL "https://github.com/k3s-io/k3s/releases/download/${UPG_VERSION/+/%2B}/k3s-arm64" -o "$newbin"
  printf '%s  %s\n' "$UPG_BINARY_SHA256" "$newbin" | sha256sum -c -
  chmod 755 "$newbin"
  # rename atomico: o processo em execucao segue com o inode antigo.
  mv -f "$newbin" "$BIN"

  # O instalador reescreve o .env do servico com as K3S_* do ambiente. Sem
  # carregar o atual, o agent perderia K3S_URL/K3S_TOKEN e nao voltaria. O
  # token fica so neste processo root, no proprio node.
  if [ -f "$ENV_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
  fi
  # FORCE_RESTART: o binario ja foi trocado acima, entao o instalador veria
  # hashes iguais antes/depois e pularia o restart.
  INSTALL_K3S_VERSION="$UPG_VERSION" INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_FORCE_RESTART=true \
    sh "$installer" "${EXEC_ARGS[@]}"
  [ ! -f "$ENV_FILE" ] || chmod 600 "$ENV_FILE"

  [ "$(current_version)" = "$UPG_VERSION" ] || die "k3s --version nao mostra $UPG_VERSION."
  [ "$(binary_sha)" = "$UPG_BINARY_SHA256" ] || die "binario instalado nao confere com o pin."
  echo "INSTALLED=$UPG_VERSION"
}

if [ "${UPG_LIB_ONLY:-}" = 1 ]; then
  # shellcheck disable=SC2317 # o exit so roda quando executado, nao com source
  return 0 2>/dev/null || exit 0
fi

case "${1:-}" in
  status) cmd_status ;;
  snapshot) cmd_snapshot ;;
  restore) cmd_restore ;;
  install) cmd_install ;;
  *) die "uso: $0 status|snapshot|restore|install" ;;
esac
