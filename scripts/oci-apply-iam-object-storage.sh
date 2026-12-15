#!/usr/bin/env bash
# Apply UNICO de IAM da migracao S3 -> OCI Object Storage. Roda so o dono
# (Vinicius), com a API key dele. Runbook: docs/OCI-APPLY-IAM-OBJECT-STORAGE.md
#
# Faz, nesta ordem, e e idempotente (rodar de novo nao cria nada a mais):
#   1. pre-checagens (ferramentas, API key do dono, profile AWS do state,
#      chave AWS legada presente — so leitura —, 1Password) — tudo antes de
#      qualquer escrita na OCI;
#   2. plan da unit identity/object-storage com guarda: aborta se houver
#      qualquer destroy/replace/update — o esperado e so create (ou nada);
#   3. apply do plan salvo (repete sozinho se a policy de servico ainda nao
#      tiver propagado para o lifecycle);
#   4. cria a Customer Secret Key OCI, grava no 1Password e prova o caminho
#      S3-compat;
#   5. verifica fail-closed (plan sem diff, buckets, retention, lifecycle,
#      1 CSK OCI + 1 chave AWS legada coexistindo, 5 campos do item,
#      HEAD/PUT/GET/DELETE S3-compat) e imprime SO um resumo, sem segredo,
#      OCID ou namespace.
#
# A chave AWS legada (usuario longhorn-backup-k3s, item "Longhorn AWS S3
# Backup") NAO e revogada aqui: o Longhorn do cluster e o backup do ai-memory
# ainda a usam, e a copia S3 -> OCI depende dela. A revogacao e do card D
# (t_0ebc3c63), so depois de copia verificada, restore OCI aprovado e zero
# consumidores AWS. Este script nunca revoga access key da AWS nem apaga ou
# arquiva item do 1Password (os testes unitarios garantem).
#
# --plan-only nunca escreve nada, mesmo quando a unit ja convergiu.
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
LEGACY_AWS_ITEM="Longhorn AWS S3 Backup"
LONGHORN_USER="longhorn-backup"
LEGACY_AWS_USER="longhorn-backup-k3s"
REGION="us-ashburn-1"
AWS_STATE_PROFILE="${AWS_STATE_PROFILE:-personal}"
OCI_CLI_PROFILE="${OCI_CLI_PROFILE:-DEFAULT}"
OCI_CONFIG_FILE="${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}"
MAX_APPLY_ATTEMPTS=3
# Os 14 creates do primeiro apply (PR #50, QA do Anubis). O primeiro plan da
# execucao precisa ser exatamente este conjunto, ou nenhuma mudanca (rerun
# depois de um sucesso). Retentativas dentro da mesma execucao (lifecycle
# ainda propagando) aceitam so um subconjunto dele.
EXPECTED_CREATES="oci_identity_group.longhorn_backup
oci_identity_policy.leo_object_storage
oci_identity_policy.lifecycle_service
oci_identity_policy.longhorn_backup
oci_identity_user.longhorn_backup
oci_identity_user_capabilities_management.longhorn_backup
oci_identity_user_group_membership.longhorn_backup
oci_objectstorage_bucket.longhorn
oci_objectstorage_bucket.mercurio
oci_objectstorage_bucket.tfstate
oci_objectstorage_object_lifecycle_policy.longhorn
oci_objectstorage_object_lifecycle_policy.mercurio
oci_objectstorage_object_lifecycle_policy.tfstate
terraform_data.lifecycle_policy_propagation"
PLAN_GUARD_FIRST=1

ASSUME_YES=0
PLAN_ONLY=0
parse_args() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --yes) ASSUME_YES=1 ;;
      --plan-only) PLAN_ONLY=1 ;;
      -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
      *) echo "ERRO: argumento desconhecido: $arg" >&2; exit 2 ;;
    esac
  done
}

