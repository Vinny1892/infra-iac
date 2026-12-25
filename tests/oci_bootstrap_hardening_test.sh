#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OCI="$ROOT/oci"
K3S="$OCI/tenancy/regulus/us_ashburn_1/applications/k3s"
DEPLOY="$K3S/deploy.sh"
GET_KUBECONFIG="$K3S/get-kubeconfig.sh"
INSTALL="$K3S/scripts/install-k3s.sh"
CONFIGURE="$K3S/scripts/configure-regulus-host.sh"
MERCURIO="$OCI/tenancy/regulus/us_ashburn_1/applications/compute/mercurio/scripts/harden-mercurio-host.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

if grep -R -n -E 'StrictHostKeyChecking=no|UserKnownHostsFile=/dev/null' "$OCI"; then
  fail "OCI ainda desabilita verificacao de host key"
fi

grep -q 'StrictHostKeyChecking=yes' "$DEPLOY" || fail "deploy nao exige host key conhecida"
grep -q 'REGULUS_SSH_HOST_KEY_SHA256' "$DEPLOY" || fail "fingerprint da regulus nao e exigida"
grep -q 'DANEBOLA_SSH_HOST_KEY_SHA256' "$DEPLOY" || fail "fingerprint da danebola nao e exigida"
grep -q 'StrictHostKeyChecking=yes' "$GET_KUBECONFIG" || fail "get-kubeconfig nao exige host key conhecida"
grep -q 'REGULUS_SSH_HOST_KEY_SHA256' "$GET_KUBECONFIG" || fail "get-kubeconfig nao exige fingerprint"
grep -qF '=~ ^SHA256:[A-Za-z0-9+/]+={0,2}$' "$GET_KUBECONFIG" || fail "get-kubeconfig nao valida o formato do fingerprint"
grep -q 'for attempt in 1 2 3 4 5' "$DEPLOY" || fail "ssh-keyscan do deploy sem retry"
grep -q 'StrictHostKeyChecking=yes' "$MERCURIO" || fail "teste local do mercurio nao fixa host key"

if grep -R -n -F "K3S_TOKEN='" "$OCI"; then
  fail "token K3s ainda aparece em linha de comando"
fi
grep -q 'sudo cat /var/lib/rancher/k3s/server/node-token.*|.*ssh' "$DEPLOY" || \
  fail "token nao segue diretamente por stdin entre os hosts"
grep -q 'mktemp.*k3s-token' "$DEPLOY" || fail "token remoto nao usa arquivo temporario"
grep -q 'chmod 600.*token' "$DEPLOY" || fail "arquivo temporario do token nao e 0600"

# A versao e os hashes vem do pin do deploy.sh; a consistencia entre os
# scripts e coberta em detalhe por tests/k3s_upgrade_test.sh.
k3s_ver=$(sed -n 's/^K3S_VERSION="\(.*\)"$/\1/p' "$DEPLOY")
k3s_sha=$(sed -n 's/^K3S_INSTALL_SHA256="\(.*\)"$/\1/p' "$DEPLOY")
[[ "$k3s_sha" =~ ^[0-9a-f]{64}$ ]] || fail "deploy.sh sem K3S_INSTALL_SHA256 valido"
for script in "$DEPLOY" "$INSTALL"; do
  grep -qF "raw.githubusercontent.com/k3s-io/k3s/$k3s_ver/install.sh" "$script" || \
    fail "$script nao fixa o instalador na versao do K3s"
  grep -q "$k3s_sha" "$script" || \
    fail "$script nao fixa o sha256 do instalador"
  grep -q 'sha256sum -c' "$script" || fail "$script nao verifica o sha256"
done
if grep -R -n -E 'curl[^|]*get\.k3s\.io[^|]*\|' "$K3S"; then
  fail "instalacao ainda executa get.k3s.io por pipe"
fi

grep -q -- '--write-kubeconfig-mode 600' "$INSTALL" || fail "instalador nao gera kubeconfig 600"
grep -q 'chmod 600 /etc/rancher/k3s/k3s.yaml' "$CONFIGURE" || fail "modo idempotente nao corrige kubeconfig"

