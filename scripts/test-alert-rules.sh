#!/usr/bin/env bash
# Valida e testa as regras de alerta do k3s OCI com o vmalert real.
#
#   1. vmalert -dryRun: sintaxe MetricsQL e templates de cada regra;
#   2. vmalert-tool unittest: series sinteticas provam que o alerta dispara
#      (e que nao dispara antes da janela) — tests/alerting/*.test.yaml.
#
# Baixa o vmutils da mesma versao do chart para um diretorio temporario; nao
# instala nada no sistema. Uso: bash scripts/test-alert-rules.sh
set -euo pipefail

VM_VERSION="${VM_VERSION:-v1.150.0}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RULE="$ROOT/oci/tenancy/regulus/us_ashburn_1/applications/k3s/argocd/manifests/monitoring/vmrule-cluster-health.yaml"

case "$(uname -m)" in
  x86_64) ARCH=amd64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) echo "arquitetura nao suportada: $(uname -m)" >&2; exit 1 ;;
esac
OS="$(uname -s | tr '[:upper:]' '[:lower:]')"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

curl -sSfL -o "$WORK/vmutils.tgz" \
  "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/${VM_VERSION}/vmutils-${OS}-${ARCH}-${VM_VERSION}.tar.gz"
tar -xzf "$WORK/vmutils.tgz" -C "$WORK" vmalert-prod vmalert-tool-prod

# VMRule -> arquivo de regras do vmalert: o conteudo de .spec, sem o recuo.
sed -n '/^spec:/,$p' "$RULE" | tail -n +2 | sed 's/^  //' > "$WORK/rules.yaml"

echo "==> vmalert -dryRun"
"$WORK/vmalert-prod" -rule="$WORK/rules.yaml" -dryRun -loggerLevel=ERROR

echo "==> vmalert-tool unittest"
for t in "$ROOT"/tests/alerting/*.test.yaml; do
  cp "$t" "$WORK/"
  (cd "$WORK" && ./vmalert-tool-prod unittest -disableAlertgroupLabel --files "$(basename "$t")")
done
echo "OK: regras validas e testes de disparo passaram"
