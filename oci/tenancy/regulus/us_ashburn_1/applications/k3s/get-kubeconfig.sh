#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OCI_UNIT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

SSH_KEY="${SSH_KEY:?Defina SSH_KEY com o caminho da chave privada oficial}"
SSH_USER="ubuntu"
SSH_PORT="${REGULUS_SSH_PORT:-62222}"
REGULUS_SSH_HOST_KEY_SHA256="${REGULUS_SSH_HOST_KEY_SHA256:?Obtenha o fingerprint via console/Bastion; veja docs/OCI-SSH-HOST-KEYS.md}"
KUBECONFIG_PATH="${K3S_OCI_KUBECONFIG:-$HOME/.kube/k3s-oci.yaml}"
KNOWN_HOSTS_FILE=$(mktemp "${TMPDIR:-/tmp}/regulus-known-hosts.XXXXXX")
CANDIDATES=$(mktemp "${TMPDIR:-/tmp}/regulus-host-key-candidates.XXXXXX")
RAW_KUBECONFIG=$(mktemp "${TMPDIR:-/tmp}/k3s-oci-raw.XXXXXX")
cleanup() { rm -f "$KNOWN_HOSTS_FILE" "$CANDIDATES" "$RAW_KUBECONFIG"; }
trap cleanup EXIT
chmod 600 "$KNOWN_HOSTS_FILE" "$RAW_KUBECONFIG"

VM_IP=$(cd "$OCI_UNIT_DIR/applications/compute/vm" && terragrunt output -raw instance_public_ip 2>/dev/null)

echo "VM IP: $VM_IP"
ssh-keyscan -T 10 -p "$SSH_PORT" -t ed25519 "$VM_IP" 2>/dev/null > "$CANDIDATES"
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

mkdir -p "$(dirname "$KUBECONFIG_PATH")"
ssh -i "$SSH_KEY" -p "$SSH_PORT" \
  -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KNOWN_HOSTS_FILE" \
  "$SSH_USER@$VM_IP" "sudo cat /etc/rancher/k3s/k3s.yaml" > "$RAW_KUBECONFIG"
sed "s/127.0.0.1/$VM_IP/g" "$RAW_KUBECONFIG" > "$KUBECONFIG_PATH"
chmod 600 "$KUBECONFIG_PATH"
echo "Kubeconfig salvo em $KUBECONFIG_PATH"
kubectl --kubeconfig "$KUBECONFIG_PATH" get nodes