# O K3s reescreve o k3s.yaml e reaplica o modo de --write-kubeconfig-mode em
# todo start do server (pkg/server/server.go writeKubeConfig). O chmod sozinho
# volta a 644 no proximo restart: a flag no ExecStart tem de virar 600.
pin_fn=$(sed -n '/^pin_k3s_kubeconfig_mode() {/,/^}/p' "$CONFIGURE")
[ -n "$pin_fn" ] || fail "configure nao fixa --write-kubeconfig-mode no k3s.service"
grep -q 'pin_k3s_kubeconfig_mode$' "$CONFIGURE" || fail "configure nao chama pin_k3s_kubeconfig_mode"
pin_tmp=$(mktemp -d)
trap 'rm -rf "$pin_tmp"' EXIT
(
  systemctl() { echo "$*" >> "$pin_tmp/calls"; }
  eval "$pin_fn"
  # Formato real do get.k3s.io: um argumento por linha, entre aspas simples.
  printf '%s\n' '[Service]' 'ExecStart=/usr/local/bin/k3s \' '    server \' \
    "	'--write-kubeconfig-mode' \\" "	'644' \\" "	'--disable=traefik' \\" > "$pin_tmp/installer.service"
  printf '%s\n' 'ExecStart=/usr/local/bin/k3s server --write-kubeconfig-mode=0644 --disable=traefik' > "$pin_tmp/inline.service"
  printf '%s\n' 'ExecStart=/usr/local/bin/k3s server --write-kubeconfig-mode 600' > "$pin_tmp/already.service"
  for f in installer inline already; do
    K3S_UNIT="$pin_tmp/$f.service" pin_k3s_kubeconfig_mode > /dev/null
  done
  K3S_UNIT="$pin_tmp/missing.service" pin_k3s_kubeconfig_mode > /dev/null
) || fail "pin_k3s_kubeconfig_mode falhou nas fixtures"
grep -q "'600' \\\\" "$pin_tmp/installer.service" || fail "pin nao corrige o formato multilinha do instalador"
grep -q -- '--write-kubeconfig-mode=600 ' "$pin_tmp/inline.service" || fail "pin nao corrige a flag inline"
if grep -q '644' "$pin_tmp/installer.service" "$pin_tmp/inline.service"; then fail "pin deixou 644 no ExecStart"; fi
[ "$(grep -c daemon-reload "$pin_tmp/calls")" = 2 ] || fail "pin deve dar daemon-reload so quando alterar a unit"
if grep -q restart "$pin_tmp/calls"; then fail "pin nao deve reiniciar o k3s"; fi
grep -q 'systemctl show -p ExecStart k3s' "$DEPLOY" || fail "baseline nao confere o modo no ExecStart do k3s"

