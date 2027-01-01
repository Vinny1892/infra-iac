#!/usr/bin/env bash
# Testes offline do runner de capacidade e do controlador zram da Regulus (t_c0b5a66b).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
bash -n scripts/regulus-capacity/collect.sh scripts/regulus-capacity/install.sh
python3 -B -m unittest discover -s tests/regulus_capacity -p 'test_*.py' -v
