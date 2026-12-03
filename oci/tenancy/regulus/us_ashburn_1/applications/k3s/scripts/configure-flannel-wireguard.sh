#!/usr/bin/env bash
# Troca o backend do flannel de vxlan para wireguard com PSK, num node.
#
# Uso (como root, chamado pelo deploy.sh):
#   printf '%s\n' "$PSK" | bash configure-flannel-wireguard.sh <server|agent>
#   bash configure-flannel-wireguard.sh rollback
#
# O PSK chega por stdin, nunca por argumento: argumento aparece no `ps` de
# qualquer usuario do host.
#
# Por que: com vxlan o trafego entre pods de nodes diferentes (Rakazo API na
# danebola falando com o Postgres na regulus, replicas do Longhorn, etc.) cruza
# a VCN SEM cifra. O wireguard cifra; o PSK simetrico de 32 bytes entra na
# derivacao de chave junto com o Curve25519, o que torna o tunel resistente a
# computador quantico mesmo que o X25519 caia.
set -euo pipefail

MODE="${1:-}"
CONF=/etc/rancher/k3s/flannel-wg.json
DROPIN=/etc/rancher/k3s/config.yaml.d/50-flannel-wireguard.yaml
WG_PORT=51820
VCN_CIDR=10.20.0.0/16

unit() {
  if systemctl is-enabled --quiet k3s 2>/dev/null; then
    echo k3s
  else
    echo k3s-agent
  fi
}

if [ "$MODE" = rollback ]; then
  rm -f "$CONF" "$DROPIN"
  ip link del flannel-wg 2>/dev/null || true
  systemctl restart "$(unit)"
  echo "ROLLBACK: $(unit) reiniciado com o backend padrao (vxlan)."
  exit 0
fi

case "$MODE" in
  server|agent) ;;
  *) echo "ERROR: modo invalido: '$MODE' (server|agent|rollback)"; exit 1 ;;
esac

IFS= read -r PSK || true
if [ "$(printf '%s' "$PSK" | base64 -d 2>/dev/null | wc -c)" != 32 ]; then
  echo "ERROR: PSK ausente ou invalido (precisa ser base64 de 32 bytes)."
  exit 1
fi

# wg (wireguard-tools) so serve para verificar: o tunel em si e do kernel.
if ! command -v wg >/dev/null; then
  for i in $(seq 1 30); do
    apt-get -o DPkg::Lock::Timeout=600 install -y -q wireguard-tools >/dev/null 2>&1 && break
    sleep 10
  done
  command -v wg >/dev/null || { echo "ERROR: nao instalou wireguard-tools."; exit 1; }
fi

# A imagem da OCI fecha o INPUT com REJECT. So a VCN fala com a porta do tunel.
if ! iptables -C INPUT -s "$VCN_CIDR" -p udp --dport "$WG_PORT" -j ACCEPT 2>/dev/null; then
  iptables -I INPUT -s "$VCN_CIDR" -p udp --dport "$WG_PORT" -j ACCEPT
  netfilter-persistent save >/dev/null
fi

install -d -m 755 /etc/rancher/k3s/config.yaml.d
new_conf=$(mktemp); new_dropin=$(mktemp)
trap 'rm -f "$new_conf" "$new_dropin"' EXIT

# Mesmo formato que o k3s gera para wireguard-native, mais o PSK. Com
# flannel-conf o k3s usa este arquivo tal como esta (ConfOverride).
printf '{\n  "Network": "10.42.0.0/16",\n  "EnableIPv4": true,\n  "EnableIPv6": false,\n  "IPv6Network": "::/0",\n  "Backend": {\n    "Type": "wireguard",\n    "PSK": "%s",\n    "PersistentKeepaliveInterval": 25,\n    "Mode": "separate"\n  }\n}\n' "$PSK" > "$new_conf"

# flannel-backend e flag so de server; no agent o config file leva so o conf.
if [ "$MODE" = server ]; then
  printf 'flannel-backend: wireguard-native\nflannel-conf: %s\n' "$CONF" > "$new_dropin"
else
  printf 'flannel-conf: %s\n' "$CONF" > "$new_dropin"
fi

changed=false
cmp -s "$new_conf" "$CONF" 2>/dev/null || changed=true
cmp -s "$new_dropin" "$DROPIN" 2>/dev/null || changed=true
install -m 600 "$new_conf" "$CONF"
install -m 644 "$new_dropin" "$DROPIN"

if [ "$changed" = false ] && [ -d /sys/class/net/flannel-wg ]; then
  echo "UNCHANGED: wireguard ja ativo com este PSK."
  exit 0
fi

# Sem apagar o flannel.1, as rotas vxlan para as subnets dos outros nodes
# disputam com as do flannel-wg.
ip link del flannel.1 2>/dev/null || true
systemctl restart "$(unit)"
echo "RESTARTED: $(unit) com backend wireguard."
