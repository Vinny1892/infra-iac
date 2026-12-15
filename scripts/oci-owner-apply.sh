#!/usr/bin/env bash
# Comando UNICO do dono (Vinicius) para tudo que exige a API key dele na OCI.
# Agentes (Leo/mercurio) nao tem IAM nem `manage bastion-family` — de proposito.
#
# Executa, nesta ordem, e e idempotente (rodar de novo so verifica):
#   1. pre-checagens: ferramentas, API key do dono (nunca instance principal),
#      1Password, checkout = origin/master limpo (codigo que passou por QA),
#      e as duas units presentes (network/bastion e identity/object-storage).
#   2. plans com guarda das DUAS units, antes de escrever qualquer coisa:
#      - network/bastion: so pode haver create de oci_bastion_bastion.this;
#      - identity/object-storage: `oci-apply-iam-object-storage.sh --plan-only`
#        (aborta em qualquer destroy/replace/update).
#   3. UMA confirmacao (ou --yes).
#   4. apply de network/bastion (plan salvo) e espera o Bastion ficar ACTIVE.
#   5. prova o caminho administrativo SEM a regra publica: sessoes de port
#      forwarding (chave efemera, TTL 30 min) ate a vm-regulus 62222 e 6443;
#      SSH + `kubectl get nodes` pelo tunel. Sessoes apagadas no fim (trap).
#   6. apply de IAM do Object Storage (scripts/oci-apply-iam-object-storage.sh
#      --yes; ele tem os proprios guardas, CSK -> 1Password -> teste S3-compat).
#      A chave AWS legada e o item dela NAO sao tocados: coexistem com a CSK
#      (1 OCI + 1 AWS legado) ate o card D (t_0ebc3c63) revogar a AWS.
#   7. resumo sem segredo, OCID, IP ou namespace.
#
# Depois disso o fechamento da security list (network/vcn) e aplicado pelo
# agente no mercurio — nao precisa da API key do dono.
#
# Uso:  bash scripts/oci-owner-apply.sh [--yes] [--plan-only]
# Var:  OCI_CLI_PROFILE (padrao DEFAULT), AWS_STATE_PROFILE (padrao personal).
#       K3S_USE_MERCURIO_KEY=true quando a vm-regulus foi criada pelo deploy
#       automatizado: nela so a chave op://Lab-IAC/Mercurio SSH esta autorizada,
#       e a prova SSH do passo 5 recusaria a chave pessoal.
#
# Uso de fora da VCN depois do fechamento (sessao manual):
#   oci bastion session create-port-forwarding --bastion-id <id> \
#     --target-private-ip <IP privado> --target-port 62222 \
#     --ssh-public-key-file <pub> --session-ttl 10800 --wait-for-state SUCCEEDED
#   ssh -i <priv> -N -L 2222:<IP privado>:62222 -p 22 \
#     <session-id>@host.bastion.us-ashburn-1.oci.oraclecloud.com
#   e entao `ssh -p 2222 ubuntu@127.0.0.1` / get-kubeconfig.sh com
#   REGULUS_SSH_HOST=127.0.0.1 REGULUS_SSH_PORT=2222 K3S_API_SERVER=https://127.0.0.1:<porta>.
#
# Rollback: o Bastion e gratuito e isolado; `terragrunt destroy` em
# network/bastion o remove. IAM: ver docs/OCI-APPLY-IAM-OBJECT-STORAGE.md.
set -euo pipefail
umask 077

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OCI_DIR="$REPO_ROOT/oci/tenancy/regulus/us_ashburn_1"
BASTION_UNIT="$OCI_DIR/network/bastion"
VM_UNIT="$OCI_DIR/applications/compute/vm"
IAM_SCRIPT="$REPO_ROOT/scripts/oci-apply-iam-object-storage.sh"
REGION="us-ashburn-1"
OCI_CLI_PROFILE="${OCI_CLI_PROFILE:-DEFAULT}"
OCI_CONFIG_FILE="${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}"
OPERATOR_SSH_KEY_REF="op://Personal/Pessoal/private key?ssh-format=openssh"
LOCAL_SSH_PORT="${OWNER_APPLY_LOCAL_SSH_PORT:-22622}"
LOCAL_API_PORT="${OWNER_APPLY_LOCAL_API_PORT:-26443}"
SESSION_TTL=1800

