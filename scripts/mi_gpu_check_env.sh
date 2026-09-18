#!/usr/bin/env bash
# One-shot environment / telemetry check before a stability run.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=mi_gpu_common.sh
source "${ROOT}/scripts/mi_gpu_common.sh"

echo "time: $(mi_now_iso)"
echo "smi: $(mi_detect_smi)"
echo "hipcc: $(command -v hipcc || echo missing)"
echo "rvs: $(command -v rvs || echo missing)"
echo "python3: $(command -v python3 || echo missing)"
echo "cards: $(mi_list_card_indices | tr '\n' ' ')"
echo
if mi_have rocminfo; then
  rocminfo | grep -E 'Marketing Name|Device Type|Compute Unit|SIMD|Memory Size|Max Clock' | head -n 80 || true
fi
echo
for c in $(mi_list_card_indices); do
  echo "---- card$c ----"
  mi_sysfs_snapshot "$c"
done
echo
if mi_have amd-smi; then
  amd-smi version || true
  amd-smi list || true
  amd-smi static --limit || true
  amd-smi metric || true
  amd-smi ras || true
elif mi_have rocm-smi; then
  rocm-smi --version || true
  rocm-smi -i || true
  rocm-smi --showmaxpower --showtemp --showpower --showclocks --showuse --showoverdrive --showperflevel || true
  rocm-smi --showrasinfo || true
fi
