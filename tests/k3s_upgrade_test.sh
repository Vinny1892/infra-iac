#!/usr/bin/env bash
# Testes do upgrade/rollback do K3s por node (deploy.sh upgrade-k3s /
# rollback-k3s + scripts/k3s-node-upgrade.sh). Nada fala com o cluster: as
# funcoes reais rodam com kubectl/ssh/systemctl substituidos por stubs.
# Stubs (date, kc, systemctl...) sao chamados indiretamente pelas funcoes
# carregadas com source, e as variaveis de configuracao sao lidas por elas.
# shellcheck disable=SC2329,SC2034,SC1003,SC2016
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
APPS="$ROOT/oci/tenancy/regulus/us_ashburn_1/applications"
K3S="$APPS/k3s"
DEPLOY="${K3S_TEST_DEPLOY:-$K3S/deploy.sh}"
INSTALL="$K3S/scripts/install-k3s.sh"
NODE="$K3S/scripts/k3s-node-upgrade.sh"
VM_HCL="$APPS/compute/vm/terragrunt.hcl"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pin() { sed -n "s/^$1=\"\\(.*\\)\"$/\\1/p" "$2"; }

# --- 1. Pin consistente entre os scripts ------------------------------------
for v in K3S_VERSION K3S_INSTALL_URL K3S_INSTALL_SHA256 K3S_BINARY_SHA256; do
  a=$(pin "$v" "$DEPLOY"); b=$(pin "$v" "$INSTALL")
  [ -n "$a" ] || fail "deploy.sh sem $v"
  [ "$a" = "$b" ] || fail "$v diverge: deploy.sh='$a' install-k3s.sh='$b'"
done
ver=$(pin K3S_VERSION "$DEPLOY")
[[ "$ver" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]] || fail "K3S_VERSION com formato invalido: $ver"
[ "$(pin K3S_INSTALL_URL "$DEPLOY")" = "https://raw.githubusercontent.com/k3s-io/k3s/$ver/install.sh" ] || \
  fail "K3S_INSTALL_URL nao aponta para a tag $ver"
grep -qxF "  k3s_version  = \"$ver\"" "$VM_HCL" || fail "compute/vm/terragrunt.hcl nao fixa $ver"
for v in K3S_INSTALL_SHA256 K3S_BINARY_SHA256 K3S_PREV_INSTALL_SHA256 K3S_PREV_BINARY_SHA256; do
  [[ "$(pin "$v" "$DEPLOY")" =~ ^[0-9a-f]{64}$ ]] || fail "$v nao e um sha256"
done

# --- 2. Rollback com versao anterior pinada ---------------------------------
prev=$(pin K3S_PREV_VERSION "$DEPLOY")
[[ "$prev" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]] || fail "K3S_PREV_VERSION ausente ou invalida"
[ "$prev" != "$ver" ] || fail "K3S_PREV_VERSION igual a K3S_VERSION"
[ "$(pin K3S_PREV_INSTALL_URL "$DEPLOY")" = "https://raw.githubusercontent.com/k3s-io/k3s/$prev/install.sh" ] || \
  fail "K3S_PREV_INSTALL_URL nao aponta para a tag $prev"
[ "$(pin K3S_PREV_BINARY_SHA256 "$DEPLOY")" != "$(pin K3S_BINARY_SHA256 "$DEPLOY")" ] || \
  fail "binario anterior e atual com o mesmo sha"
[ "$(printf '%s\n%s\n' "$prev" "$ver" | sort -V | tail -1)" = "$ver" ] || fail "K3S_PREV_VERSION nao e anterior"

# --- 3. sha256 verificado (instalador E binario) ------------------------------
grep -q 'printf .*UPG_INSTALL_SHA256.*sha256sum -c -' "$NODE" || fail "node nao verifica o sha do install.sh"
grep -q 'printf .*UPG_BINARY_SHA256.*sha256sum -c -' "$NODE" || fail "node nao verifica o sha do binario"
grep -q 'INSTALL_K3S_SKIP_DOWNLOAD=true' "$NODE" || fail "instalador ainda baixa um binario nao pinado"
grep -q 'K3S_BINARY_SHA256.*sha256sum -c -' "$INSTALL" || fail "install-k3s.sh nao confere o binario"
grep -q "K3S_BINARY_SHA256' /usr/local/bin/k3s | sha256sum -c -" "$DEPLOY" || fail "join_agent nao confere o binario"
# o binario verificado entra ANTES de o instalador rodar
l_bin=$(grep -n 'UPG_BINARY_SHA256.*sha256sum -c -' "$NODE" | head -1 | cut -d: -f1)
l_inst=$(grep -n -F "sh \"\$installer\"" "$NODE" | head -1 | cut -d: -f1)
[ "$l_bin" -lt "$l_inst" ] || fail "binario verificado depois do instalador"

# --- Carrega o deploy.sh em modo biblioteca ----------------------------------
load_deploy() {
  # shellcheck disable=SC1090
  DEPLOY_SH_LIB_ONLY=1 source "$DEPLOY"
  set +e
}