ASSUME_YES=0
PLAN_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=1 ;;
    --plan-only) PLAN_ONLY=1 ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) echo "ERRO: argumento desconhecido: $arg" >&2; exit 2 ;;
  esac
done

WORK_DIR="$(mktemp -d)"
SESSION_IDS=()
TUNNEL_PIDS=()

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERRO: %s\n' "$*" >&2; exit 1; }
mask() { sed -E 's/ocid1\.[a-z0-9._-]+/<ocid>/g; s/([0-9]{1,3}\.){3}[0-9]{1,3}/<ip>/g'; }

cleanup() {
  local rc=$? pid sid
  trap - EXIT
  for pid in "${TUNNEL_PIDS[@]:-}"; do [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true; done
  for sid in "${SESSION_IDS[@]:-}"; do
    [[ -n "$sid" ]] && oci_cli bastion session delete --session-id "$sid" --force >/dev/null 2>&1 || true
  done
  rm -rf "$WORK_DIR"
  exit "$rc"
}
trap cleanup EXIT

tg() {
  local dir="$1"; shift
  if command -v mise >/dev/null 2>&1; then
    (cd "$dir" && mise exec -- terragrunt "$@")
  else
    (cd "$dir" && terragrunt "$@")
  fi
}
oci_cli() { oci --profile "$OCI_CLI_PROFILE" --region "$REGION" "$@"; }

# ---------------------------------------------------------------------------
# 1. Pre-checagens (nada e escrito aqui)
# ---------------------------------------------------------------------------
precheck() {
  log "Pre-checagens"
  local tool
  for tool in oci op jq ssh ssh-keygen kubectl git; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' nao encontrado no PATH"
  done
  command -v mise >/dev/null 2>&1 || command -v terragrunt >/dev/null 2>&1 \
    || die "instale mise (recomendado) ou terragrunt"

  [[ -d "$BASTION_UNIT" ]] || die "unit network/bastion ausente — atualize o checkout"
  [[ -x "$IAM_SCRIPT" || -f "$IAM_SCRIPT" ]] \
    || die "scripts/oci-apply-iam-object-storage.sh ausente — o PR do IAM do Object Storage ainda nao foi mergeado"

  # So roda codigo que passou por PR/CI/QA: checkout limpo e igual ao origin/master.
  git -C "$REPO_ROOT" fetch -q origin master || die "git fetch falhou"
  [[ -z "$(git -C "$REPO_ROOT" status --porcelain --untracked-files=no)" ]] \
    || die "checkout com alteracoes locais; use um master limpo"
  [[ "$(git -C "$REPO_ROOT" rev-parse HEAD)" == "$(git -C "$REPO_ROOT" rev-parse origin/master)" ]] \
    || die "HEAD difere de origin/master; rode 'git checkout master && git pull --ff-only'"

  if [[ "${OCI_TERRAFORM_AUTH:-APIKey}" != "APIKey" ]]; then
    die "OCI_TERRAFORM_AUTH=${OCI_TERRAFORM_AUTH} — este script roda so com a API key do dono (unset OCI_TERRAFORM_AUTH)"
  fi
  export OCI_TERRAFORM_AUTH=APIKey
  [[ -r "$OCI_CONFIG_FILE" ]] || die "config da OCI nao encontrada em $OCI_CONFIG_FILE"
  oci_cli os ns get >/dev/null 2>&1 || die "API key da OCI (profile $OCI_CLI_PROFILE) nao autentica"

  op whoami >/dev/null 2>&1 || die "1Password CLI sem sessao (eval \$(op signin))"
  op read "$OPERATOR_SSH_KEY_REF" >/dev/null 2>&1 || die "sem acesso a chave SSH do operador no 1Password"

  local port
  for port in "$LOCAL_SSH_PORT" "$LOCAL_API_PORT"; do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      die "porta local $port ocupada (ajuste OWNER_APPLY_LOCAL_SSH_PORT/API_PORT)"
    fi
  done
}

# ---------------------------------------------------------------------------
# 2. Plans com guarda
# ---------------------------------------------------------------------------
# 0 = sem mudanca; 2 = so o create do Bastion; morre em qualquer outra acao.
bastion_plan_guard() {
  local rc=0 bad n
  tg "$BASTION_UNIT" plan -out="$WORK_DIR/bastion.tfplan" -detailed-exitcode -input=false -no-color \
    >"$WORK_DIR/bastion-plan.log" 2>&1 || rc=$?
  if [[ "$rc" -eq 1 ]]; then
    grep -E 'Error' "$WORK_DIR/bastion-plan.log" | mask >&2 || true
    die "plan de network/bastion falhou"
  fi
  [[ "$rc" -eq 0 ]] && return 0
  # Fail-closed: roda em `bastion_plan_guard || brc=$?` (errexit desligado).
  # Toda etapa precisa de `|| die`; show/jq falhando ou JSON invalido nao
  # podem virar "so o create do Bastion" — com --yes isso iria direto ao apply.
  tg "$BASTION_UNIT" show -json "$WORK_DIR/bastion.tfplan" 2>/dev/null >"$WORK_DIR/bastion-plan.json" \
    || die "show -json do plan de network/bastion falhou; guarda indisponivel, nada aplicado"
  jq -e '.resource_changes | type == "array"' "$WORK_DIR/bastion-plan.json" >/dev/null 2>&1 \
    || die "show -json de network/bastion nao devolveu JSON de plan valido; nada aplicado"
  bad="$(jq -r '[.resource_changes[]
      | select(.change.actions != ["no-op"] and .change.actions != ["read"])
      | select(.address != "oci_bastion_bastion.this" or .change.actions != ["create"])
      | "\(.address): \(.change.actions | join("+"))"] | .[]' "$WORK_DIR/bastion-plan.json")" \
    || die "guarda do plan de network/bastion falhou ao ler acoes; nada aplicado"
  [[ -z "$bad" ]] || { printf '%s\n' "$bad" >&2; die "plan de network/bastion tem acao inesperada — nada aplicado"; }
  n="$(jq '[.resource_changes[] | select(.change.actions == ["create"])] | length' "$WORK_DIR/bastion-plan.json")" \
    || die "guarda do plan de network/bastion falhou ao contar creates; nada aplicado"
  [[ "$n" == "1" ]] || die "plan de network/bastion com $n creates (esperado exatamente 1); nada aplicado"
  log "network/bastion: $n a criar, 0 alterar, 0 destruir"
  return 2
}