WORK_DIR="$(mktemp -d)"
S3_PROPAGATION_ATTEMPTS="${S3_PROPAGATION_ATTEMPTS:-24}"
S3_PROPAGATION_SLEEP="${S3_PROPAGATION_SLEEP:-15}"
ACTIVE_PROBE=""
ACTIVE_PROBE_NS=""

cleanup_on_exit() {
  local rc=$?
  trap - EXIT
  if [[ -n "$ACTIVE_PROBE" && -n "$ACTIVE_PROBE_NS" ]]; then
    if ! cleanup_s3_probe_versions "$ACTIVE_PROBE_NS" "$ACTIVE_PROBE"; then
      log "Falha ao limpar as versoes do objeto de verificacao"
      [[ "$rc" -ne 0 ]] || rc=1
    fi
  fi
  rm -rf "$WORK_DIR"
  exit "$rc"
}
trap cleanup_on_exit EXIT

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

  # O state ja vive no backend `oci` (lab-tfstate). O profile AWS segue
  # necessario so para a checagem da chave legada abaixo, ate o card D.
  AWS_PROFILE="$AWS_STATE_PROFILE" aws sts get-caller-identity >/dev/null 2>&1 \
    || die "profile AWS '$AWS_STATE_PROFILE' (checagem da chave legada) nao autentica"
  export AWS_PROFILE="$AWS_STATE_PROFILE"

  # A chave AWS legada precisa continuar ativa: o Longhorn e o backup do
  # ai-memory dependem dela ate o card D. So leitura (iam:ListAccessKeys).
  precheck_legacy_aws_key_kept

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

  # Fail-closed: esta funcao roda em `plan_with_guard || rc=$?`, onde o
  # errexit fica desligado. Toda etapa da guarda precisa de `|| die` explicito;
  # show/jq falhando ou JSON invalido nao podem virar "so creates".
  tg "$UNIT_DIR" show -json "$WORK_DIR/tfplan" 2>/dev/null >"$WORK_DIR/plan.json" \
    || die "show -json do plan falhou; guarda indisponivel, nada foi aplicado"
  jq -e '.resource_changes | type == "array"' "$WORK_DIR/plan.json" >/dev/null 2>&1 \
    || die "show -json nao devolveu JSON de plan valido; guarda indisponivel, nada foi aplicado"
  local bad
  bad="$(jq -r '[.resource_changes[]
          | select(.change.actions != ["create"] and .change.actions != ["no-op"] and .change.actions != ["read"])
          | "\(.address): \(.change.actions | join("+"))"] | .[]' "$WORK_DIR/plan.json")" \
    || die "guarda do plan falhou ao ler acoes; nada foi aplicado"
  if [[ -n "$bad" ]]; then
    printf '%s\n' "$bad" >&2
    die "plan tem acao diferente de create (destroy/replace/update) — nada foi aplicado"
  fi
  local creates unexpected
  creates="$(jq -r '.resource_changes[] | select(.change.actions == ["create"]) | .address' "$WORK_DIR/plan.json" | LC_ALL=C sort)" \
    || die "guarda do plan falhou ao listar creates; nada foi aplicado"
  unexpected="$(LC_ALL=C comm -23 <(printf '%s\n' "$creates") <(printf '%s\n' "$EXPECTED_CREATES" | LC_ALL=C sort))"
  if [[ -n "$unexpected" ]]; then
    printf '    inesperado: %s\n' $unexpected >&2
    die "plan cria recurso fora dos 14 esperados — nada foi aplicado"
  fi
  if [[ "$PLAN_GUARD_FIRST" -eq 1 && "$creates" != "$(printf '%s\n' "$EXPECTED_CREATES" | LC_ALL=C sort)" ]]; then
    die "primeiro plan com $(wc -l <<<"$creates" | tr -d ' ') creates (esperado exatamente os 14, ou nenhuma mudanca) — nada foi aplicado"
  fi
  PLAN_GUARD_FIRST=0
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
item_json() {
  op item get "$ITEM_TITLE" --vault "$VAULT" --format json --reveal 2>/dev/null
}

