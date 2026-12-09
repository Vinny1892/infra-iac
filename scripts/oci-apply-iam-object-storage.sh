#!/usr/bin/env bash
# Apply UNICO de IAM da migracao S3 -> OCI Object Storage. Roda so o dono
# (Vinicius), com a API key dele. Runbook: docs/OCI-APPLY-IAM-OBJECT-STORAGE.md
#
# Faz, nesta ordem, e e idempotente (rodar de novo nao cria nada a mais):
#   1. pre-checagens (ferramentas, API key do dono, profile AWS do state, 1Password);
#   2. plan da unit identity/object-storage com guarda: aborta se houver
#      qualquer destroy/replace/update — o esperado e so create (ou nada);
#   3. apply do plan salvo (repete sozinho se a policy de servico ainda nao
#      tiver propagado para o lifecycle);
#   4. cria a UNICA Customer Secret Key do lab no usuario longhorn-backup e
#      grava direto no item `Lab-IAC/Longhorn OCI Object Storage`;
#   5. verifica e imprime SO um resumo, sem segredo, OCID ou namespace.
#
# O segredo da CSK nunca passa por argv, arquivo, variavel exportada ou log:
# vive numa variavel local do shell e vai por pipe (printf builtin) ate o `op`.
#
# Uso: bash scripts/oci-apply-iam-object-storage.sh [--yes] [--plan-only]
set -euo pipefail
umask 077

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNIT_DIR="$REPO_ROOT/oci/tenancy/regulus/us_ashburn_1/identity/object-storage"
LEO_UNIT_DIR="$REPO_ROOT/oci/tenancy/regulus/us_ashburn_1/identity/leo"
VAULT="Lab-IAC"
ITEM_TITLE="Longhorn OCI Object Storage"
LONGHORN_USER="longhorn-backup"
REGION="us-ashburn-1"
AWS_STATE_PROFILE="${AWS_STATE_PROFILE:-personal}"
OCI_CLI_PROFILE="${OCI_CLI_PROFILE:-DEFAULT}"
OCI_CONFIG_FILE="${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}"
MAX_APPLY_ATTEMPTS=3

ASSUME_YES=0
PLAN_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=1 ;;
    --plan-only) PLAN_ONLY=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "ERRO: argumento desconhecido: $arg" >&2; exit 2 ;;
  esac
done

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }

tg() {
  if command -v mise >/dev/null 2>&1; then
    (cd "$1" && shift && mise exec -- terragrunt "$@")
  else
    (cd "$1" && shift && terragrunt "$@")
  fi
}

oci_cli() { oci --profile "$OCI_CLI_PROFILE" --region "$REGION" "$@"; }

