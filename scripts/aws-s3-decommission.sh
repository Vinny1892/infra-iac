#!/usr/bin/env bash
set -euo pipefail

# Limpeza final, idempotente e fail-closed, dos recursos AWS substituidos pela
# OCI. O escopo e deliberadamente fixo; buckets fora desta lista nunca entram.

[[ $# -eq 1 ]] || { echo "uso: AWS_PROFILE=<profile> $0 --dry-run|--execute" >&2; exit 2; }
MODE="$1"
EXPECTED_ACCOUNT_ID="036785638465"
EXPECTED_REGION="us-east-1"
EXPECTED_KEY_USER="Longhorn"
NOT_BEFORE="2027-01-19T00:00:00Z"
DRY_RUN_MAX_AGE_SECONDS=86400
ITEM_ID="euis57mjhjd5n4g2muf5bd4gi4"
BUCKETS=(infra-terraform-state-seila backup-longhorn-k3s)
LOCK_TABLE="infra-terraform-lock-table"
RECEIPT_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/infra-iac"
RECEIPT_FILE="$RECEIPT_DIR/aws-s3-decommission-dry-run.json"

case "$MODE" in
  --dry-run|--execute) ;;
  *) echo "uso: AWS_PROFILE=<profile> $0 --dry-run|--execute" >&2; exit 2 ;;
esac

: "${AWS_PROFILE:?defina AWS_PROFILE explicitamente; default/ambiente implicito nao e aceito}"
for required_command in aws jq op date sha256sum; do
  command -v "$required_command" >/dev/null || { echo "comando ausente: $required_command" >&2; exit 1; }
done

script_sha256="$(sha256sum "${BASH_SOURCE[0]}" | awk '{print $1}')"
now="$(date -u +%s)"
not_before_epoch="$(date -u -d "$NOT_BEFORE" +%s)"

if [[ "$MODE" == "--execute" ]]; then
  if (( now < not_before_epoch )); then
    echo "execucao bloqueada ate $NOT_BEFORE (fallback S3 de 30 dias)" >&2
    exit 1
  fi
  if [[ ! -f "$RECEIPT_FILE" ]]; then
    echo "execute primeiro um --dry-run bem-sucedido com este profile (recibo ausente)" >&2
    exit 1
  fi
  receipt_profile="$(jq -r '.profile // empty' "$RECEIPT_FILE")"
  receipt_account="$(jq -r '.account_id // empty' "$RECEIPT_FILE")"
  receipt_sha256="$(jq -r '.script_sha256 // empty' "$RECEIPT_FILE")"
  receipt_epoch="$(jq -r '.created_at_epoch // 0' "$RECEIPT_FILE")"
  if [[ "$receipt_profile" != "$AWS_PROFILE" || "$receipt_account" != "$EXPECTED_ACCOUNT_ID" || "$receipt_sha256" != "$script_sha256" ]] ||
     ! [[ "$receipt_epoch" =~ ^[0-9]+$ ]] || (( now < receipt_epoch || now - receipt_epoch > DRY_RUN_MAX_AGE_SECONDS )); then
    echo "recibo de dry-run invalido, expirado ou gerado por outro profile/script; rode --dry-run novamente" >&2
    exit 1
  fi
fi

identity="$(aws sts get-caller-identity --output json)"
account_id="$(jq -r '.Account // empty' <<<"$identity")"
caller_arn="$(jq -r '.Arn // empty' <<<"$identity")"
if [[ "$account_id" != "$EXPECTED_ACCOUNT_ID" ]]; then
  echo "conta AWS inesperada: esperado=$EXPECTED_ACCOUNT_ID obtido=${account_id:-desconhecido}" >&2
  exit 4
