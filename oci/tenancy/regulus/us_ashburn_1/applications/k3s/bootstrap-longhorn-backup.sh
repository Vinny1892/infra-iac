#!/usr/bin/env bash
# Materializa a credencial OCI S3-compat do Longhorn no Kubernetes. A chave e
# criada exclusivamente pelo apply unico do dono; este bootstrap nunca cria IAM.
set -euo pipefail

KUBECONFIG_PATH="${K3S_OCI_KUBECONFIG:-$HOME/.kube/k3s-oci.yaml}"
KUBECTL=(kubectl --kubeconfig "$KUBECONFIG_PATH")
VAULT="Lab-IAC"
S3_ITEM="Longhorn OCI Object Storage"
RCON_ITEM="Minecraft RCON"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

require() {
  command -v "$1" >/dev/null || { echo "ERROR: $1 nao encontrado" >&2; exit 1; }
}

for command in kubectl op jq openssl; do require "$command"; done

op item get "$S3_ITEM" --vault "$VAULT" --format json >/dev/null 2>&1 \
  || { echo "ERROR: item $VAULT/$S3_ITEM ausente; execute primeiro o apply unico do dono" >&2; exit 1; }

if ! op item get "$RCON_ITEM" --vault "$VAULT" --format json >"$TMP_DIR/rcon-item.json" 2>/dev/null; then
  rcon_password="$(openssl rand -base64 32)"
  op item template get Password | jq \
    --arg title "$RCON_ITEM" \
    --arg password "$rcon_password" \
    '.title = $title | .fields |= map(if .id == "password" then .value = $password else . end)' \
    | op item create --vault "$VAULT" - >/dev/null
fi

# `op read` imprime newline. Kubernetes preserva bytes de --from-file, entao
# remover esse byte aqui e essencial: ele invalida a assinatura SigV4.
#
# A senha do RCON nao e mais lida aqui — o item acima continua sendo criado
# porque o ESO precisa que ele exista, mas quem materializa o Secret e o
# ExternalSecret.
printf %s "$(op read "op://$VAULT/$S3_ITEM/username")" >"$TMP_DIR/AWS_ACCESS_KEY_ID"
printf %s "$(op read "op://$VAULT/$S3_ITEM/password")" >"$TMP_DIR/AWS_SECRET_ACCESS_KEY"
printf %s "$(op read "op://$VAULT/$S3_ITEM/AWS_ENDPOINTS")" >"$TMP_DIR/AWS_ENDPOINTS"
printf %s "$(op read "op://$VAULT/$S3_ITEM/VIRTUAL_HOSTED_STYLE")" >"$TMP_DIR/VIRTUAL_HOSTED_STYLE"
printf %s "$(op read "op://$VAULT/$S3_ITEM/AWS_REGION")" >"$TMP_DIR/AWS_REGION"
chmod 600 "$TMP_DIR"/*

"${KUBECTL[@]}" get namespace minecraft >/dev/null 2>&1 || "${KUBECTL[@]}" create namespace minecraft

# Nome novo (longhorn-oci-backup), nao o antigo longhorn-aws-backup: o Secret
# antigo, com a chave AWS, fica intocado no cluster ate o desligamento do S3,
# para que reverter o BackupTarget para o S3 seja so reverter o PR.
"${KUBECTL[@]}" -n longhorn-system create secret generic longhorn-oci-backup \
  --from-file=AWS_ACCESS_KEY_ID="$TMP_DIR/AWS_ACCESS_KEY_ID" \
  --from-file=AWS_SECRET_ACCESS_KEY="$TMP_DIR/AWS_SECRET_ACCESS_KEY" \
  --from-file=AWS_ENDPOINTS="$TMP_DIR/AWS_ENDPOINTS" \
  --from-file=VIRTUAL_HOSTED_STYLE="$TMP_DIR/VIRTUAL_HOSTED_STYLE" \
  --from-file=AWS_REGION="$TMP_DIR/AWS_REGION" \
  --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -

# O Secret minecraft-rcon NAO e criado aqui: veio para o ESO
# (argocd/manifests/minecraft/external-secret.yaml). Quem o consome — deployment
# e CronJob de backup — vem do ArgoCD, depois do ESO existir.
#
# A credencial S3-compat continua neste script porque restore_minecraft_data
# precisa dela antes de o deploy_root_app instalar o ESO. A origem agora e OCI.

echo "Bootstrap concluido: credencial OCI S3-compat materializada no Kubernetes."
