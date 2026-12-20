#!/usr/bin/env bash
set -euo pipefail

# Limpeza final dos recursos AWS substituidos pela OCI (t_0ebc3c63).
# O modo padrao e somente leitura. --execute so passa depois do fallback de
# 30 dias e depois que todo o preflight comprova autorizacao.

MODE="${1:---dry-run}"
NOT_BEFORE="2027-01-19T00:00:00Z"
ITEM_ID="euis57mjhjd5n4g2muf5bd4gi4"
BUCKETS=(infra-terraform-state-seila backup-longhorn-k3s)
LOCK_TABLE="infra-terraform-lock-table"

case "$MODE" in
  --dry-run|--execute) ;;
  *) echo "uso: AWS_PROFILE=<profile> $0 [--dry-run|--execute]" >&2; exit 2 ;;
esac

: "${AWS_PROFILE:?defina AWS_PROFILE com um profile autorizado}"
for required_command in aws jq op date; do
  command -v "$required_command" >/dev/null || { echo "comando ausente: $required_command" >&2; exit 1; }
done

if [[ "$MODE" == "--execute" ]]; then
  now="$(date -u +%s)"
  not_before_epoch="$(date -u -d "$NOT_BEFORE" +%s)"
  if (( now < not_before_epoch )); then
    echo "execucao bloqueada ate $NOT_BEFORE (fallback S3 de 30 dias)" >&2
    exit 1
  fi
fi

access_key_id="$(op item get "$ITEM_ID" --vault Lab-IAC --fields username --reveal)"
[[ -n "$access_key_id" ]] || { echo "access key legada nao encontrada no 1Password" >&2; exit 1; }

list_bucket_objects() {
  aws s3api list-object-versions --bucket "$1" --max-items 1000 --no-paginate --output json
}

empty_bucket() {
  local bucket="$1" page payload count
  while :; do
    page="$(list_bucket_objects "$bucket")"
    payload="$(jq -c '{Objects: (((.Versions // []) + (.DeleteMarkers // [])) | map({Key:.Key,VersionId:.VersionId})), Quiet: true}' <<<"$page")"
    count="$(jq '.Objects | length' <<<"$payload")"
    (( count > 0 )) || break
    aws s3api delete-objects --bucket "$bucket" --delete "$payload" >/dev/null
  done
}

printf 'mode=%s profile=%s not_before=%s\n' "$MODE" "$AWS_PROFILE" "$NOT_BEFORE"
authorization_incomplete=false
key_user=""
if key_result="$(aws iam get-access-key-last-used --access-key-id "$access_key_id" --output json 2>&1)"; then
  key_user="$(jq -r '.UserName // empty' <<<"$key_result")"
  if [[ -n "$key_user" ]]; then
    printf 'iam_access_key_user=%s action=%s\n' "$key_user" "$([[ "$MODE" == "--execute" ]] && echo deactivate-and-delete || echo would-deactivate-and-delete)"
  else
    echo 'iam_access_key=already-absent'
  fi
else
  echo 'iam_access_key=inaccessible (profile nao pode inspecionar/revogar)'
  authorization_incomplete=true
fi

present_buckets=()
for bucket in "${BUCKETS[@]}"; do
  if location_result="$(aws s3api get-bucket-location --bucket "$bucket" --output json 2>&1)"; then
    if page="$(list_bucket_objects "$bucket" 2>&1)"; then
      versions="$(jq '(.Versions // []) | length' <<<"$page")"
      markers="$(jq '(.DeleteMarkers // []) | length' <<<"$page")"
      printf 'bucket=%s versions_first_page=%s delete_markers_first_page=%s action=%s\n' \
        "$bucket" "$versions" "$markers" "$([[ "$MODE" == "--execute" ]] && echo empty-and-delete || echo would-empty-and-delete)"
      present_buckets+=("$bucket")
    else
      printf 'bucket=%s inaccessible (profile nao pode listar/apagar)\n' "$bucket"
      authorization_incomplete=true
    fi
  elif grep -qE 'NoSuchBucket|Not Found|404' <<<"$location_result"; then
    printf 'bucket=%s already-absent\n' "$bucket"
  else
    printf 'bucket=%s inaccessible (profile nao pode inspecionar/apagar)\n' "$bucket"
    authorization_incomplete=true
  fi
done

table_present=false
if table_result="$(aws dynamodb describe-table --table-name "$LOCK_TABLE" --output json 2>&1)"; then
  table_present=true
  printf 'dynamodb_table=%s action=%s\n' "$LOCK_TABLE" "$([[ "$MODE" == "--execute" ]] && echo delete || echo would-delete)"
elif grep -q 'ResourceNotFoundException' <<<"$table_result"; then
  printf 'dynamodb_table=%s already-absent\n' "$LOCK_TABLE"
else
  printf 'dynamodb_table=%s inaccessible (profile nao pode inspecionar/apagar)\n' "$LOCK_TABLE"
  authorization_incomplete=true
fi

if [[ "$authorization_incomplete" == true ]]; then
  echo 'profile sem autorizacao comprovavel para a limpeza completa' >&2
  exit 3
fi

if [[ "$MODE" == "--execute" ]]; then
  for bucket in "${present_buckets[@]}"; do
    empty_bucket "$bucket"
    aws s3api delete-bucket --bucket "$bucket"
  done
  if [[ "$table_present" == true ]]; then
    aws dynamodb delete-table --table-name "$LOCK_TABLE" >/dev/null
    aws dynamodb wait table-not-exists --table-name "$LOCK_TABLE"
  fi
  if [[ -n "$key_user" ]]; then
    aws iam update-access-key --user-name "$key_user" --access-key-id "$access_key_id" --status Inactive
    aws iam delete-access-key --user-name "$key_user" --access-key-id "$access_key_id"
  fi
fi

echo 'concluido'