# Baseline: a expressao reprova qualquer modo diferente de 600 no ExecStart.
mode_check=$(sed -n 's/^  local exec_mode_check="\(.*\)"$/\1/p' "$DEPLOY" | sed 's/\\"/"/g; s/\\\$/$/g')
[ -n "$mode_check" ] || fail "deploy nao define exec_mode_check"
for case in "ok:argv[]=/usr/local/bin/k3s server --write-kubeconfig-mode 600 --disable=traefik" \
            "ok:argv[]=/usr/local/bin/k3s server --disable=traefik" \
            "bad:argv[]=/usr/local/bin/k3s server --write-kubeconfig-mode 644 --disable=traefik" \
            "bad:argv[]=/usr/local/bin/k3s server --write-kubeconfig-mode=0644"; do
  want=${case%%:*}; argv=${case#*:}
  if (systemctl() { printf 'ExecStart={ path=/usr/local/bin/k3s ; %s ; }\n' "$argv"; }; eval "$mode_check"); then got=ok; else got=bad; fi
  [ "$got" = "$want" ] || fail "exec_mode_check deu $got para: $argv"
done
grep -q "stat -c '%a'.*/etc/rancher/k3s/k3s.yaml" "$DEPLOY" || fail "modo idempotente nao verifica kubeconfig"
grep -q 'systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer' "$CONFIGURE" || \
  fail "modo idempotente nao religa atualizacoes automaticas"
# Janela de patching (incidente t_97e86149): religar os timers apt-daily com o
# Persistent=true do Ubuntu disparou na hora ~10 meses de patches nos DOIS nos
# ao mesmo tempo e saturou a danebola (1 OCPU, load 37). Teste de comportamento:
# roda as funcoes reais contra um /etc temporario com systemctl de mentira.
patch_tmp=$(mktemp -d)
trap 'rm -rf "$patch_tmp"' EXIT
for role in vm-regulus danebola; do
  etc="$patch_tmp/$role"; log="$patch_tmp/$role.calls"
  (
    # shellcheck disable=SC2329 # chamado pelas funcoes avaliadas abaixo
    systemctl() {
      echo "$*" >> "$log"
      if [ "$1" = show ]; then echo no; fi
      return 0
    }
    eval "$(sed -n '/^configure_patch_window() {/,/^}/p; /^configure_security_updates() {/,/^}/p' "$CONFIGURE")"
    PATCH_ETC_DIR="$etc" HOST_ROLE="$role" configure_security_updates >/dev/null
  ) || fail "configure_security_updates falhou para $role"
  up="$etc/systemd/system/apt-daily-upgrade.timer.d/50-k3s-window.conf"
  dl="$etc/systemd/system/apt-daily.timer.d/50-k3s-window.conf"
  for f in "$up" "$dl"; do
    [ -f "$f" ] || fail "$role sem drop-in $f"
    grep -qx 'Persistent=false' "$f" || fail "$role: $f sem Persistent=false (catch-up imediato)"
    grep -qx 'OnCalendar=' "$f" || fail "$role: $f nao zera o OnCalendar do Ubuntu"
  done
  for svc in apt-daily apt-daily-upgrade; do
    t="$etc/systemd/system/$svc.service.d/50-k3s-throttle.conf"
    grep -qx 'Nice=19' "$t" || fail "$role: $svc sem Nice=19"
    grep -qx 'IOSchedulingClass=idle' "$t" || fail "$role: $svc sem IO idle"
  done
  bl="$etc/apt/apt.conf.d/52k3s-unattended-upgrades"
  for pkg in '"linux-";' '"open-iscsi$";' '"libopeniscsiusr$";' '"multipath-tools$";'; do
    grep -qF "$pkg" "$bl" || fail "$role: blacklist sem $pkg"
  done
  grep -qF 'Unattended-Upgrade::Automatic-Reboot "false";' "$bl" || fail "$role: reboot automatico nao desligado"
  grep -qF 'qr(^iscsid)' "$etc/needrestart/conf.d/50-k3s.conf" || fail "$role: needrestart pode reiniciar o iscsid"
  # daemon-reload ANTES do enable --now: senao o timer sobe com o Persistent=true antigo
  reload=$(grep -n '^daemon-reload' "$log" | head -1 | cut -d: -f1)
  enable=$(grep -n '^enable --now' "$log" | head -1 | cut -d: -f1)
  [ -n "$reload" ] && [ -n "$enable" ] && [ "$reload" -lt "$enable" ] || \
    fail "$role: daemon-reload nao precede o enable --now"
done
[ "$(grep '^OnCalendar=.' "$patch_tmp/vm-regulus/systemd/system/apt-daily-upgrade.timer.d/50-k3s-window.conf")" != \
  "$(grep '^OnCalendar=.' "$patch_tmp/danebola/systemd/system/apt-daily-upgrade.timer.d/50-k3s-window.conf")" ] || \
  fail "regulus e danebola com a mesma janela de upgrade (os dois nos caem juntos)"
grep -q 'apt-daily-upgrade.timer -p Persistent' "$DEPLOY" || \
  fail "verify_host_baseline nao confere Persistent=no do apt-daily-upgrade.timer"

grep -q 'systemctl is-enabled unattended-upgrades.service' "$DEPLOY" || \
  fail "modo idempotente nao verifica unattended-upgrades"
grep -q 'systemctl is-active unattended-upgrades.service' "$DEPLOY" || \
  fail "modo idempotente nao verifica que unattended-upgrades esta ativo"
grep -q 'sudo test -r /etc/rancher/k3s/k3s.yaml' "$DEPLOY" || \
  fail "destroy nao consegue ler kubeconfig root-only"
grep -q 'systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer' "$INSTALL" || \
  fail "bootstrap nao religa atualizacoes automaticas"

# Com o kubeconfig em 600, `kubectl` remoto como usuario comum nao le
# /etc/rancher/k3s/k3s.yaml. Todo kubectl dentro de string enviada por SSH tem
# de ser `sudo k3s kubectl`; kubectl local sempre passa --kubeconfig.
for script in "$DEPLOY" "$GET_KUBECONFIG"; do
  if grep -n -E '"[^"]*\bkubectl\b' "$script" \
      | grep -v 'sudo k3s kubectl' \
      | grep -v -- '--kubeconfig' \
      | grep -v -E '^[0-9]+:[[:space:]]*#'; then
    fail "$script roda kubectl remoto sem sudo (kubeconfig e 600)"
  fi
done

# Mesmo motivo para quem le o arquivo direto por SSH: `cat` como ubuntu de um
# k3s.yaml 600 falha. Vale tambem para o apply do dono pelo Bastion, que nao
# passa pelo get-kubeconfig.sh.
OWNER_APPLY="$ROOT/scripts/oci-owner-apply.sh"
if grep -n -E '"[^"]*\bcat /etc/rancher/k3s/k3s\.yaml' "$DEPLOY" "$GET_KUBECONFIG" "$OWNER_APPLY" \
    | grep -v 'sudo cat /etc/rancher/k3s/k3s\.yaml'; then
  fail "leitura remota do kubeconfig sem sudo (kubeconfig e 600)"
fi

grep -q 'systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer' "$MERCURIO" || \
  fail "mercurio nao religa atualizacoes automaticas"
mer_reload=$(grep -n '^systemctl daemon-reload' "$MERCURIO" | head -1 | cut -d: -f1)
mer_enable=$(grep -n '^systemctl enable --now unattended-upgrades' "$MERCURIO" | head -1 | cut -d: -f1)
[ -n "$mer_reload" ] && [ "$mer_reload" -lt "$mer_enable" ] || \
  fail "mercurio religa os timers sem daemon-reload da janela antes"
[ "$(grep -c "'Persistent=false'" "$MERCURIO")" -ge 2 ] || \
  fail "mercurio religa os timers apt com Persistent=true (catch-up imediato)"
# shellcheck disable=SC2016 # o $unit e literal do script verificado
grep -q -F 'systemctl is-enabled --quiet "$unit"' "$MERCURIO" || \
  fail "mercurio nao verifica is-enabled das atualizacoes automaticas"

# needrestart: os servicos do Hermes nao reiniciam sozinhos no catch-up do apt.
grep -q -F '$nrconf{override_rc}{qr(^hermes-)} = 0;' "$MERCURIO" || \
  fail "mercurio deixa o needrestart reiniciar o Hermes"
mer_nr=$(grep -n '50-mercurio-hermes.conf$' "$MERCURIO" | head -1 | cut -d: -f1)
[ -n "$mer_nr" ] && [ "$mer_nr" -lt "$mer_enable" ] || \
  fail "mercurio religa o unattended-upgrades antes de configurar o needrestart"

# Memoria: zram + earlyoom, depois do sshd (falha do apt nao pode impedir o sshd).
grep -q "'zram-size = ram / 2'" "$MERCURIO" || fail "mercurio sem zram"
grep -q 'swapon --show=NAME --noheadings | grep -qx /dev/zram0' "$MERCURIO" || fail "mercurio nao valida o zram0"
mer_sshd_ok=$(grep -n '^echo "OK: sshd do mercurio' "$MERCURIO" | cut -d: -f1)
mer_mem=$(grep -n '==> memoria' "$MERCURIO" | cut -d: -f1)
[ -n "$mer_mem" ] && [ "$mer_sshd_ok" -lt "$mer_mem" ] || fail "bloco de memoria do mercurio roda antes do sshd"

# earlyoom: a vitima tem de ser o job pesado, nunca o gateway nem o (sd-pam).
eo_line=$(grep 'EARLYOOM_ARGS=' "$MERCURIO")
eo_avoid=$(printf '%s' "$eo_line" | sed -E "s/.*--avoid '([^']*)'.*/\1/; s/\\\\\\\$/\$/")
eo_prefer=$(printf '%s' "$eo_line" | sed -E "s/.*--prefer '([^']*)'.*/\1/; s/\\\\\\\$/\$/")
[ "$eo_avoid" != "$eo_line" ] && [ "$eo_prefer" != "$eo_line" ] || fail "earlyoom sem --avoid ou --prefer"
for name in sshd systemd hermes '(sd-pam)' dbus-daemon; do
  printf '%s\n' "$name" | grep -qE "$eo_avoid" || fail "earlyoom pode matar $name"
done
for name in python3 ffmpeg node uv; do
  printf '%s\n' "$name" | grep -qE "$eo_avoid" && fail "earlyoom nunca mataria $name"
done
printf '%s\n' ffmpeg | grep -qE "$eo_prefer" || fail "earlyoom nao prefere o ffmpeg"
printf '%s\n' hermes | grep -qE "$eo_prefer" && fail "earlyoom prefere o gateway"

echo "PASS: hardening estatico do bootstrap OCI"