# --- 4. Janela proibida 03:15-05:00Z -----------------------------------------
(
  load_deploy
  for t in 0315 0330 0400 0430 0459; do
    in_upgrade_blackout "$t" || fail "$t deveria estar na janela proibida"
  done
  for t in 0000 0314 0500 0800 1200 2359; do
    if in_upgrade_blackout "$t"; then fail "$t nao deveria estar na janela"; fi
  done
  # gate_window usa o relogio de verdade: recusa as 04:00Z, aceita as 12:00Z
  date() { echo 0400; }
  if gate_window >/dev/null; then fail "gate_window aceitou 04:00Z"; fi
  date() { echo 1200; }
  gate_window >/dev/null || fail "gate_window recusou 12:00Z"
  exit 0
) || exit 1

# --- 5. Gates contra fixtures -------------------------------------------------
# O teste direto de cada gate nao prova que o runner realmente os chama.
# Registra a orquestracao para que a remocao de qualquer gate obrigatorio seja
# observavel (e exercitada por mutacao no fim deste arquivo). Vem antes da
# matriz de fixtures para que a remocao morra aqui, com o motivo proprio, e a
# neutralizacao (`|| true`, que ainda chama o gate) morra na matriz.
(
  load_deploy
  calls="$tmp/gate-calls"; : > "$calls"
  gate_window() { echo window >> "$calls"; }
  gate_nodes() { echo nodes >> "$calls"; }
  gate_longhorn() { echo longhorn >> "$calls"; }
  gate_argocd() { echo argocd >> "$calls"; }
  gate_alerts() { echo alerts >> "$calls"; }
  run_upgrade_gates pre >/dev/null || fail "runner recusou gates verdes"
  expected=$'window\nnodes\nlonghorn\nargocd\nalerts'
  [ "$(cat "$calls")" = "$expected" ] || fail "runner nao chamou todos os gates obrigatorios: $(tr '\n' ' ' < "$calls")"
  exit 0
) || exit 1

fx="$tmp/fx"; mkdir -p "$fx"
node_json() { # $1=regulus Ready, $2=danebola Ready, $3=danebola unschedulable
  cat <<EOF
{"items":[
 {"metadata":{"name":"vm-regulus-vnic"},"spec":{},"status":{"conditions":[{"type":"Ready","status":"$1"}]}},
 {"metadata":{"name":"danebola-vnic"},"spec":{"unschedulable":$3},"status":{"conditions":[{"type":"Ready","status":"$2"}]}}]}
EOF
}
vol_json() { # $1=robustness do 7o volume anexado
  local i items=""
  for i in 1 2 3 4 5 6; do items="$items{\"metadata\":{\"name\":\"v$i\"},\"status\":{\"state\":\"attached\",\"robustness\":\"healthy\"}},"; done
  items="$items{\"metadata\":{\"name\":\"v7\"},\"status\":{\"state\":\"attached\",\"robustness\":\"$1\"}},"
  items="$items{\"metadata\":{\"name\":\"old\"},\"status\":{\"state\":\"detached\",\"robustness\":\"unknown\"}}"
  echo "{\"items\":[$items]}"
}
node_json True True false > "$fx/nodes-ok"
node_json True False false > "$fx/nodes-notready"
node_json True True true > "$fx/nodes-cordoned"
vol_json healthy > "$fx/vols-ok"
vol_json degraded > "$fx/vols-degraded"
echo '{"items":[{"metadata":{"name":"e1"},"status":{"rebuildStatus":{},"replicaModeMap":{"r1":"RW"}}}]}' > "$fx/eng-ok"
echo '{"items":[{"metadata":{"name":"e1"},"status":{"rebuildStatus":{"tcp://x":{"isRebuilding":true}},"replicaModeMap":{"r1":"RW","r2":"WO"}}}]}' > "$fx/eng-rebuild"
echo '{"items":[{"metadata":{"name":"e1"},"status":{"rebuildStatus":{},"replicaModeMap":{"r1":"RW","r2":"WO"}}}]}' > "$fx/eng-wo"
echo '{"items":[{"metadata":{"name":"a"},"status":{"sync":{"status":"Synced"},"health":{"status":"Healthy"}}}]}' > "$fx/apps-ok"
echo '{"items":[{"metadata":{"name":"a"},"status":{"sync":{"status":"OutOfSync"},"health":{"status":"Healthy"}}}]}' > "$fx/apps-bad"
echo '{"items":[]}' > "$fx/apps-empty"
echo '[{"labels":{"alertname":"Watchdog","severity":"none"},"status":{"state":"active"}}]' > "$fx/alerts-ok"
echo '[{"labels":{"alertname":"KubeNodeNotReady","severity":"critical"},"status":{"state":"active"}}]' > "$fx/alerts-crit"