# ---------------------------------------------------------------------------
# 1. Pre-checagens
# ---------------------------------------------------------------------------
precheck() {
  log "Pre-checagens"
  local tool
  for tool in oci op jq aws; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' nao encontrado no PATH"
  done
  if ! command -v mise >/dev/null 2>&1; then
    command -v terragrunt >/dev/null 2>&1 || die "instale mise (recomendado, fixa as versoes do repo) ou terragrunt"
  fi

  # Este apply cria IAM: precisa da API key do dono, nunca do instance
  # principal do Leo (que nem tem permissao, mas falharia no meio).
  if [[ "${OCI_TERRAFORM_AUTH:-APIKey}" != "APIKey" ]]; then
    die "OCI_TERRAFORM_AUTH=${OCI_TERRAFORM_AUTH} — este script roda so com a API key do dono (unset OCI_TERRAFORM_AUTH)"
  fi
  export OCI_TERRAFORM_AUTH=APIKey

  [[ -r "$OCI_CONFIG_FILE" ]] || die "config da OCI nao encontrada em $OCI_CONFIG_FILE"
  oci_cli os ns get >/dev/null 2>&1 || die "API key da OCI (profile $OCI_CLI_PROFILE) nao autentica"

  OWNER_USER_ID="$(awk -v p="[$OCI_CLI_PROFILE]" '
    $0 == p {in_p = 1; next}
    /^\[/ {in_p = 0}
    in_p && $1 ~ /^user[ ]*=?/ {sub(/^[^=]*=[ ]*/, ""); print; exit}' "$OCI_CONFIG_FILE")"
  [[ -n "$OWNER_USER_ID" ]] || die "nao achei 'user=' no profile $OCI_CLI_PROFILE de $OCI_CONFIG_FILE"

  # O state ainda vive no S3 (ate o card S): o profile AWS precisa responder.
  AWS_PROFILE="$AWS_STATE_PROFILE" aws sts get-caller-identity >/dev/null 2>&1 \
    || die "profile AWS '$AWS_STATE_PROFILE' (backend do state) nao autentica"
  export AWS_PROFILE="$AWS_STATE_PROFILE"

  op whoami >/dev/null 2>&1 || die "1Password CLI sem sessao (eval \$(op signin))"
  op vault get "$VAULT" >/dev/null 2>&1 || die "sem acesso ao vault $VAULT"

  # Email do usuario longhorn-backup: identity domains exigem email unico.
  # Deriva um plus-address do email do proprio dono; nao vai para o git nem
  # para a saida. Sobrescreva com LONGHORN_BACKUP_USER_EMAIL se preferir.
  if [[ -z "${LONGHORN_BACKUP_USER_EMAIL:-}" ]]; then
    local owner_email
    owner_email="$(oci_cli iam user get --user-id "$OWNER_USER_ID" 2>/dev/null | jq -r '.data.email // empty')"
    [[ "$owner_email" == *@* ]] || die "usuario dono sem email; exporte LONGHORN_BACKUP_USER_EMAIL"
    LONGHORN_BACKUP_USER_EMAIL="${owner_email%@*}+longhorn-backup@${owner_email#*@}"
  fi
  export TF_VAR_longhorn_backup_user_email="$LONGHORN_BACKUP_USER_EMAIL"

  # A unit le o nome do dynamic group do Leo; identity/leo precisa estar
  # aplicada e sem drift (este apply nao a altera).
  log "Conferindo que identity/leo esta sem diff (este apply nao a toca)"
  local rc=0
  tg "$LEO_UNIT_DIR" plan -detailed-exitcode -lock=false -input=false -no-color >"$WORK_DIR/leo-plan.log" 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    2) die "identity/leo tem diff pendente; resolva antes (log: rode 'terragrunt plan' em $LEO_UNIT_DIR)" ;;
    *) die "plan de identity/leo falhou (rode 'terragrunt plan' em $LEO_UNIT_DIR para ver)" ;;
  esac
}

# ---------------------------------------------------------------------------
# 2-3. Plan com guarda + apply
# ---------------------------------------------------------------------------
# Devolve 0 se nao ha mudanca, 2 se ha so creates, morre se houver outra acao.
plan_with_guard() {
  local rc=0
  tg "$UNIT_DIR" plan -out="$WORK_DIR/tfplan" -detailed-exitcode -input=false -no-color \
    >"$WORK_DIR/plan.log" 2>&1 || rc=$?
  if [[ "$rc" -eq 1 ]]; then
    grep -E 'Error|error' "$WORK_DIR/plan.log" | sed -E 's/ocid1\.[a-z0-9.]+\.[a-z0-9_-]+/<ocid>/g' >&2 || true
    die "plan da unit object-storage falhou"
  fi
  [[ "$rc" -eq 0 ]] && return 0

  tg "$UNIT_DIR" show -json "$WORK_DIR/tfplan" 2>/dev/null >"$WORK_DIR/plan.json"
  local bad
  bad="$(jq -r '[.resource_changes[]
          | select(.change.actions != ["create"] and .change.actions != ["no-op"] and .change.actions != ["read"])
          | "\(.address): \(.change.actions | join("+"))"] | .[]' "$WORK_DIR/plan.json")"
  if [[ -n "$bad" ]]; then
    printf '%s\n' "$bad" >&2
    die "plan tem acao diferente de create (destroy/replace/update) — nada foi aplicado"
  fi
  log "Plan: $(jq '[.resource_changes[] | select(.change.actions == ["create"])] | length' "$WORK_DIR/plan.json") recursos a criar, 0 alterar, 0 destruir"
  jq -r '.resource_changes[] | select(.change.actions == ["create"]) | "    + \(.address)"' "$WORK_DIR/plan.json" >&2
  return 2
}

