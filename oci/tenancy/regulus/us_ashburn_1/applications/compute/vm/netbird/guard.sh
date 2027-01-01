#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin
readonly iface=nb-regulus unit=netbird-regulus.service table=regulus_netbird
readonly renderer=/usr/local/libexec/regulus-netbird-render.py
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $EUID == 0 && $(hostname -s) == vm-regulus-vnic && $(uname -m) == aarch64 ]] || fail 'alvo incorreto: somente Regulus arm64'
ip -4 -o addr show dev enp0s6 | grep -E ' 10\.20\.1\.[0-9]{1,3}/24 ' >/dev/null || fail 'VNIC Regulus nao confirmada na subnet'
[[ ${1-} =~ ^(close|open|remove)$ ]] || fail 'uso: guard close|open PC_IP REGULUS_IP|remove'
exec 9>/run/regulus-netbird-guard.lock
flock -x 9
case "$1" in
  close)
    [[ $# == 1 ]] || fail 'close nao aceita argumentos'
    rendered=$(python3 "$renderer" closed)
    ;;
  open)
    [[ $# == 3 ]] || fail 'open exige os dois IPs overlay'
    rendered=$(python3 "$renderer" open "$2" "$3")
    systemctl is-active --quiet "$unit" || fail 'daemon nao esta ativo'
    ip -d -j link show dev "$iface" | python3 -c 'import json, sys; d = json.load(sys.stdin); sys.exit(not (len(d) == 1 and d[0].get("linkinfo", {}).get("info_kind") == "wireguard"))' || fail 'interface WireGuard nativa nao confirmada'
    ip -4 -o addr show dev "$iface" | awk -v wanted="$3" '{split($4, a, "/"); if (a[1] == wanted) ok=1} END {exit !ok}' || fail 'IP overlay local nao confere'
    ;;
  remove)
    [[ $# == 1 ]] || fail 'remove nao aceita argumentos'
    case $(systemctl show -p ActiveState --value "$unit") in
      inactive|failed) ;;
      *) fail 'nao remover guard com daemon em transicao ou ativo' ;;
    esac
    links=$(ip -o link show)
    [[ $links != *": $iface:"* && $links != *": $iface@"* ]] || fail 'interface ainda existe; manter guard bloqueado'
    tables=$(nft list tables)
    if grep -Fxq "table inet $table" <<< "$tables"; then
      nft delete table inet "$table"
    fi
    exit 0
    ;;
esac
printf '%s\n' "$rendered" | nft -c -f -
printf '%s\n' "$rendered" | nft -f -
