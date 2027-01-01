#!/usr/bin/env bash
# Instala (ou remove) o runner de capacidade da Regulus como servico de usuario
# do hermes no Mercurio. Sem sudo, sem privilegio novo: mesmo padrao do
# mercurio-backup (systemd --user ja persistente nesse host).
#
#   bash scripts/regulus-capacity/install.sh            # instala/atualiza e (re)inicia
#   bash scripts/regulus-capacity/install.sh uninstall  # para e remove a unit (dados ficam)
#
# Rollback = `uninstall` ou reverter o PR e reinstalar. Parar o runner nao
# muda nada na Regulus: ele so le.
set -euo pipefail
SRC=$(cd "$(dirname "$0")" && pwd)
LIB="$HOME/.local/lib/regulus-capacity"
UNIT_DIR="$HOME/.config/systemd/user"
UNIT=regulus-capacity-runner.service

if [ "${1:-install}" = uninstall ]; then
  systemctl --user disable --now "$UNIT" 2>/dev/null || true
  rm -f "$UNIT_DIR/$UNIT"
  systemctl --user daemon-reload
  echo "removido; dados preservados em ~/.local/state/regulus-capacity"
  exit 0
fi

command -v with-op-token >/dev/null || { echo "ERROR: with-op-token ausente no PATH" >&2; exit 1; }
[ -r "$HOME/.kube/k3s-oci.yaml" ] || { echo "ERROR: kubeconfig ~/.kube/k3s-oci.yaml ausente" >&2; exit 1; }
install -d -m 700 "$LIB" "$HOME/.local/state/regulus-capacity"
install -m 755 "$SRC/runner.py" "$LIB/runner.py"
install -m 644 "$SRC/collect.sh" "$LIB/collect.sh"
install -d -m 755 "$UNIT_DIR"
cat > "$UNIT_DIR/$UNIT" <<'UNIT'
# Instalado por infra-iac scripts/regulus-capacity/install.sh (t_c0b5a66b).
[Unit]
Description=Runner de capacidade da Regulus fora da API do K3s (30s/60s, somente leitura)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
Environment=PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin
Environment=PYTHONDONTWRITEBYTECODE=1
RuntimeDirectory=regulus-capacity
RuntimeDirectoryMode=0700
ExecStart=/usr/bin/python3 -I %h/.local/lib/regulus-capacity/runner.py run
Restart=always
RestartSec=20
Nice=10
CPUQuota=25%
MemoryMax=192M
UMask=0077

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable "$UNIT" >/dev/null
systemctl --user restart "$UNIT"
sleep 5
systemctl --user is-active "$UNIT"
echo "instalado: $UNIT (NDJSON em ~/.local/state/regulus-capacity)"