apply_unit() {
  local attempt rc
  for attempt in $(seq 1 "$MAX_APPLY_ATTEMPTS"); do
    rc=0
    plan_with_guard || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      log "Unit object-storage sem mudancas pendentes"
      return 0
    fi
    if [[ "$PLAN_ONLY" -eq 1 ]]; then
      log "--plan-only: parando antes do apply"
      exit 0
    fi
    if [[ "$attempt" -eq 1 && "$ASSUME_YES" -ne 1 ]]; then
      local answer
      read -r -p "Aplicar os recursos acima? Digite 'aplicar': " answer
      [[ "$answer" == "aplicar" ]] || die "cancelado pelo operador"
    fi
    log "Apply (tentativa $attempt/$MAX_APPLY_ATTEMPTS)"
    if tg "$UNIT_DIR" apply -input=false -no-color "$WORK_DIR/tfplan" >"$WORK_DIR/apply.log" 2>&1; then
      continue  # o proximo plan deve sair vazio e encerrar o laco
    fi
    grep -E 'Error' "$WORK_DIR/apply.log" | sed -E 's/ocid1\.[a-z0-9.]+\.[a-z0-9_-]+/<ocid>/g' >&2 || true
    if [[ "$attempt" -lt "$MAX_APPLY_ATTEMPTS" ]]; then
      log "Apply parcial (provavel propagacao de IAM); aguardando 120s e repetindo"
      sleep 120
    fi
  done
  rc=0
  plan_with_guard || rc=$?
  [[ "$rc" -eq 0 ]] || die "apply nao convergiu em $MAX_APPLY_ATTEMPTS tentativas; rode o script de novo (e idempotente)"
}

# ---------------------------------------------------------------------------
# 4. Customer Secret Key (unica do lab)
# ---------------------------------------------------------------------------
item_field_count() {
  # Conta campos preenchidos sem imprimir valor nenhum.
  op item get "$ITEM_TITLE" --vault "$VAULT" --format json --reveal 2>/dev/null \
    | jq '[.fields[] | select((.label == "username" or .label == "password" or .label == "AWS_ENDPOINTS" or .label == "VIRTUAL_HOSTED_STYLE") and (.value // "") != "")] | length'
}