fi
[[ "$caller_arn" == arn:aws:iam::*:user/* ]] || { echo "principal nao suportado para simulacao IAM: $caller_arn" >&2; exit 4; }
configured_region="$(aws configure get region --profile "$AWS_PROFILE" 2>/dev/null || true)"
if [[ -n "$configured_region" && "$configured_region" != "$EXPECTED_REGION" ]]; then
  echo "regiao AWS inesperada no profile: esperado=$EXPECTED_REGION obtido=$configured_region" >&2
  exit 4
fi
region="$EXPECTED_REGION"
export AWS_DEFAULT_REGION="$region"
printf 'mode=%s profile=%s account=%s principal=%s region=%s not_before=%s\n' \
  "$MODE" "$AWS_PROFILE" "$account_id" "$caller_arn" "$region" "$NOT_BEFORE"

access_key_id="$(op item get "$ITEM_ID" --vault Lab-IAC --fields username --reveal)"
[[ -n "$access_key_id" ]] || { echo "access key legada nao encontrada no 1Password" >&2; exit 1; }

list_bucket_objects() {
  aws s3api list-object-versions --bucket "$1" --max-keys 1000 --no-paginate --output json
}

empty_bucket() {
  local bucket="$1" page payload count deletion error_count
  while :; do
    page="$(list_bucket_objects "$bucket")"
    payload="$(jq -c '{Objects: (((.Versions // []) + (.DeleteMarkers // [])) | map({Key:.Key,VersionId:.VersionId})), Quiet: true}' <<<"$page")"
    count="$(jq '.Objects | length' <<<"$payload")"
    (( count > 0 )) || break
    deletion="$(aws s3api delete-objects --bucket "$bucket" --delete "$payload" --output json)"
    error_count="$(jq '(.Errors // []) | length' <<<"$deletion")"
    (( error_count == 0 )) || { echo "falha ao apagar $error_count versao(oes) de $bucket" >&2; return 1; }
  done
}

simulation_allowed() {
  local label="$1" resource="$2"
  shift 2
  local result
  if ! result="$(aws iam simulate-principal-policy --policy-source-arn "$caller_arn" --action-names "$@" --resource-arns "$resource" --output json 2>&1)"; then
    printf 'permission_set=%s result=unavailable-or-denied\n' "$label"
    return 1
  fi
  if jq -e '(.EvaluationResults | length > 0) and all(.EvaluationResults[]; .EvalDecision == "allowed")' <<<"$result" >/dev/null; then
    printf 'permission_set=%s result=allowed\n' "$label"
    return 0
  fi
  printf 'permission_set=%s result=denied\n' "$label"
  return 1
}

authorization_incomplete=false
simulation_allowed iam-key-read "*" iam:GetAccessKeyLastUsed || authorization_incomplete=true
simulation_allowed iam-key-write "arn:aws:iam::$account_id:user/$EXPECTED_KEY_USER" \
  iam:UpdateAccessKey iam:DeleteAccessKey || authorization_incomplete=true
for bucket in "${BUCKETS[@]}"; do
  simulation_allowed "s3-bucket-$bucket" "arn:aws:s3:::$bucket" \
    s3:GetBucketLocation s3:ListBucketVersions s3:DeleteBucket || authorization_incomplete=true
  simulation_allowed "s3-objects-$bucket" "arn:aws:s3:::$bucket/*" \
    s3:DeleteObject s3:DeleteObjectVersion || authorization_incomplete=true
done
simulation_allowed dynamodb-lock-table "arn:aws:dynamodb:$region:$account_id:table/$LOCK_TABLE" \
  dynamodb:DescribeTable dynamodb:DeleteTable || authorization_incomplete=true

key_user=""
if key_result="$(aws iam get-access-key-last-used --access-key-id "$access_key_id" --output json 2>&1)"; then
  key_user="$(jq -r '.UserName // empty' <<<"$key_result")"
  if [[ -n "$key_user" && "$key_user" != "$EXPECTED_KEY_USER" ]]; then
    echo "access key pertence a usuario inesperado: $key_user" >&2
    exit 4
  elif [[ -n "$key_user" ]]; then
    printf 'iam_access_key_user=%s action=%s\n' "$key_user" "$([[ "$MODE" == "--execute" ]] && echo deactivate-and-delete || echo would-deactivate-and-delete)"
  else
    echo 'iam_access_key=already-absent'
  fi
elif grep -qE 'NoSuchEntity|not found' <<<"$key_result"; then
  echo 'iam_access_key=already-absent'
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
  rm -f "$RECEIPT_FILE"
  echo 'profile sem autorizacao comprovavel para a limpeza completa' >&2
  exit 3
fi

if [[ "$MODE" == "--dry-run" ]]; then
  mkdir -p "$RECEIPT_DIR"
  umask 077
  jq -n --arg profile "$AWS_PROFILE" --arg account_id "$account_id" --arg script_sha256 "$script_sha256" \
    --argjson created_at_epoch "$now" \
    '{profile:$profile,account_id:$account_id,script_sha256:$script_sha256,created_at_epoch:$created_at_epoch}' >"$RECEIPT_FILE"
  echo "dry-run concluido; recibo valido por $DRY_RUN_MAX_AGE_SECONDS segundos: $RECEIPT_FILE"
  exit 0
fi

for bucket in "${present_buckets[@]}"; do
  empty_bucket "$bucket"
  aws s3api delete-bucket --bucket "$bucket"
done
if [[ "$table_present" == true ]]; then
  aws dynamodb delete-table --table-name "$LOCK_TABLE" >/dev/null
  aws dynamodb wait table-not-exists --table-name "$LOCK_TABLE"
fi
if [[ -n "$key_user" ]]; then
  aws iam update-access-key --user-name "$EXPECTED_KEY_USER" --access-key-id "$access_key_id" --status Inactive
  aws iam delete-access-key --user-name "$EXPECTED_KEY_USER" --access-key-id "$access_key_id"
fi
rm -f "$RECEIPT_FILE"
echo 'concluido'