item_field_count() {
  # Conta os cinco campos obrigatorios sem imprimir valor nenhum.
  item_json | jq '[.fields[] | select((.label == "username" or .label == "password" or .label == "AWS_ENDPOINTS" or .label == "VIRTUAL_HOSTED_STYLE" or .label == "AWS_REGION") and (.value // "") != "")] | length'
}

active_oci_csk_count() {
  local user_id="$1"
  oci_cli iam customer-secret-key list --user-id "$user_id" --all 2>/dev/null \
    | jq '[.data[]? | select(."lifecycle-state" != "DELETED")] | length'
}

active_aws_key_ids() {
  local out
  # JMESPath usa backticks literais; nao ha expansao de shell nesta expressao.
  # shellcheck disable=SC2016
  if out="$(AWS_PROFILE="$AWS_STATE_PROFILE" aws iam list-access-keys --user-name "$LEGACY_AWS_USER" \
    --query 'AccessKeyMetadata[?Status==`Active`].AccessKeyId' --output text 2>&1)"; then
    [[ "$out" == "None" ]] && out=""
    printf '%s' "$out"
  elif [[ "$out" == *NoSuchEntity* ]]; then
    printf ''
  else
    die "nao foi possivel verificar as access keys do usuario AWS legado"
  fi
}

# Conta as access keys AWS legadas ativas. So leitura (iam:ListAccessKeys).
# Coexistencia obrigatoria: este apply nunca revoga a chave legada (card D).
legacy_aws_key_count() {
  local aws_ids
  aws_ids="$(active_aws_key_ids)" || return 1
  if [[ -z "$aws_ids" ]]; then echo 0; else wc -w <<<"$aws_ids" | tr -d ' '; fi
}

precheck_legacy_aws_key_kept() {
  local aws_count
  log "Conferindo (so leitura) a chave AWS legada ($LEGACY_AWS_USER), que este apply mantem"
  aws_count="$(legacy_aws_key_count)" || die "nao foi possivel listar as access keys do usuario AWS legado"
  [[ "$aws_count" -eq 1 ]] \
    || die "esperada exatamente 1 access key ativa no usuario AWS legado (Longhorn e ai-memory dependem dela); nada foi escrito na OCI"
}

verify_legacy_aws_key_kept() {
  local aws_count
  # $(...) dentro de [[ ]] engole o die do subshell; capture e cheque o status.
  aws_count="$(legacy_aws_key_count)" || die "nao foi possivel verificar a chave AWS legada"
  [[ "$aws_count" -eq 1 ]] || die "esperada exatamente 1 chave AWS legada ativa (coexistencia ate o card D)"
  op item get "$LEGACY_AWS_ITEM" --vault "$VAULT" >/dev/null 2>&1 \
    || die "item legado do 1Password ausente; Longhorn e ai-memory dependem dele"
}