ensure_customer_secret_key() {
  local user_id endpoint csk_count item_exists=0
  user_id="$(tg "$UNIT_DIR" output -raw longhorn_backup_user_id 2>/dev/null)"
  endpoint="$(tg "$UNIT_DIR" output -raw s3_compat_endpoint 2>/dev/null)"
  [[ "$user_id" == ocid1.user.* ]] || die "output longhorn_backup_user_id ausente — o apply nao terminou"
  [[ "$endpoint" == https://*.compat.objectstorage.${REGION}.oraclecloud.com ]] || die "output s3_compat_endpoint inesperado"

  csk_count="$(oci_cli iam customer-secret-key list --user-id "$user_id" --all 2>/dev/null | jq '[.data[]? | select(."lifecycle-state" != "DELETED")] | length')"
  op item get "$ITEM_TITLE" --vault "$VAULT" >/dev/null 2>&1 && item_exists=1

  if [[ "$item_exists" -eq 1 && "$csk_count" -eq 1 ]]; then
    [[ "$(item_field_count)" -eq 4 ]] || die "item '$ITEM_TITLE' existe mas esta incompleto; arquive-o, apague a CSK e rode de novo (runbook, secao Rollback)"
    log "CSK ja existe e o item '$VAULT/$ITEM_TITLE' esta completo — nada a criar"
    return 0
  fi
  if [[ "$item_exists" -eq 1 ]]; then
    die "item '$ITEM_TITLE' existe, mas o usuario tem $csk_count CSK(s); estado inconsistente — veja o runbook (Rollback/recuperacao)"
  fi
  if [[ "$csk_count" -ne 0 ]]; then
    die "usuario $LONGHORN_USER ja tem $csk_count CSK(s) sem item no cofre (segredo perdido). Apague-a(s) com 'oci iam customer-secret-key delete' e rode de novo — o script nunca cria uma segunda chave"
  fi

  log "Criando a Customer Secret Key do $LONGHORN_USER (unica chave estatica do lab)"
  local csk_json key_id tpl
  # Segredo so em memoria: nada de arquivo, argv ou export.
  csk_json="$(oci_cli iam customer-secret-key create --user-id "$user_id" \
    --display-name "longhorn-backup-$(date -u +%Y%m%d)" 2>/dev/null)" \
    || die "falha ao criar a CSK (nada foi gravado)"
  key_id="$(printf '%s' "$csk_json" | jq -r '.data.id // empty')"
  [[ -n "$key_id" ]] || die "resposta da criacao da CSK sem id"

  tpl="$(op item template get Login)"
  # O jq le o segredo pelo stdin; template e endpoint nao sao segredo.
  if ! printf '%s' "$csk_json" | jq --argjson tpl "$tpl" --arg title "$ITEM_TITLE" --arg endpoint "$endpoint" '
      .data as $k
      | $tpl
      | .title = $title
      | .fields |= map(
          if .id == "username" then .value = $k.id
          elif .id == "password" then .value = $k.key
          elif .id == "notesPlain" then .value = "Customer Secret Key do usuario OCI longhorn-backup (S3-compat, path-style). Criada por scripts/oci-apply-iam-object-storage.sh. username = AWS_ACCESS_KEY_ID, password = AWS_SECRET_ACCESS_KEY."
          else . end)
      | .fields += [
          {id: "AWS_ENDPOINTS", label: "AWS_ENDPOINTS", type: "STRING", value: $endpoint},
          {id: "VIRTUAL_HOSTED_STYLE", label: "VIRTUAL_HOSTED_STYLE", type: "STRING", value: "false"},
          {id: "AWS_REGION", label: "AWS_REGION", type: "STRING", value: "us-ashburn-1"}
        ]' \
    | op item create --vault "$VAULT" - >/dev/null 2>&1; then
    log "Falha ao gravar no 1Password; apagando a CSK recem-criada para nao deixar chave orfa"
    oci_cli iam customer-secret-key delete --user-id "$user_id" --customer-secret-key-id "$key_id" --force >/dev/null 2>&1 \
      || die "CSK orfa: apague manualmente (oci iam customer-secret-key delete) antes de rodar de novo"
    die "item nao foi criado; CSK removida. Rode de novo"
  fi
  csk_json=""
  unset csk_json
  [[ "$(item_field_count)" -eq 4 ]] || die "item criado mas incompleto no cofre"
}

# ---------------------------------------------------------------------------
# 5. Verificacao + resumo sem segredo
# ---------------------------------------------------------------------------
summary() {
  local ns user_id b
  ns="$(tg "$UNIT_DIR" output -raw namespace 2>/dev/null)"
  user_id="$(tg "$UNIT_DIR" output -raw longhorn_backup_user_id 2>/dev/null)"

  echo
  echo "=== Resumo (sem segredos, OCIDs ou namespace) ==="
  for b in lab-tfstate lab-longhorn-backup lab-mercurio-backup; do
    oci_cli os bucket get --namespace-name "$ns" --bucket-name "$b" --fields approximateCount 2>/dev/null \
      | jq -r --arg b "$b" '"bucket \($b): versioning=\(.data.versioning) public=\(.data."public-access-type") tier=\(.data."storage-tier")"' \
      || echo "bucket $b: NAO ENCONTRADO"
    oci_cli os retention-rule list --namespace-name "$ns" --bucket-name "$b" 2>/dev/null \
      | jq -r --arg b "$b" '(.data.items // [])[] | "  retention \(."display-name"): \(.duration."time-amount") \(.duration."time-unit") locked=\(."time-rule-locked" != null)"' || true
    oci_cli os object-lifecycle-policy get --namespace-name "$ns" --bucket-name "$b" 2>/dev/null \
      | jq -r '"  lifecycle: \([.data.items[] | .name] | join(", "))"' || echo "  lifecycle: AUSENTE"
  done
  echo "policies: lab-objectstorage-lifecycle, leo-mercurio-object-storage, lab-longhorn-backup"
  oci_cli iam user get --user-id "$user_id" 2>/dev/null \
    | jq -r '"usuario \(.data.name): capabilities api_keys=\(.data.capabilities."can-use-api-keys") console=\(.data.capabilities."can-use-console-password") csk=\(.data.capabilities."can-use-customer-secret-keys")"'
  echo "customer secret keys do longhorn-backup: $(oci_cli iam customer-secret-key list --user-id "$user_id" --all 2>/dev/null | jq '[.data[]? | select(."lifecycle-state" != "DELETED")] | length') (esperado: 1)"
  echo "item $VAULT/$ITEM_TITLE: $(item_field_count)/4 campos preenchidos (username, password, AWS_ENDPOINTS, VIRTUAL_HOSTED_STYLE)"
  echo "Pronto. Proximo passo dos agentes: card de QA/state/Longhorn no Kanban."
}

precheck
apply_unit
ensure_customer_secret_key
summary