(
  load_deploy
  NODES=nodes-ok VOLS=vols-ok ENG=eng-ok APPS=apps-ok ALERTS=alerts-ok
  kc() {
    case "$*" in
      "get nodes -o json") cat "$fx/$NODES" ;;
      *"get volumes.longhorn.io"*) cat "$fx/$VOLS" ;;
      *"get engines.longhorn.io"*) cat "$fx/$ENG" ;;
      *"get applications.argoproj.io"*) cat "$fx/$APPS" ;;
      "get --raw "*) [ "$ALERTS" = down ] && return 1; cat "$fx/$ALERTS" ;;
      *) echo "kc inesperado: $*" >&2; return 1 ;;
    esac
  }
  expect() { # expect ok|bad <gate> [args]
    local want="$1"; shift
    if "$@" >/dev/null; then got=ok; else got=bad; fi
    [ "$got" = "$want" ] || fail "$* deu $got (esperado $want) com NODES=$NODES VOLS=$VOLS ENG=$ENG APPS=$APPS ALERTS=$ALERTS"
  }
  expect ok gate_nodes
  expect ok gate_longhorn
  expect ok gate_argocd
  expect ok gate_alerts
  expect ok gate_single_node vm-regulus-vnic
  NODES=nodes-notready; expect bad gate_nodes; NODES=nodes-ok
  VOLS=vols-degraded; expect bad gate_longhorn; VOLS=vols-ok
  ENG=eng-rebuild; expect bad gate_longhorn; ENG=eng-ok
  ENG=eng-wo; expect bad gate_longhorn; ENG=eng-ok
  LONGHORN_EXPECTED_HEALTHY=8; expect bad gate_longhorn; LONGHORN_EXPECTED_HEALTHY=7
  APPS=apps-bad; expect bad gate_argocd
  APPS=apps-empty; expect bad gate_argocd; APPS=apps-ok
  ALERTS=alerts-crit; expect bad gate_alerts
  ALERTS=down; expect bad gate_alerts; ALERTS=alerts-ok
  # um node por vez: outro node cordoned reprova; o proprio alvo cordoned (retomada) passa
  NODES=nodes-cordoned
  expect bad gate_single_node vm-regulus-vnic
  expect ok gate_single_node danebola-vnic
  NODES=nodes-ok
  # pre inclui a janela; post nao, e espera
  date() { echo 0400; }
  expect bad run_upgrade_gates pre
  expect ok run_upgrade_gates post
  UPGRADE_POST_TIMEOUT_S=0 UPGRADE_POLL_S=0
  VOLS=vols-degraded; expect bad run_upgrade_gates post; VOLS=vols-ok
  # Cada gate reprovado tem de reprovar o runner. So registrar a chamada nao
  # pega `gate_x || true`: o gate roda, mas a falha some.
  NODES=nodes-notready; expect bad run_upgrade_gates post; NODES=nodes-ok
  APPS=apps-bad; expect bad run_upgrade_gates post; APPS=apps-ok
  ALERTS=alerts-crit; expect bad run_upgrade_gates post; ALERTS=alerts-ok
  expect ok run_upgrade_gates post
  exit 0
) || exit 1

# --- 6. Fluxo do upgrade/rollback (ordem das operacoes) ----------------------
run_flow() { # run_flow <node> <action> <restore> <kubelet-other> <node-binary-version> <node-binary-sha>
  (
    load_deploy
    # Um deploy mutado vive no tmp; preserve o caminho real das units para que a
    # mutacao teste o gate, nao a localizacao do arquivo copiado.
    OCI_UNIT_DIR=$(cd "$K3S/../.." && pwd)
    log="$tmp/flow.log"; : > "$log"
    UPGRADE_LOCK_FILE="$tmp/lock" UPGRADE_POST_TIMEOUT_S=0 UPGRADE_POLL_S=0
    OTHER_VER="$4" NODE_VER="$5" NODE_SHA="$6" CUR_VER="$5"
    run_upgrade_gates() { echo "gates $1" >> "$log"; [ "${GATES_RED:-}" != 1 ]; }
    gate_single_node() { echo "single $1" >> "$log"; [ "${SINGLE_RED:-}" != 1 ]; }
    get_vm_ip() { echo 10.0.0.1; }
    get_danebola_ip() { echo 10.0.0.2; }
    prepare_known_host() { :; }
    detect_ssh_port() { echo 62222; }
    wait_node_version() { echo "wait $1 $2" >> "$log"; }
    node_kubelet_version() { echo "$OTHER_VER"; }
    kc() { echo "kc $*" >> "$log"; }
    k3s_node_exec() {
      local sub="$3"; shift 3
      echo "exec $sub $*" >> "$log"
      case "$sub" in
        status) printf 'VERSION=%s\nBINARY_SHA256=%s\n' "$NODE_VER" "$NODE_SHA" ;;
        snapshot)
          [ "${SNAPSHOT_FAIL:-}" != 1 ] || return 1
          printf '%s\n' "${SNAPSHOT_OUTPUT-SNAPSHOT_DIR=/var/lib/rancher/k3s/upgrade-backup/$NODE_VER-20261216T120000Z}"
          ;;
      esac
    }
    upgrade_k3s_node "$1" "$2" "$3" > "$tmp/flow.out" 2>&1
  )
}
line_of() { grep -n -F -- "$1" "$tmp/flow.log" | head -1 | cut -d: -f1; }
cur_sha=$(pin K3S_BINARY_SHA256 "$DEPLOY")
prev_sha=$(pin K3S_PREV_BINARY_SHA256 "$DEPLOY")

