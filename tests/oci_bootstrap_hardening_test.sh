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
grep -q 'StrictHostKeyChecking=yes' "$MERCURIO" || fail "teste local do mercurio nao fixa host key"

if grep -R -n -F "K3S_TOKEN='" "$OCI"; then
  fail "token K3s ainda aparece em linha de comando"
fi
grep -q 'sudo cat /var/lib/rancher/k3s/server/node-token.*|.*ssh' "$DEPLOY" || \
  fail "token nao segue diretamente por stdin entre os hosts"
grep -q 'mktemp.*k3s-token' "$DEPLOY" || fail "token remoto nao usa arquivo temporario"
grep -q 'chmod 600.*token' "$DEPLOY" || fail "arquivo temporario do token nao e 0600"

for script in "$DEPLOY" "$INSTALL"; do
  grep -q 'raw.githubusercontent.com/k3s-io/k3s/v1.36.4+k3s1/install.sh' "$script" || \
    fail "$script nao fixa o instalador na versao do K3s"
  grep -q '46177d4c99440b4c0311b67233823a8e8a2fc09693f6c89af1a7161e152fbfad' "$script" || \
    fail "$script nao fixa o sha256 do instalador"
  grep -q 'sha256sum -c' "$script" || fail "$script nao verifica o sha256"
done
if grep -R -n -E 'curl[^|]*get\.k3s\.io[^|]*\|' "$K3S"; then
  fail "instalacao ainda executa get.k3s.io por pipe"
fi

grep -q -- '--write-kubeconfig-mode 600' "$INSTALL" || fail "instalador nao gera kubeconfig 600"
grep -q 'chmod 600 /etc/rancher/k3s/k3s.yaml' "$CONFIGURE" || fail "modo idempotente nao corrige kubeconfig"
grep -q "stat -c '%a'.*/etc/rancher/k3s/k3s.yaml" "$DEPLOY" || fail "modo idempotente nao verifica kubeconfig"
grep -q 'systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer' "$CONFIGURE" || \
  fail "modo idempotente nao religa atualizacoes automaticas"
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

grep -q 'systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer' "$MERCURIO" || \
  fail "mercurio nao religa atualizacoes automaticas"
# shellcheck disable=SC2016 # o $unit e literal do script verificado
grep -q -F 'systemctl is-enabled --quiet "$unit"' "$MERCURIO" || \
  fail "mercurio nao verifica is-enabled das atualizacoes automaticas"

echo "PASS: hardening estatico do bootstrap OCI"
