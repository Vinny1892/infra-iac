#!/usr/bin/env bash
# Busca o kubeconfig do k3s pelo caminho privado e o grava apontando para a API.
#
# SSH (62222) e a API (6443) so sao alcancaveis pela VCN. Rode de dentro dela
# (mercurio) ou com tunel do OCI Bastion — ver o cabecalho de
# scripts/oci-owner-apply.sh.
#
# Variaveis:
#   K3S_USE_MERCURIO_KEY=true  usa op://Lab-IAC/Mercurio SSH (agentes no mercurio);
#                              sem ela, a chave do operador op://Personal/Pessoal.
#   REGULUS_SSH_HOST/PORT      destino do SSH (padrao: IP privado da vm-regulus, 62222).
#                              Com tunel do Bastion: 127.0.0.1 e a porta local.
#   REGULUS_SSH_HOST_KEY_SHA256 fingerprint Ed25519 obtido via console/Bastion;
#                              veja docs/OCI-SSH-HOST-KEYS.md.
#   K3S_API_SERVER             URL gravada no kubeconfig (padrao: https://<IP privado>:6443).
#                              Com tunel do Bastion: https://127.0.0.1:<porta local>
#                              (127.0.0.1 e o IP privado ja estao no certificado da API).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OCI_UNIT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

SSH_USER="ubuntu"
REGULUS_SSH_HOST_KEY_SHA256="${REGULUS_SSH_HOST_KEY_SHA256:?Obtenha o fingerprint via console/Bastion; veja docs/OCI-SSH-HOST-KEYS.md}"
if [[ ! "$REGULUS_SSH_HOST_KEY_SHA256" =~ ^SHA256:[A-Za-z0-9+/]+={0,2}$ ]]; then
  echo "ERROR: REGULUS_SSH_HOST_KEY_SHA256 invalido (esperado SHA256:<base64>); veja docs/OCI-SSH-HOST-KEYS.md." >&2
  exit 1
fi
KUBECONFIG_PATH="${K3S_OCI_KUBECONFIG:-$HOME/.kube/k3s-oci.yaml}"

# Nunca ~/.ssh/id_ed25519 como fallback (CLAUDE.md): a chave vem do 1Password.
if [ "${K3S_USE_MERCURIO_KEY:-false}" = "true" ]; then
  SSH_KEY_REF="op://Lab-IAC/Mercurio SSH/private key"
else
  SSH_KEY_REF="op://Personal/Pessoal/private key?ssh-format=openssh"
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
SSH_KEY="$TMP_DIR/key"
KNOWN_HOSTS_FILE="$TMP_DIR/known_hosts"
CANDIDATES="$TMP_DIR/host-key-candidates"
op read --out-file "$SSH_KEY" --file-mode 0600 --force "$SSH_KEY_REF" >/dev/null
install -m 600 /dev/null "$KNOWN_HOSTS_FILE"

PRIVATE_IP=$(cd "$OCI_UNIT_DIR/applications/compute/vm" && terragrunt output -raw instance_private_ip 2>/dev/null)
if ! [[ "$PRIVATE_IP" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
  echo "ERROR: nao consegui ler o IP privado da vm-regulus (output instance_private_ip)." >&2
  exit 1
fi

# A porta padrao e a 62222: a 22 da vm-regulus e o Cowrie, que aceitaria a
# conexao e devolveria um k3s.yaml que nao existe.
SSH_HOST="${REGULUS_SSH_HOST:-$PRIVATE_IP}"
SSH_PORT="${REGULUS_SSH_PORT:-62222}"
API_SERVER="${K3S_API_SERVER:-https://$PRIVATE_IP:6443}"
SSH_OPTS=(
  -o StrictHostKeyChecking=yes
  -o UserKnownHostsFile="$KNOWN_HOSTS_FILE"
  -o LogLevel=ERROR
  -o ConnectTimeout=15
)

ssh-keyscan -T 10 -p "$SSH_PORT" -t ed25519 "$SSH_HOST" 2>/dev/null > "$CANDIDATES"
while IFS= read -r line; do
  actual=$(printf '%s\n' "$line" | ssh-keygen -lf - -E sha256 | awk '{print $2}')
  if [ "$actual" = "$REGULUS_SSH_HOST_KEY_SHA256" ]; then
    printf '%s\n' "$line" >> "$KNOWN_HOSTS_FILE"
  fi
done < "$CANDIDATES"
if [ ! -s "$KNOWN_HOSTS_FILE" ]; then
  echo "ERROR: host key da vm-regulus nao confere com o fingerprint confiavel." >&2
  exit 1
fi

echo "SSH: $SSH_HOST:$SSH_PORT  API: $API_SERVER"
mkdir -p "$(dirname "$KUBECONFIG_PATH")"
ssh -i "$SSH_KEY" -p "$SSH_PORT" "${SSH_OPTS[@]}" "$SSH_USER@$SSH_HOST" \
  "sudo cat /etc/rancher/k3s/k3s.yaml" > "$TMP_DIR/k3s.yaml"
if ! grep -q 'https://127.0.0.1:6443' "$TMP_DIR/k3s.yaml"; then
  echo "ERROR: o k3s.yaml lido nao tem o server esperado; nada foi gravado." >&2
  exit 1
fi
sed "s#https://127.0.0.1:6443#$API_SERVER#g" "$TMP_DIR/k3s.yaml" > "$TMP_DIR/out.yaml"
# So substitui o kubeconfig em uso depois de provar que o novo funciona.
kubectl --kubeconfig "$TMP_DIR/out.yaml" get nodes
install -m 600 "$TMP_DIR/out.yaml" "$KUBECONFIG_PATH"
echo "Kubeconfig salvo em $KUBECONFIG_PATH"