# upgrade do server: gates -> cordon -> snapshot -> install(ver) -> wait -> uncordon -> gates post
run_flow regulus upgrade "" "$prev" "$prev" "$prev_sha" || { cat "$tmp/flow.out"; fail "upgrade regulus falhou"; }
for step in "gates pre" "kc cordon vm-regulus-vnic" "exec snapshot UPG_ROLE=server" \
            "exec install UPG_ROLE=server UPG_VERSION=$ver" "wait vm-regulus-vnic $ver" \
            "kc uncordon vm-regulus-vnic" "gates post" "single vm-regulus-vnic"; do
  [ -n "$(line_of "$step")" ] || fail "upgrade regulus sem o passo '$step'"
done
[ "$(line_of "gates pre")" -lt "$(line_of "kc cordon")" ] || fail "cordon antes dos gates"
[ "$(line_of "exec snapshot")" -lt "$(line_of "exec install")" ] || fail "install antes do snapshot"
[ "$(line_of "exec install")" -lt "$(line_of "kc uncordon")" ] || fail "uncordon antes do install"
[ "$(line_of "kc uncordon")" -lt "$(line_of "gates post")" ] || fail "pos-checagem antes do uncordon"
grep -q "UPG_BINARY_SHA256=$cur_sha" "$tmp/flow.log" || fail "upgrade nao passa o sha do binario pinado"
if grep -q -- '-drain\| drain ' "$tmp/flow.log"; then fail "upgrade faz drain (parecer: cordon basta)"; fi
# gate pre vermelho: aborta sem tocar no node
if GATES_RED=1 run_flow regulus upgrade "" "$prev" "$prev" "$prev_sha"; then fail "upgrade seguiu com gate vermelho"; fi
if grep -q -E 'kc cordon|exec (snapshot|install)' "$tmp/flow.log"; then fail "gate vermelho mas o node foi tocado"; fi
# outro node cordoned (gate_single_node vermelho): aborta sem tocar no node
if SINGLE_RED=1 run_flow regulus upgrade "" "$prev" "$prev" "$prev_sha"; then fail "upgrade seguiu com outro node cordoned"; fi
if grep -q -E 'kc cordon|exec (snapshot|install)' "$tmp/flow.log"; then fail "gate_single_node vermelho mas o node foi tocado"; fi
# Snapshot vazio ou comando de copia falhando abortam antes do install.
if SNAPSHOT_OUTPUT="" run_flow regulus upgrade "" "$prev" "$prev" "$prev_sha"; then fail "upgrade seguiu com snapshot vazio"; fi
if grep -q 'exec install' "$tmp/flow.log"; then fail "snapshot vazio mas o binario foi trocado"; fi
if SNAPSHOT_FAIL=1 run_flow regulus upgrade "" "$prev" "$prev" "$prev_sha"; then fail "upgrade seguiu com copia de seguranca falhando"; fi
if grep -q 'exec install' "$tmp/flow.log"; then fail "copia de seguranca falhou mas o binario foi trocado"; fi

# agent nao recebe snapshot; e recusa subir antes do server (version skew)
run_flow danebola upgrade "" "$ver" "$prev" "$prev_sha" || { cat "$tmp/flow.out"; fail "upgrade danebola falhou"; }
if grep -q 'exec snapshot' "$tmp/flow.log"; then fail "snapshot no agent"; fi
grep -q "exec install UPG_ROLE=agent UPG_VERSION=$ver" "$tmp/flow.log" || fail "agent sem install"
if run_flow danebola upgrade "" "$prev" "$prev" "$prev_sha"; then fail "danebola subiu antes da regulus"; fi
grep -q 'faca upgrade nele primeiro' "$tmp/flow.out" || fail "recusa de skew sem mensagem clara"

# idempotente: ja na versao e com o binario do pin -> sem cordon/snapshot/install
run_flow regulus upgrade "" "$prev" "$ver" "$cur_sha" || fail "segunda execucao falhou"
if grep -q -E 'exec (snapshot|install)|kc cordon' "$tmp/flow.log"; then fail "upgrade nao e idempotente"; fi
grep -q 'gates post' "$tmp/flow.log" || fail "execucao idempotente sem pos-checagem"
# mesma versao mas binario diferente do pin -> reinstala
run_flow regulus upgrade "" "$prev" "$ver" "$prev_sha" || fail "reinstalacao falhou"
grep -q 'exec install' "$tmp/flow.log" || fail "binario fora do pin nao foi reinstalado"

