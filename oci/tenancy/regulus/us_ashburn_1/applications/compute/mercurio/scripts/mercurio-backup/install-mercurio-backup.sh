#!/usr/bin/env bash
# Instala o backup remoto do mercurio como TIMER SYSTEMD DE USUARIO do hermes.
# Roda como o proprio usuario hermes (o Leo), sem root e sem passo manual:
#
#   bash oci/tenancy/regulus/us_ashburn_1/applications/compute/mercurio/scripts/mercurio-backup/install-mercurio-backup.sh
#
# Por que timer de usuario: o agente nao tem root no mercurio. O
# hermes-gateway.service (unit de sistema) declara Wants=user@10000.service,
# entao o gerenciador systemd do hermes sobe no boot junto com o gateway e os
# timers habilitados em ~/.config/systemd/user voltam sozinhos apos reboot,
# sem linger. O instalador confere isso e falha se deixar de valer.
#
# Idempotente: reexecutar so atualiza o que mudou.
#   - oci-cli fixado via `uv tool` (sem chave: o script usa instance principal);
#   - script + chave PUBLICA de backup copiados para ~/.local/lib/mercurio-backup;
#   - units mercurio-backup{,-verify}.{service,timer} habilitadas.
# gpg, zstd, sqlite3, jq e op ja fazem parte da imagem do mercurio.
set -euo pipefail

OCI_CLI_VERSION=${OCI_CLI_VERSION:-3.98.0}
OCI_CLI_PYTHON=${OCI_CLI_PYTHON:-3.12}
SELF_DIR=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
PREFIX=${MERCURIO_BACKUP_PREFIX:-$HOME/.local}
LIB_DIR=$PREFIX/lib/mercurio-backup
UNIT_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
GATEWAY_UNIT=${MERCURIO_GATEWAY_UNIT:-hermes-gateway.service}
UNITS=(mercurio-backup.service mercurio-backup.timer
  mercurio-backup-verify.service mercurio-backup-verify.timer)
TIMERS=(mercurio-backup.timer mercurio-backup-verify.timer)

log() { printf '==> %s\n' "$*"; }
die() {
  printf 'ERRO: %s\n' "$*" >&2
  exit 1
}

[[ $(id -u) != 0 ]] || die "rode como o usuario hermes, nao como root"
uid=$(id -u)
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$uid}

for b in gpg zstd sqlite3 tar jq flock op uv; do
  command -v "$b" >/dev/null || die "dependencia ausente: $b"
done

log "o systemd do usuario sobe no boot?"
if [[ ! -e /var/lib/systemd/linger/$(id -un) ]] &&
  ! systemctl show "$GATEWAY_UNIT" -p Wants --value | tr ' ' '\n' | grep -qx "user@${uid}.service"; then
  die "$GATEWAY_UNIT sem Wants=user@${uid}.service e sem linger: o timer nao voltaria apos reboot"
fi
state=$(systemctl --user is-system-running 2>/dev/null || true)
[[ $state == running || $state == degraded ]] ||
  die "systemd --user indisponivel (estado '$state', XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR)"

log "oci-cli $OCI_CLI_VERSION"
if [[ $("$PREFIX/bin/oci" --version 2>/dev/null || true) != "$OCI_CLI_VERSION" ]]; then
  # Segunda tentativa com --refresh e copia: um cache do uv truncado (disco
  # cheio no mercurio em 2026-12-14) quebra o hardlink com "No such file".
  uv tool install --force --python "$OCI_CLI_PYTHON" "oci-cli==$OCI_CLI_VERSION" >/dev/null ||
    UV_LINK_MODE=copy uv tool install --force --refresh --python "$OCI_CLI_PYTHON" \
      "oci-cli==$OCI_CLI_VERSION" >/dev/null
fi
[[ $("$PREFIX/bin/oci" --version) == "$OCI_CLI_VERSION" ]] || die "oci-cli nao ficou em $OCI_CLI_VERSION"

log "script e chave publica em $LIB_DIR"
mkdir -p "$LIB_DIR"
install -m 0755 "$SELF_DIR/mercurio-backup.sh" "$LIB_DIR/mercurio-backup.sh"
install -m 0644 "$SELF_DIR/backup-pubkey.asc" "$LIB_DIR/backup-pubkey.asc"

log "units em $UNIT_DIR"
mkdir -p "$UNIT_DIR"
for u in "${UNITS[@]}"; do
  install -m 0644 "$SELF_DIR/systemd/$u" "$UNIT_DIR/$u"
done
systemctl --user daemon-reload
systemctl --user enable --now "${TIMERS[@]}"
for t in "${TIMERS[@]}"; do
  [[ $(systemctl --user is-enabled "$t") == enabled ]] || die "$t nao ficou enabled"
  [[ $(systemctl --user is-active "$t") == active ]] || die "$t nao ficou active"
done
systemctl --user list-timers 'mercurio-backup*' --no-pager
log "OK"
