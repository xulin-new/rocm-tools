#!/usr/bin/env bash
# Poll MI GPU telemetry into CSV + periodic SMI dumps.
# Usage: mi_gpu_monitor.sh --out DIR --phase NAME --interval SEC --duration SEC
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=mi_gpu_common.sh
source "${ROOT}/scripts/mi_gpu_common.sh"

OUT=""
PHASE="manual"
INTERVAL=2
DURATION=0
SMI_EVERY=30

usage() {
  cat <<EOF
Usage: $0 --out DIR [--phase NAME] [--interval SEC] [--duration SEC] [--smi-every SEC]

Collects GPU util/power/temp/clocks/ECC into metrics.csv and dumps SMI/RAS
snapshots into smi.log. Runs until SIGINT/SIGTERM, or --duration seconds.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --phase) PHASE="$2"; shift 2 ;;
    --interval) INTERVAL="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --smi-every) SMI_EVERY="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) mi_die "unknown arg: $1" ;;
  esac
done

[[ -n "$OUT" ]] || mi_die "--out is required"
mkdir -p "$OUT"
CSV="$OUT/metrics.csv"
SMI_LOG="$OUT/smi.log"
PIDFILE="$OUT/monitor.pid"

if [[ ! -s "$CSV" ]]; then
  mi_csv_header > "$CSV"
fi
echo "$$" > "$PIDFILE"

cards=()
while IFS= read -r c; do
  [[ -n "$c" ]] && cards+=("$c")
done < <(mi_list_card_indices)

if [[ ${#cards[@]} -eq 0 ]]; then
  mi_log WARN "no AMD drm cards in sysfs; still dumping SMI if available"
fi

start=$(mi_now_epoch)
last_smi=0
mi_log INFO "monitor start phase=$PHASE interval=${INTERVAL}s duration=${DURATION}s cards=${cards[*]:-none} smi=$(mi_detect_smi)"

cleanup() {
  rm -f "$PIDFILE"
  mi_log INFO "monitor stop phase=$PHASE"
}
trap cleanup EXIT
trap 'exit 0' INT TERM

while true; do
  now=$(mi_now_epoch)
  if [[ "$DURATION" -gt 0 ]] && (( now - start >= DURATION )); then
    break
  fi
  if [[ ${#cards[@]} -gt 0 ]]; then
    for c in "${cards[@]}"; do
      mi_csv_row_from_sysfs "$PHASE" "$c" >> "$CSV" || true
    done
  else
    printf '%s,%s,%s,%s,,,,,,,,,,,%s\n' \
      "$(mi_now_iso)" "$now" "$PHASE" "none" "no_amd_card" >> "$CSV"
  fi
  if (( now - last_smi >= SMI_EVERY )); then
    mi_collect_smi_text "$SMI_LOG" || true
    last_smi=$now
  fi
  sleep "$INTERVAL"
done