# rollback: versao/sha ANTERIORES, ordem inversa (agent primeiro), sem snapshot
run_flow danebola rollback "" "$ver" "$ver" "$cur_sha" || { cat "$tmp/flow.out"; fail "rollback danebola falhou"; }
grep -q "exec install UPG_ROLE=agent UPG_VERSION=$prev .*UPG_BINARY_SHA256=$prev_sha" "$tmp/flow.log" || \
  fail "rollback nao instala a versao anterior pinada"
if grep -q 'exec snapshot' "$tmp/flow.log"; then fail "rollback tirou snapshot"; fi
if run_flow regulus rollback "" "$ver" "$ver" "$cur_sha"; then fail "rollback do server com agent ainda na nova"; fi
snap=/var/lib/rancher/k3s/upgrade-backup/$prev-20261216T120000Z
# Sem --restore-datastore, o rollback reinstala o binario anterior sem jamais
# chamar restore, mesmo no server.
run_flow regulus rollback "" "$prev" "$ver" "$cur_sha" || { cat "$tmp/flow.out"; fail "rollback sem restore falhou"; }
if grep -q 'exec restore' "$tmp/flow.log"; then fail "restore do datastore rodou sem --restore-datastore"; fi
run_flow regulus rollback "$snap" "$prev" "$ver" "$cur_sha" || { cat "$tmp/flow.out"; fail "rollback com restore falhou"; }
[ "$(line_of "exec restore UPG_ROLE=server UPG_RESTORE_DIR=$snap")" -lt "$(line_of "exec install UPG_ROLE=server UPG_VERSION=$prev")" ] || \
  fail "restore do datastore depois do install"

# --- 7. CLI: um node por chamada e restore so com flag explicita ---------------
cli() { bash "$DEPLOY" "$@" > "$tmp/cli.out" 2>&1; }
if cli upgrade-k3s; then fail "upgrade-k3s sem --node aceito"; fi
grep -q 'exige --node' "$tmp/cli.out" || fail "mensagem de --node ausente"
if cli upgrade-k3s --node regulus --node danebola; then fail "dois nodes numa chamada"; fi
grep -q 'UM node por chamada' "$tmp/cli.out" || fail "mensagem de um node por vez ausente"
if cli upgrade-k3s --node regulus,danebola; then fail "lista de nodes aceita"; fi
if cli upgrade-k3s --node all; then fail "node invalido aceito"; fi
if cli verify --node regulus; then fail "--node aceito fora do upgrade"; fi
if cli rollback-k3s --node danebola --restore-datastore "$snap"; then fail "restore no agent aceito"; fi
if cli upgrade-k3s --node regulus --restore-datastore "$snap"; then fail "restore no upgrade aceito"; fi
if cli rollback-k3s --node regulus --restore-datastore /tmp/x; then fail "restore fora do upgrade-backup aceito"; fi
if cli rollback-k3s --node regulus --restore-datastore "$snap/../../server"; then fail "restore com .. aceito"; fi
# Nao encadeie o produtor ao grep -q sob pipefail: quando grep fecha cedo, bash
# recebe SIGPIPE e o teste vira uma moeda (rc 141).
bash "$DEPLOY" --help > "$tmp/help.out"
grep -q 'upgrade-k3s --node' "$tmp/help.out" || fail "usage sem upgrade-k3s"

# --- 8. Dispatch E2E da CLI, sem rede -----------------------------------------
# Executa o deploy.sh inteiro (parser + validacao + case final). A copia recebe
# stubs imediatamente antes do dispatcher: assim nenhuma chamada real a op/SSH
# acontece, mas a ausencia de um branch no case final continua observavel.
dispatch_harness="$tmp/deploy-dispatch.sh"
awk '
  /^case "\$MODE" in$/ { cases++ }
  cases == 2 && !injected {
    print "preflight_check() { echo preflight_check >> \"$DISPATCH_LOG\"; }"
    print "prepare_ssh_key() { echo prepare_ssh_key >> \"$DISPATCH_LOG\"; }"
    print "upgrade_k3s_node() { printf \047upgrade_k3s_node <%s> <%s> <%s>\\n\047 \"${1-}\" \"${2-}\" \"${3-}\" >> \"$DISPATCH_LOG\"; }"
    injected=1
  }
  { print }
  END { if (!injected) exit 1 }
' "$DEPLOY" > "$dispatch_harness" || fail "nao foi possivel montar harness de dispatch"
chmod +x "$dispatch_harness"

