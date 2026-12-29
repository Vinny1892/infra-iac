#!/usr/bin/env bash
# Materializa a credencial OCI S3-compat do Longhorn no Kubernetes. A chave e
# criada exclusivamente pelo apply unico do dono; este bootstrap nunca cria IAM.
set -euo pipefail

KUBECONFIG_PATH="${K3S_OCI_KUBECONFIG:-$HOME/.kube/k3s-oci.yaml}"
KUBECTL=(kubectl --kubeconfig "$KUBECONFIG_PATH")
VAULT="Lab-IAC"
S3_ITEM="Longhorn OCI Object Storage"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

require() {
  command -v "$1" >/dev/null || { echo "ERROR: $1 nao encontrado" >&2; exit 1; }
}

for command in kubectl op; do require "$command"; done

op item get "$S3_ITEM" --vault "$VAULT" --format json >/dev/null 2>&1 \
  || { echo "ERROR: item $VAULT/$S3_ITEM ausente; execute primeiro o apply unico do dono" >&2; exit 1; }

# `op read` imprime newline. Kubernetes preserva bytes de --from-file, entao
# remover esse byte aqui e essencial: ele invalida a assinatura SigV4.
printf %s "$(op read "op://$VAULT/$S3_ITEM/username")" >"$TMP_DIR/AWS_ACCESS_KEY_ID"
printf %s "$(op read "op://$VAULT/$S3_ITEM/password")" >"$TMP_DIR/AWS_SECRET_ACCESS_KEY"
printf %s "$(op read "op://$VAULT/$S3_ITEM/AWS_ENDPOINTS")" >"$TMP_DIR/AWS_ENDPOINTS"
printf %s "$(op read "op://$VAULT/$S3_ITEM/VIRTUAL_HOSTED_STYLE")" >"$TMP_DIR/VIRTUAL_HOSTED_STYLE"
printf %s "$(op read "op://$VAULT/$S3_ITEM/AWS_REGION")" >"$TMP_DIR/AWS_REGION"
chmod 600 "$TMP_DIR"/*

# O bootstrap cria somente a credencial OCI. A credencial AWS legada foi
# retirada do cluster depois do gate de sete dias da migracao.
"${KUBECTL[@]}" -n longhorn-system create secret generic longhorn-oci-backup \
  --from-file=AWS_ACCESS_KEY_ID="$TMP_DIR/AWS_ACCESS_KEY_ID" \
  --from-file=AWS_SECRET_ACCESS_KEY="$TMP_DIR/AWS_SECRET_ACCESS_KEY" \
  --from-file=AWS_ENDPOINTS="$TMP_DIR/AWS_ENDPOINTS" \
  --from-file=VIRTUAL_HOSTED_STYLE="$TMP_DIR/VIRTUAL_HOSTED_STYLE" \
  --from-file=AWS_REGION="$TMP_DIR/AWS_REGION" \
  --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -

# O Minecraft (e o restore_minecraft_data, que precisava desta credencial antes
# do ESO existir) foi descomissionado em 29/12/2026 (t_2dd743dc). A credencial
# segue aqui porque o BackupTarget do Longhorn depende dela desde o primeiro
# sync. O item "Minecraft RCON" do 1Password nao e mais criado nem lido.

echo "Bootstrap concluido: credencial OCI S3-compat materializada no Kubernetes."
