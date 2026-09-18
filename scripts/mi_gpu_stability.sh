#!/usr/bin/env bash
# MI GPU idle / stepped-load / soak stability runner.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=mi_gpu_common.sh
source "${ROOT}/scripts/mi_gpu_common.sh"

PROFILE="standard"   # smoke | standard | qualify
OUT=""
DEVICES="all"        # all | 0,1,2
INTERVAL=2
BUILD_LOAD=1
EXTRA_LOAD_ARGS=""

usage() {
  cat <<EOF
Usage: $0 --out DIR [--profile dev|smoke|standard|qualify] [--devices all|0,1] [--interval SEC]

Profiles (per-phase seconds):
  dev       idle=12  load50/80/100=12   soak=12      (script self-check)
  smoke     idle=60  load50/80/100=120  soak=300     (~13 min)
  standard  idle=900 load50/80=1800 load100=1800 soak=14400  (~6.5 h)
  qualify   idle=1800 load50/80=3600 load100=3600 soak=43200 (~16.5 h)

Phases: idle -> load50 -> load80 -> load100 -> soak@100% -> idle_post
Artifacts: metrics.csv, smi.log, limits.txt, dmesg_*.log, report.txt, report.json
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --profile) PROFILE="$2"; shift 2 ;;
    --devices) DEVICES="$2"; shift 2 ;;
    --interval) INTERVAL="$2"; shift 2 ;;
    --no-build) BUILD_LOAD=0; shift ;;
    --extra-load-args) EXTRA_LOAD_ARGS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) mi_die "unknown arg: $1" ;;
  esac
done

[[ -n "$OUT" ]] || mi_die "--out is required"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

case "$PROFILE" in
  dev)      IDLE=12;   L50=12;   L80=12;   L100=12;   SOAK=12; INTERVAL=1 ;;
  smoke)    IDLE=60;   L50=120;  L80=120;  L100=120;  SOAK=300 ;;
  standard) IDLE=900;  L50=1800; L80=1800; L100=1800; SOAK=14400 ;;
  qualify)  IDLE=1800; L50=3600; L80=3600; L100=3600; SOAK=43200 ;;
  *) mi_die "unknown profile $PROFILE" ;;
esac

BIN="${ROOT}/scripts/mi_gpu_load"
SRC="${ROOT}/scripts/mi_gpu_load.cpp"

if [[ "$BUILD_LOAD" -eq 1 ]]; then
  if mi_have hipcc; then
    mi_log INFO "building $BIN"
    hipcc -O3 -std=c++17 -o "$BIN" "$SRC"
  else
    mi_log WARN "hipcc not found; load phases will use RVS if available, else skip compute load"
  fi
fi

list_devices() {
  if [[ "$DEVICES" == "all" ]]; then
    if [[ -x "$BIN" ]]; then
      # HIP device indices 0..N-1 via hipcc binary is unknown here; use sysfs order.
      local i=0
      local c
      for c in $(mi_list_card_indices); do
        echo "$i"
        i=$((i + 1))
      done
    else
      mi_list_card_indices
    fi
  else
    echo "$DEVICES" | tr ',' '\n'
  fi
}

start_monitor() {
  local phase="$1"
  "${ROOT}/scripts/mi_gpu_monitor.sh" \
    --out "$OUT" --phase "$phase" --interval "$INTERVAL" --duration 0 \
    --smi-every 30 &
  echo $! > "$OUT/monitor.pid"
  sleep 1
}

stop_monitor() {
  if [[ -f "$OUT/monitor.pid" ]]; then
    local pid
    pid=$(cat "$OUT/monitor.pid" || true)
    if [[ -n "${pid:-}" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
    rm -f "$OUT/monitor.pid"
  fi
}

dump_dmesg() {
  local tag="$1"
  dmesg -T > "$OUT/dmesg_${tag}.log" 2>/dev/null || true
  if mi_have journalctl; then
    journalctl -k -b --no-pager 2>/dev/null | grep -iE 'amdgpu|ras|xgmi|ecc|gpu reset' \
      > "$OUT/journal_${tag}.log" || true
  fi
}

run_load() {
  local util="$1"
  local dur="$2"
  local pids=()
  local d
  if [[ -x "$BIN" ]]; then
    while IFS= read -r d; do
      [[ -z "$d" ]] && continue
      mi_log INFO "start HIP load util=$util device=$d duration=${dur}s"
      "$BIN" --device "$d" --util "$util" --duration "$dur" $EXTRA_LOAD_ARGS \
        > "$OUT/load_dev${d}_u${util}.log" 2>&1 &
      pids+=($!)
    done < <(list_devices)
  elif mi_have rvs; then
    local yaml="${ROOT}/rvs/gst_${util}.conf"
    if [[ -f "$yaml" ]]; then
      mi_log INFO "start RVS $yaml duration hint=${dur}s"
      # RVS duration is in the conf; smoke profiles may finish earlier.
      rvs -c "$yaml" > "$OUT/rvs_u${util}.log" 2>&1 &
      pids+=($!)
      sleep "$dur" || true
      for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
      return 0
    fi
  else
    mi_log WARN "no HIP load binary and no rvs; sleeping ${dur}s for phase util=$util"
    sleep "$dur"
    return 0
  fi
  local rc=0
  if [[ ${#pids[@]} -eq 0 ]]; then
    mi_log WARN "no load workers started; sleeping ${dur}s"
    sleep "$dur"
    return 0
  fi
  for p in "${pids[@]}"; do
    if ! wait "$p"; then rc=1; fi
  done
  return "$rc"
}

trap 'stop_monitor' EXIT INT TERM

mi_log INFO "run dir=$OUT profile=$PROFILE smi=$(mi_detect_smi)"
mi_capture_baseline_limits "$OUT/limits.txt"
dump_dmesg start
echo "profile=$PROFILE started=$(mi_now_iso)" > "$OUT/run.txt"

run_phase() {
  local name="$1" dur="$2" util="$3"
  mi_log INFO "phase=$name duration=${dur}s util=$util"
  start_monitor "$name"
  if [[ "$util" -eq 0 ]]; then
    sleep "$dur"
  else
    run_load "$util" "$dur" || mi_log WARN "load process exited non-zero in $name"
  fi
  stop_monitor
  dump_dmesg "$name"
}

run_phase idle "$IDLE" 0
run_phase load50 "$L50" 50
run_phase load80 "$L80" 80
run_phase load100 "$L100" 100
run_phase soak "$SOAK" 100
run_phase idle_post "$IDLE" 0

python3 "${ROOT}/scripts/mi_gpu_analyze.py" \
  --csv "$OUT/metrics.csv" \
  --thresholds "${ROOT}/configs/thresholds.json" \
  --json-out "$OUT/report.json" \
  --text-out "$OUT/report.txt" || true

mi_log INFO "done. report: $OUT/report.txt"
cat "$OUT/report.txt" || true