dispatch() {
  : > "$tmp/dispatch.log"
  DISPATCH_LOG="$tmp/dispatch.log" OP_SERVICE_ACCOUNT_TOKEN=test-only \
    bash "$dispatch_harness" --use-mercurio-key "$@" > "$tmp/dispatch.out" 2>&1
}
expect_dispatch() {
  local expected="$1"; shift
  dispatch "$@" || { cat "$tmp/dispatch.out" >&2; fail "dispatch falhou: $*"; }
  [ "$(cat "$tmp/dispatch.log")" = "$expected" ] || \
    fail "dispatch errado para '$*': $(tr '\n' ' ' < "$tmp/dispatch.log")"
}
expected_upgrade_regulus=$'preflight_check\nprepare_ssh_key\nupgrade_k3s_node <regulus> <upgrade> <>'
expected_upgrade_danebola=$'preflight_check\nprepare_ssh_key\nupgrade_k3s_node <danebola> <upgrade> <>'
expected_rollback_danebola=$'preflight_check\nprepare_ssh_key\nupgrade_k3s_node <danebola> <rollback> <>'
expected_restore=$'preflight_check\nprepare_ssh_key\nupgrade_k3s_node <regulus> <rollback> <'"$snap"'>'
expect_dispatch "$expected_upgrade_regulus" upgrade-k3s --node regulus
expect_dispatch "$expected_upgrade_danebola" upgrade-k3s --node danebola
expect_dispatch "$expected_rollback_danebola" rollback-k3s --node danebola
expect_dispatch "$expected_restore" rollback-k3s --node regulus --restore-datastore "$snap"
if dispatch comando-invalido; then fail "dispatcher aceitou comando invalido"; fi
[ ! -s "$tmp/dispatch.log" ] || fail "comando invalido executou funcoes: $(cat "$tmp/dispatch.log")"

# --- 9. Passo no node (k3s-node-upgrade.sh) ------------------------------------
root="$tmp/node"; mkdir -p "$root/units" "$root/data/server/db" "$root/bin"
# formato real do instalador: um argumento por linha, entre aspas simples
printf '%s\n' '[Service]' 'ExecStartPre=-/sbin/modprobe br_netfilter' 'ExecStart=/usr/local/bin/k3s \' '    server \' \
  "	'--write-kubeconfig-mode' \\" "	'600' \\" "	'--disable=traefik' \\" "	'--disable=servicelb' \\" \
  "	'--tls-san' \\" "	'150.0.0.1' \\" '' > "$root/units/k3s.service"
printf '%s\n' 'ExecStart=/usr/local/bin/k3s server --disable=traefik' > "$root/units/k3s-nosvclb.service"
printf '%s\n' 'ExecStart=/usr/local/bin/k3s \' '    agent \' "	'--node-label' \\" "	'workload=minecraft' \\" '' > "$root/units/k3s-agent.service"
printf '#!/bin/sh\necho "k3s version %s (abc)"\n' "$prev" > "$root/bin/k3s"; chmod +x "$root/bin/k3s"
echo sqlite > "$root/data/server/db/state.db"; echo tok > "$root/data/server/token"