# ---------------------------------------------------------------------------
# 4-5. Bastion + prova do caminho administrativo
# ---------------------------------------------------------------------------
wait_bastion_active() {
  local id="$1" state=""
  for _ in $(seq 1 40); do
    state="$(oci_cli bastion bastion get --bastion-id "$id" 2>/dev/null | jq -r '.data."lifecycle-state" // empty')"
    [[ "$state" == "ACTIVE" ]] && return 0
    sleep 15
  done
  die "Bastion nao ficou ACTIVE (ultimo estado: ${state:-desconhecido})"
}

open_tunnel() {
  local bastion_id="$1" target_ip="$2" target_port="$3" local_port="$4" sid out state=""
  # O create e assincrono: --wait-for-state so aceita estados do work request
  # (SUCCEEDED...), nao ACTIVE, e a saida e o work request — o id da sessao
  # vem em .data.resources[].identifier (entity-type SessionResource).
  out="$(oci_cli bastion session create-port-forwarding --bastion-id "$bastion_id" \
      --target-private-ip "$target_ip" --target-port "$target_port" \
      --ssh-public-key-file "$WORK_DIR/session.pub" --session-ttl "$SESSION_TTL" \
      --display-name "owner-apply-probe-$target_port" \
      --wait-for-state SUCCEEDED --wait-for-state FAILED --wait-for-state CANCELED \
      --max-wait-seconds 600 2>/dev/null)" \
    || die "falha ao criar sessao do Bastion (porta $target_port)"
  sid="$(jq -r 'first(.data.resources[]? | select(."entity-type" == "SessionResource") | .identifier) // empty' <<<"$out" 2>/dev/null)" || sid=""
  [[ "$sid" == ocid1.bastionsession.* ]] || die "sessao do Bastion sem id (porta $target_port)"
  SESSION_IDS+=("$sid")
  [[ "$(jq -r '.data.status // empty' <<<"$out")" == "SUCCEEDED" ]] \
    || die "work request da sessao do Bastion nao terminou em SUCCEEDED (porta $target_port)"
  for _ in $(seq 1 40); do
    state="$(oci_cli bastion session get --session-id "$sid" 2>/dev/null | jq -r '.data."lifecycle-state" // empty')"
    [[ "$state" == "ACTIVE" ]] && break
    sleep 5
  done
  [[ "$state" == "ACTIVE" ]] || die "sessao do Bastion nao ficou ACTIVE (porta $target_port, estado: ${state:-desconhecido})"
  # IdentitiesOnly: sem ele o ssh oferece antes as chaves do agente e o Bastion
  # recusa ("Permission denied (publickey)") por excesso de tentativas.
  # A sessao ACTIVE pode levar alguns segundos para aceitar a chave: o ssh e
  # reiniciado enquanto morrer antes de o tunel abrir.
  local attempt pid
  for attempt in 1 2 3 4 5; do
    ssh -i "$WORK_DIR/session" -N -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$WORK_DIR/known_hosts" \
        -o ServerAliveInterval=30 -o LogLevel=ERROR \
        -L "127.0.0.1:$local_port:$target_ip:$target_port" -p 22 \
        "$sid@host.bastion.$REGION.oci.oraclecloud.com" &
    pid=$!
    TUNNEL_PIDS+=("$pid")
    for _ in $(seq 1 15); do
      if (exec 3<>"/dev/tcp/127.0.0.1/$local_port") 2>/dev/null; then return 0; fi
      kill -0 "$pid" 2>/dev/null || break
      sleep 2
    done
    kill "$pid" 2>/dev/null || true
    log "tunel do Bastion para a porta $target_port ainda nao abriu (tentativa $attempt/5)"
    sleep 10
  done
  die "tunel do Bastion para a porta $target_port nao abriu"
}