ensure_customer_secret_key() {
  local user_id endpoint csk_count item_exists=0
  user_id="$(tg "$UNIT_DIR" output -raw longhorn_backup_user_id 2>/dev/null)"
  endpoint="$(tg "$UNIT_DIR" output -raw s3_compat_endpoint 2>/dev/null)"
  [[ "$user_id" == ocid1.user.* ]] || die "output longhorn_backup_user_id ausente — o apply nao terminou"
  [[ "$endpoint" == https://*.compat.objectstorage.${REGION}.oraclecloud.com ]] || die "output s3_compat_endpoint inesperado"

  csk_count="$(active_oci_csk_count "$user_id")"
  op item get "$ITEM_TITLE" --vault "$VAULT" >/dev/null 2>&1 && item_exists=1

  if [[ "$item_exists" -eq 1 && "$csk_count" -eq 1 ]]; then
    [[ "$(item_field_count)" -eq 5 ]] || die "item '$ITEM_TITLE' existe mas esta incompleto; arquive-o, apague a CSK e rode de novo (runbook, secao Rollback)"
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
  [[ "$(item_field_count)" -eq 5 ]] || die "item criado mas incompleto no cofre"
}

# ---------------------------------------------------------------------------
# 5. Verificacao fail-closed + resumo sem segredo
# ---------------------------------------------------------------------------
verify_bucket() {
  local ns="$1" bucket="$2" versioning="$3" json
  json="$(oci_cli os bucket get --namespace-name "$ns" --bucket-name "$bucket" 2>/dev/null)" \
    || die "bucket $bucket ausente"
  jq -e --arg v "$versioning" '
    .data.versioning == $v and
    .data."public-access-type" == "NoPublicAccess" and
    .data."storage-tier" == "Standard"
  ' <<<"$json" >/dev/null || die "bucket $bucket diverge de versioning/acesso/tier"
}

verify_lifecycle_names() {
  local ns="$1" bucket="$2" expected="$3" actual
  actual="$(oci_cli os object-lifecycle-policy get --namespace-name "$ns" --bucket-name "$bucket" 2>/dev/null \
    | jq -r '[.data.items[] | select(."is-enabled" == true) | .name] | sort | join(",")')" \
    || die "lifecycle ausente em $bucket"
  [[ "$actual" == "$expected" ]] || die "lifecycle de $bucket diverge do codigo"
}

# `os object list-object-versions` devolve {"data":[...]} quando ha versoes e
# {"prefixes":[]} (sem "data") quando nao ha. Ler `.data.items` quebrava o
# cleanup justamente quando existia objeto de verificacao para apagar.
OBJECT_VERSIONS_DEF='def versions: (.data // []) | if type == "array" then . else (.items // []) end; '

cleanup_s3_probe_versions() {
  local ns="$1" probe="$2" versions name version_id
  versions="$(oci_cli os object list-object-versions --namespace-name "$ns" \
    --bucket-name lab-longhorn-backup --prefix "$probe" --all 2>/dev/null)" || return 1

  while IFS=$'\t' read -r name version_id; do
    [[ -n "$name" && -n "$version_id" ]] || continue
    oci_cli os object delete --namespace-name "$ns" --bucket-name lab-longhorn-backup \
      --object-name "$name" --version-id "$version_id" --force >/dev/null 2>&1 || return 1
  done < <(jq -r --arg probe "$probe" "$OBJECT_VERSIONS_DEF"' versions[] | select(.name == $probe) | [.name, ."version-id"] | @tsv' <<<"$versions")

  oci_cli os object list-object-versions --namespace-name "$ns" \
    --bucket-name lab-longhorn-backup --prefix "$probe" --all 2>/dev/null \
    | jq -e --arg probe "$probe" "$OBJECT_VERSIONS_DEF"'[versions[] | select(.name == $probe)] | length == 0' >/dev/null
}

verify_item_and_s3() {
  local user_id="$1" endpoint="$2" ns="$3" json username password item_endpoint virtual_style item_region csk_id probe
  json="$(item_json)" || die "item $VAULT/$ITEM_TITLE ausente"
  username="$(jq -r '.fields[] | select(.label == "username") | .value // empty' <<<"$json")"
  password="$(jq -r '.fields[] | select(.label == "password") | .value // empty' <<<"$json")"
  item_endpoint="$(jq -r '.fields[] | select(.label == "AWS_ENDPOINTS") | .value // empty' <<<"$json")"
  virtual_style="$(jq -r '.fields[] | select(.label == "VIRTUAL_HOSTED_STYLE") | .value // empty' <<<"$json")"
  item_region="$(jq -r '.fields[] | select(.label == "AWS_REGION") | .value // empty' <<<"$json")"
  csk_id="$(oci_cli iam customer-secret-key list --user-id "$user_id" --all 2>/dev/null \
    | jq -r '[.data[] | select(."lifecycle-state" != "DELETED")][0].id // empty')"

  [[ "$(item_field_count)" -eq 5 ]] || die "item 1Password nao tem os cinco campos obrigatorios"
  [[ -n "$password" && "$username" == "$csk_id" ]] || die "credencial do item nao corresponde a unica CSK ativa"
  [[ "$item_endpoint" == "$endpoint" && "$virtual_style" == "false" && "$item_region" == "$REGION" ]] \
    || die "endpoint/path-style/regiao do item 1Password divergem"

  printf '[default]\nregion = %s\ns3 =\n  addressing_style = path\n' "$REGION" >"$WORK_DIR/aws-config"
  probe="__iam-verification/$(date -u +%Y%m%dT%H%M%SZ)-$$"
  ACTIVE_PROBE="$probe"
  ACTIVE_PROBE_NS="$ns"
  # CSK recem-criada leva minutos para valer no endpoint S3-compat: em
  # 14/12/2026 respondeu 403 por ~4 min com usuario, grupo e policy ja corretos.
  # Repete so o HEAD (leitura); PUT/GET/DELETE abaixo continuam sem retry.
  local attempt
  for attempt in $(seq 1 "$S3_PROPAGATION_ATTEMPTS"); do
    if AWS_ACCESS_KEY_ID="$username" AWS_SECRET_ACCESS_KEY="$password" AWS_CONFIG_FILE="$WORK_DIR/aws-config" \
      AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "$endpoint" s3api head-bucket \
      --bucket lab-longhorn-backup >/dev/null 2>&1; then
      break
    fi
    [[ "$attempt" -lt "$S3_PROPAGATION_ATTEMPTS" ]] || die "CSK S3-compat nao consegue ler o bucket"
    log "CSK ainda sem acesso ao bucket (propagacao do IAM, tentativa $attempt/$S3_PROPAGATION_ATTEMPTS)"
    sleep "$S3_PROPAGATION_SLEEP"
  done
  # O aws CLI recusa /dev/null como corpo ("Blob values must be a path to a file").
  : >"$WORK_DIR/empty-probe"
  AWS_ACCESS_KEY_ID="$username" AWS_SECRET_ACCESS_KEY="$password" AWS_CONFIG_FILE="$WORK_DIR/aws-config" \
    AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "$endpoint" s3api put-object \
    --bucket lab-longhorn-backup --key "$probe" --body "$WORK_DIR/empty-probe" >/dev/null 2>&1 \
    || die "CSK S3-compat nao consegue gravar objeto"
  AWS_ACCESS_KEY_ID="$username" AWS_SECRET_ACCESS_KEY="$password" AWS_CONFIG_FILE="$WORK_DIR/aws-config" \
    AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "$endpoint" s3api head-object \
    --bucket lab-longhorn-backup --key "$probe" >/dev/null 2>&1 \
    || die "CSK S3-compat nao consegue ler o objeto gravado"
  AWS_ACCESS_KEY_ID="$username" AWS_SECRET_ACCESS_KEY="$password" AWS_CONFIG_FILE="$WORK_DIR/aws-config" \
    AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "$endpoint" s3api delete-object \
    --bucket lab-longhorn-backup --key "$probe" >/dev/null 2>&1 \
    || die "CSK S3-compat nao consegue apagar o objeto de verificacao"
  cleanup_s3_probe_versions "$ns" "$probe" \
    || die "nao foi possivel limpar todas as versoes do objeto de verificacao"
  ACTIVE_PROBE=""
  ACTIVE_PROBE_NS=""
  json="" password="" username=""
  unset json password username
  [[ -n "$ns" ]] || die "namespace OCI ausente"
}

verify_deployment() {
  local ns user_id endpoint rc=0 retention capabilities
  ns="$(tg "$UNIT_DIR" output -raw namespace 2>/dev/null)"
  user_id="$(tg "$UNIT_DIR" output -raw longhorn_backup_user_id 2>/dev/null)"
  endpoint="$(tg "$UNIT_DIR" output -raw s3_compat_endpoint 2>/dev/null)"

  plan_with_guard || rc=$?
  [[ "$rc" -eq 0 ]] || die "unit object-storage tem diff depois do apply"
  verify_bucket "$ns" lab-tfstate Enabled
  verify_bucket "$ns" lab-longhorn-backup Enabled
  verify_bucket "$ns" lab-mercurio-backup Disabled

  retention="$(oci_cli os retention-rule list --namespace-name "$ns" --bucket-name lab-mercurio-backup 2>/dev/null)" \
    || die "nao foi possivel verificar retention do mercurio"
  jq -e '.data.items | length == 1 and .[0]."display-name" == "append-only-7d" and .[0].duration."time-amount" == 7 and .[0].duration."time-unit" == "DAYS" and .[0]."time-rule-locked" == null' \
    <<<"$retention" >/dev/null || die "retention do mercurio diverge"
  for bucket in lab-tfstate lab-longhorn-backup; do
    oci_cli os retention-rule list --namespace-name "$ns" --bucket-name "$bucket" 2>/dev/null \
      | jq -e '(.data.items // []) | length == 0' >/dev/null \
      || die "bucket $bucket tem retention inesperada"
  done

  verify_lifecycle_names "$ns" lab-tfstate "abort-multipart-2d,previous-lock-versions-1d,previous-versions-365d"
  verify_lifecycle_names "$ns" lab-longhorn-backup "abort-multipart-2d,previous-versions-14d"
  verify_lifecycle_names "$ns" lab-mercurio-backup "abort-multipart-2d,daily-8d,weekly-29d"
  # No bucket vivo do Longhorn, nenhuma regra pode mirar a versao atual.
  oci_cli os object-lifecycle-policy get --namespace-name "$ns" --bucket-name lab-longhorn-backup 2>/dev/null \
    | jq -e '[.data.items[] | select(.target == "objects")] | length == 0' >/dev/null \
    || die "lifecycle do Longhorn apagaria versao atual"

  [[ "$(active_oci_csk_count "$user_id")" -eq 1 ]] || die "esperada exatamente uma CSK OCI ativa"
  verify_legacy_aws_key_kept
  capabilities="$(oci_cli iam user get --user-id "$user_id" 2>/dev/null)" || die "usuario longhorn-backup ausente"
  jq -e '.data.name == "longhorn-backup" and .data.capabilities."can-use-api-keys" == false and .data.capabilities."can-use-auth-tokens" == false and .data.capabilities."can-use-console-password" == false and .data.capabilities."can-use-customer-secret-keys" == true and .data.capabilities."can-use-smtp-credentials" == false' \
    <<<"$capabilities" >/dev/null || die "capabilities do usuario longhorn-backup divergem"
  verify_item_and_s3 "$user_id" "$endpoint" "$ns"

  echo
  echo "=== Resumo verificado (sem segredos, OCIDs ou namespace) ==="
  echo "Terraform: 14 recursos convergentes; 0 alterar; 0 destruir"
  echo "Buckets: 3 privados; versioning/retention/lifecycle conferidos"
  echo "Policies: 3 conferidas pelo plan sem diff; lifecycle so com request.permission (forma documentada)"
  echo "Chaves estaticas ativas: 1 OCI; 1 AWS legado (mantida ate o card D)"
  echo "1Password: 5/5 campos conferidos; teste S3-compat HEAD/PUT/GET/DELETE passou"
}

main() {
  local user_id endpoint ns
  parse_args "$@"
  precheck
  apply_unit
  if [[ "$PLAN_ONLY" -eq 1 ]]; then
    log "--plan-only: nenhuma escrita executada"
    return 0
  fi
  ensure_customer_secret_key
  user_id="$(tg "$UNIT_DIR" output -raw longhorn_backup_user_id 2>/dev/null)"
  endpoint="$(tg "$UNIT_DIR" output -raw s3_compat_endpoint 2>/dev/null)"
  ns="$(tg "$UNIT_DIR" output -raw namespace 2>/dev/null)"
  verify_item_and_s3 "$user_id" "$endpoint" "$ns"
  verify_deployment
}

if [[ "${OCI_OBJECT_STORAGE_SCRIPT_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