node_lib() { # node_lib <role> -> carrega o script do node com stubs
  export UPG_ROLE="$1" UPG_BIN="$root/bin/k3s" UPG_UNIT_DIR="$root/units" UPG_DATA_DIR="$root/data"
  # shellcheck disable=SC1090
  UPG_LIB_ONLY=1 source "$NODE"
  set +e
  systemctl() { echo "systemctl $*" >> "$root/calls"; }
}
(
  node_lib server
  mapfile -t a < <(unit_exec_args "$root/units/k3s.service")
  [ "${a[*]}" = "server --write-kubeconfig-mode 600 --disable=traefik --disable=servicelb --tls-san 150.0.0.1" ] || \
    fail "flags do server lidas errado: ${a[*]}"
  load_exec_args || fail "load_exec_args recusou unit valida"
  UNIT="$root/units/k3s-nosvclb.service"
  if (load_exec_args) 2>/dev/null; then fail "unit sem --disable=servicelb aceita"; fi
  exit 0
) || exit 1
(
  node_lib agent
  load_exec_args || fail "agent valido recusado"
  [ "${EXEC_ARGS[*]}" = "agent --node-label workload=minecraft" ] || fail "flags do agent: ${EXEC_ARGS[*]}"
  exit 0
) || exit 1
(
  node_lib server
  out=$(cmd_snapshot) || fail "snapshot falhou"
  dir=${out#SNAPSHOT_DIR=}
  case "$dir" in "$root/data/upgrade-backup/$prev-"*) ;; *) fail "snapshot fora de upgrade-backup/<versao-antiga>-<ts>: $dir" ;; esac
  [ -f "$dir/db/state.db" ] && [ -f "$dir/token" ] && [ -f "$dir/k3s-$prev" ] || fail "snapshot sem db/, token ou binario antigo"
  (cd "$dir" && sha256sum --quiet -c SHA256SUMS) || fail "SHA256SUMS do snapshot nao confere"
  grep -q '^systemctl stop k3s$' "$root/calls" || fail "snapshot sem parar o k3s"
  [ "$(grep -n 'stop k3s' "$root/calls" | cut -d: -f1)" -lt "$(grep -n 'start k3s' "$root/calls" | cut -d: -f1)" ] || \
    fail "snapshot nao sobe o k3s depois da copia"
  # restore: recusa fora do upgrade-backup e snapshot corrompido; restaura e guarda o atual
  if (UPG_RESTORE_DIR="$root/data/server" cmd_restore) 2>/dev/null; then fail "restore fora de upgrade-backup aceito"; fi
  echo atual > "$root/data/server/db/state.db"
  UPG_RESTORE_DIR="$dir" cmd_restore >/dev/null || fail "restore falhou"
  [ "$(cat "$root/data/server/db/state.db")" = sqlite ] || fail "restore nao trouxe o db do snapshot"
  compgen -G "$root/data/server/db.pre-restore-*" >/dev/null || fail "restore apagou o db atual em vez de guardar"
  echo x >> "$dir/token"
  if (UPG_RESTORE_DIR="$dir" cmd_restore) >/dev/null 2>&1; then fail "snapshot corrompido aceito"; fi
  # copia falhando no meio: o k3s volta mesmo assim (control plane nao fica parado)
  # (root le arquivo 000, entao o caso so e exercitavel sem root)
  if [ "$(id -u)" != 0 ]; then
    : > "$root/calls"; chmod 000 "$root/data/server/db/state.db"
    # Sem contar com set -e (ignorado em contexto de ||/if): a falha tem de vir
    # do `|| die` explicito nas copias.
    rc=0; (cmd_snapshot) >/dev/null 2>&1 || rc=$?
    [ "$rc" != 0 ] || fail "snapshot com copia falha deu sucesso"
    chmod 600 "$root/data/server/db/state.db"
    grep -q '^systemctl start k3s$' "$root/calls" || fail "snapshot que falhou deixou o k3s parado"
  fi
  exit 0
) || exit 1
(
  node_lib server
  uname() { echo aarch64; }
  curl() { fail "install idempotente baixou algo: $*"; }
  UPG_VERSION="$prev" UPG_INSTALL_URL=x UPG_INSTALL_SHA256=x UPG_BINARY_SHA256=$(sha256sum "$root/bin/k3s" | awk '{print $1}')
  out=$(cmd_install) || fail "install idempotente falhou"
  [ "$out" = "ALREADY=$prev" ] || fail "install idempotente: $out"
  uname() { echo x86_64; }
  if (cmd_install) 2>/dev/null; then fail "install aceitou arquitetura sem pin"; fi
  exit 0
) || exit 1

# Install nao idempotente, executado como no node: processo proprio com o
# `set -euo pipefail` do script e o trap EXIT disparando depois que cmd_install
# retorna. So curl/uname/systemctl sao stubs no PATH (sem rede, sem systemd).
install_tmp="$tmp/install-path"; mkdir -p "$install_tmp/stubs" "$install_tmp/run"
printf '#!/bin/sh\nexit 0\n' > "$install_tmp/installer.fixture"
printf '#!/bin/sh\necho "k3s version %s (def)"\n' "$ver" > "$install_tmp/k3s.fixture"
printf '#!/bin/sh\necho aarch64\n' > "$install_tmp/stubs/uname"
printf '#!/bin/sh\nexit 0\n' > "$install_tmp/stubs/systemctl"
# curl -fsSL <url> -o <dest>
printf '#!/bin/sh\ncase "$2" in fixture://installer) cp "%s" "$4" ;; *) cp "%s" "$4" ;; esac\n' \
  "$install_tmp/installer.fixture" "$install_tmp/k3s.fixture" > "$install_tmp/stubs/curl"