prove_admin_path() {
  local bastion_id="$1" private_ip
  private_ip="$(tg "$VM_UNIT" output -raw instance_private_ip 2>/dev/null)"
  [[ "$private_ip" =~ ^10\.20\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || die "IP privado da vm-regulus invalido ou ausente"

  ssh-keygen -q -t ed25519 -N '' -C owner-apply-probe -f "$WORK_DIR/session"
  log "Abrindo sessoes de port forwarding (TTL ${SESSION_TTL}s) ate a vm-regulus 62222 e 6443"
  open_tunnel "$bastion_id" "$private_ip" 62222 "$LOCAL_SSH_PORT"
  open_tunnel "$bastion_id" "$private_ip" 6443 "$LOCAL_API_PORT"

  # SSH proprio, sem o get-kubeconfig.sh (que exige o fingerprint em
  # REGULUS_SSH_HOST_KEY_SHA256): known_hosts temporario com accept-new, so a
  # chave do operador (ou a do Mercurio, se a VM foi criada pelo deploy
  # automatizado). `sudo cat`: o k3s.yaml e 600 (root) desde o hardening do
  # bootstrap; `cat` como ubuntu falharia e a prova abortaria o apply.
  local key_ref="op://Personal/Pessoal/private key?ssh-format=openssh"
  [[ "${K3S_USE_MERCURIO_KEY:-false}" == "true" ]] && key_ref="op://Lab-IAC/Mercurio SSH/private key"
  op read --out-file "$WORK_DIR/vm_key" --file-mode 0600 --force "$key_ref" >/dev/null \
    || die "nao consegui ler a chave SSH da vm-regulus no 1Password"
  log "Prova: SSH + kubectl pelo tunel (kubeconfig temporario)"
  ssh -i "$WORK_DIR/vm_key" -p "$LOCAL_SSH_PORT" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new \
      -o UserKnownHostsFile="$WORK_DIR/known_hosts" -o LogLevel=ERROR -o ConnectTimeout=15 \
      ubuntu@127.0.0.1 "sudo cat /etc/rancher/k3s/k3s.yaml" >"$WORK_DIR/k3s.yaml" 2>"$WORK_DIR/kube.log" \
    || { mask <"$WORK_DIR/kube.log" >&2; die "SSH pelo Bastion falhou — NAO feche a security list"; }
  grep -q 'https://127.0.0.1:6443' "$WORK_DIR/k3s.yaml" || die "k3s.yaml lido pelo tunel sem o server esperado"
  sed "s#https://127.0.0.1:6443#https://127.0.0.1:$LOCAL_API_PORT#g" "$WORK_DIR/k3s.yaml" >"$WORK_DIR/kubeconfig"
  READY_NODES="$(kubectl --kubeconfig "$WORK_DIR/kubeconfig" get nodes --no-headers 2>/dev/null \
    | awk '$2 == "Ready"' | wc -l | tr -d ' ')"
  [[ "$READY_NODES" -ge 1 ]] || die "kubectl pelo Bastion sem node Ready"
}

main() {
  precheck

  log "Plan de network/bastion"
  local brc=0
  bastion_plan_guard || brc=$?

  log "Plan de identity/object-storage (--plan-only, nada e escrito)"
  bash "$IAM_SCRIPT" --plan-only || die "plan do IAM do Object Storage falhou ou tem acao proibida"

  if [[ "$PLAN_ONLY" -eq 1 ]]; then
    log "--plan-only: nenhuma escrita executada"
    return 0
  fi
  if [[ "$ASSUME_YES" -ne 1 ]]; then
    local answer
    read -r -p "Aplicar Bastion e IAM do Object Storage conforme os plans acima? Digite 'aplicar': " answer
    [[ "$answer" == "aplicar" ]] || die "cancelado pelo operador"
  fi

  if [[ "$brc" -eq 2 ]]; then
    log "Apply de network/bastion"
    tg "$BASTION_UNIT" apply -input=false -no-color "$WORK_DIR/bastion.tfplan" >"$WORK_DIR/bastion-apply.log" 2>&1 \
      || { grep -E 'Error' "$WORK_DIR/bastion-apply.log" | mask >&2 || true; die "apply de network/bastion falhou"; }
    brc=0
    bastion_plan_guard || brc=$?
    [[ "$brc" -eq 0 ]] || die "network/bastion com diff depois do apply"
  else
    log "network/bastion ja convergido"
  fi
  local bastion_id
  bastion_id="$(tg "$BASTION_UNIT" output -raw bastion_id 2>/dev/null)"
  [[ "$bastion_id" == ocid1.bastion.* ]] || die "output bastion_id ausente"
  wait_bastion_active "$bastion_id"
  prove_admin_path "$bastion_id"

  log "Apply de IAM do Object Storage"
  bash "$IAM_SCRIPT" --yes

  echo
  echo "=== Resumo do comando do dono (sem segredos, OCIDs ou IPs) ==="
  echo "Bastion: ACTIVE; plan sem diff"
  echo "Caminho administrativo via Bastion: SSH 62222 OK; kubectl OK ($READY_NODES node(s) Ready)"
  echo "IAM Object Storage: ver resumo verificado acima"
  echo "Proximo passo (agente, sem API key do dono): aplicar network/vcn (fecha 6443/62222 publicos)"
}

if [[ "${OCI_OWNER_APPLY_LIB_ONLY:-0}" != "1" ]]; then
  main
fi