chmod +x "$install_tmp"/*.fixture "$install_tmp"/stubs/*
install_sha=$(sha256sum "$install_tmp/installer.fixture" | awk '{print $1}')
binary_sha=$(sha256sum "$install_tmp/k3s.fixture" | awk '{print $1}')
run_node_install() { # run_node_install <binary-sha-pin>; saida em $install_tmp/out
  printf '#!/bin/sh\necho "k3s version %s (abc)"\n' "$prev" > "$root/bin/k3s"; chmod +x "$root/bin/k3s"
  rm -f "$root/bin/k3s-$prev"
  env PATH="$install_tmp/stubs:$PATH" TMPDIR="$install_tmp/run" \
    UPG_ROLE=server UPG_BIN="$root/bin/k3s" UPG_UNIT_DIR="$root/units" UPG_DATA_DIR="$root/data" \
    UPG_VERSION="$ver" UPG_INSTALL_URL=fixture://installer \
    UPG_INSTALL_SHA256="$install_sha" UPG_BINARY_SHA256="$1" \
    bash "$NODE" install > "$install_tmp/out" 2>&1
}
rc=0; run_node_install "$binary_sha" || rc=$?
install_out=$(cat "$install_tmp/out")
[ "$rc" = 0 ] || fail "install nao idempotente terminou rc=$rc: $install_out"
grep -qxF "INSTALLED=$ver" "$install_tmp/out" || fail "install nao idempotente sem INSTALLED: $install_out"
if grep -q 'unbound variable' "$install_tmp/out"; then fail "EXIT trap acessou local fora de escopo: $install_out"; fi
[ -z "$(ls -A "$install_tmp/run")" ] || fail "install nao limpou o instalador temporario: $(ls "$install_tmp/run")"
if compgen -G "$root/bin/k3s.new.*" >/dev/null; then fail "install deixou binario temporario"; fi
[ "$(sha256sum "$root/bin/k3s" | awk '{print $1}')" = "$binary_sha" ] || fail "install nao trocou o binario pelo pinado"
[ -x "$root/bin/k3s-$prev" ] || fail "install nao guardou o binario anterior"

# Falha no meio (sha do binario fora do pin): aborta antes de trocar o binario,
# mas o trap ainda limpa instalador e download, sem unbound.
rc=0; run_node_install "$(printf '0%.0s' {1..64})" || rc=$?
fail_out=$(cat "$install_tmp/out")
[ "$rc" != 0 ] || fail "install com binario fora do pin deu sucesso"
if grep -q 'INSTALLED=' "$install_tmp/out"; then fail "install fora do pin anunciou INSTALLED"; fi
if grep -q 'unbound variable' "$install_tmp/out"; then fail "EXIT trap da falha acessou local fora de escopo: $fail_out"; fi
[ -z "$(ls -A "$install_tmp/run")" ] || fail "falha no install deixou o instalador temporario"
if compgen -G "$root/bin/k3s.new.*" >/dev/null; then fail "falha no install deixou o binario baixado"; fi
grep -q "k3s version $prev" "$root/bin/k3s" || fail "binario fora do pin substituiu o atual"

# Mutacao rapida: cada copia remove exatamente uma protecao. A suite filha tem
# de reprovar; se passar, os testes deixaram uma regressao de seguranca escapar.
if [ "${K3S_TEST_MUTANT:-}" != 1 ]; then
  mutation_rejected() { # mutation_rejected <nome> <falha-esperada> <sed-expr>
    local name="$1" expected="$2" expr="$3" mutant="$tmp/deploy-$1.sh"
    cp "$DEPLOY" "$mutant"
    sed -i "$expr" "$mutant"
    cmp -s "$DEPLOY" "$mutant" && fail "mutacao $name nao alterou deploy.sh"
    if K3S_TEST_MUTANT=1 K3S_TEST_DEPLOY="$mutant" bash "$0" > "$tmp/mutation-$name.out" 2>&1; then
      fail "mutacao $name sobreviveu (suite aceitou protecao removida)"
    fi
    grep -qF "$expected" "$tmp/mutation-$name.out" || \
      fail "mutacao $name morreu pelo motivo errado: $(tr '\n' ' ' < "$tmp/mutation-$name.out")"
  }
  mutation_rejected gate_nodes 'runner nao chamou todos os gates obrigatorios' '/^[[:space:]]*gate_nodes || falhas=/d'
  mutation_rejected gate_argocd 'runner nao chamou todos os gates obrigatorios' '/^[[:space:]]*gate_argocd || falhas=/d'
  mutation_rejected gate_alerts 'runner nao chamou todos os gates obrigatorios' '/^[[:space:]]*gate_alerts || falhas=/d'
  mutation_rejected gate_single_node "upgrade regulus sem o passo 'single vm-regulus-vnic'" \
    's/^[[:space:]]*gate_single_node "\$name" || exit 1/  : # gate_single_node neutralizado/'
  # Neutralizacao: o gate roda (a orquestracao registra), mas a falha e engolida.
  mutation_rejected gate_nodes_true 'run_upgrade_gates post deu ok (esperado bad) com NODES=nodes-notready' \
    's/^\([[:space:]]*gate_nodes\) || falhas=.*/\1 || true/'
  mutation_rejected gate_argocd_true 'run_upgrade_gates post deu ok (esperado bad) com NODES=nodes-ok VOLS=vols-ok ENG=eng-ok APPS=apps-bad' \
    's/^\([[:space:]]*gate_argocd\) || falhas=.*/\1 || true/'
  mutation_rejected gate_alerts_true 'run_upgrade_gates post deu ok (esperado bad) com NODES=nodes-ok VOLS=vols-ok ENG=eng-ok APPS=apps-ok ALERTS=alerts-crit' \
    's/^\([[:space:]]*gate_alerts\) || falhas=.*/\1 || true/'
  mutation_rejected gate_single_node_true 'upgrade seguiu com outro node cordoned' \
    's/^\([[:space:]]*gate_single_node "\$name"\) || exit 1/\1 || true/'
  mutation_rejected snapshot_abort 'upgrade seguiu com snapshot vazio' \
    '/snapshot nao confirmado; upgrade abortado/d'
  mutation_rejected restore_sem_flag 'restore do datastore rodou sem --restore-datastore' \
    's/^\([[:space:]]*\)if \[ -n "\$restore_dir" \]; then/\1if true; then/'
fi

echo "PASS: upgrade/rollback do K3s por node"
