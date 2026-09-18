#!/usr/bin/env bash
# Shared helpers for MI GPU thermal / power / stability tooling.
set -euo pipefail

mi_have() { command -v "$1" >/dev/null 2>&1; }

mi_now_iso() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

mi_now_epoch() { date +%s; }

mi_log() {
  local level="$1"; shift
  printf '[%s] [%s] %s\n' "$(mi_now_iso)" "$level" "$*" >&2
}

mi_die() { mi_log ERROR "$*"; exit 1; }

mi_detect_smi() {
  if mi_have amd-smi; then
    echo amd-smi
  elif mi_have rocm-smi; then
    echo rocm-smi
  else
    echo none
  fi
}

# List drm card indices that look like AMD compute GPUs.
mi_list_card_indices() {
  local card vendor
  for card in /sys/class/drm/card[0-9]*; do
    [[ -e "$card/device/vendor" ]] || continue
    vendor=$(cat "$card/device/vendor" 2>/dev/null || true)
    # AMD PCI vendor 0x1002
    if [[ "$vendor" == "0x1002" ]]; then
      basename "$card" | sed 's/card//'
    fi
  done
}

mi_sysfs_hwmon_dir() {
  local card="$1"
  local d
  for d in /sys/class/drm/card"${card}"/device/hwmon/hwmon*; do
    [[ -d "$d" ]] && echo "$d" && return 0
  done
  return 1
}

mi_read_file() {
  local f="$1"
  if [[ -r "$f" ]]; then
    tr -d '\n' < "$f" || true
  fi
}

# Best-effort snapshot of one GPU via sysfs (works even if SMI is missing).
mi_sysfs_snapshot() {
  local card="$1"
  local base="/sys/class/drm/card${card}/device"
  local hwmon
  hwmon=$(mi_sysfs_hwmon_dir "$card" || true)

  local util mem_util power_uw power_cap_uw
  util=$(mi_read_file "$base/gpu_busy_percent")
  mem_util=$(mi_read_file "$base/mem_busy_percent")
  power_uw=$(mi_read_file "${hwmon:-/dev/null}/power1_average")
  power_cap_uw=$(mi_read_file "${hwmon:-/dev/null}/power1_cap")

  local temp_edge temp_junction temp_mem temp_hbm
  temp_edge=""; temp_junction=""; temp_mem=""; temp_hbm=""
  if [[ -n "${hwmon:-}" ]]; then
    local label f idx
    for f in "$hwmon"/temp*_label; do
      [[ -e "$f" ]] || continue
      label=$(mi_read_file "$f")
      idx=$(basename "$f" | sed -E 's/temp([0-9]+)_label/\1/')
      local val
      val=$(mi_read_file "$hwmon/temp${idx}_input")
      case "$label" in
        edge) temp_edge="$val" ;;
        junction|hotspot) temp_junction="$val" ;;
        mem|memory) temp_mem="$val" ;;
        HBM*|hbm*) temp_hbm="$val" ;;
      esac
    done
  fi

  local sclk mclk
  sclk=$(mi_read_file "$base/pp_dpm_sclk" | awk -F: '/\*/{gsub(/Mhz|\*/,"",$2); print $2; exit}')
  mclk=$(mi_read_file "$base/pp_dpm_mclk" | awk -F: '/\*/{gsub(/Mhz|\*/,"",$2); print $2; exit}')

  local ecc_ue ecc_ce
  ecc_ue=$(mi_read_file "$base/ras/ue")
  ecc_ce=$(mi_read_file "$base/ras/ce")
  [[ -z "$ecc_ue" ]] && ecc_ue=$(mi_read_file "$base/ras/gfx_err_count" | awk '/uncorrectable|ue/{print $NF; exit}')
  [[ -z "$ecc_ce" ]] && ecc_ce=$(mi_read_file "$base/ras/gfx_err_count" | awk '/correctable|ce/{print $NF; exit}')

  printf 'card=%s util=%s mem_util=%s power_uw=%s power_cap_uw=%s temp_edge_mC=%s temp_junction_mC=%s temp_mem_mC=%s temp_hbm_mC=%s sclk_mhz=%s mclk_mhz=%s ecc_ue=%s ecc_ce=%s\n' \
    "$card" "${util:-}" "${mem_util:-}" "${power_uw:-}" "${power_cap_uw:-}" \
    "${temp_edge:-}" "${temp_junction:-}" "${temp_mem:-}" "${temp_hbm:-}" \
    "${sclk:-}" "${mclk:-}" "${ecc_ue:-}" "${ecc_ce:-}"
}

mi_collect_smi_text() {
  local out="$1"
  {
    echo "===== $(mi_now_iso) ====="
    if mi_have amd-smi; then
      echo "--- amd-smi version ---"
      amd-smi version 2>/dev/null || true
      echo "--- amd-smi list ---"
      amd-smi list 2>/dev/null || true
      echo "--- amd-smi metric ---"
      amd-smi metric 2>/dev/null || true
      echo "--- amd-smi metric --throttle ---"
      amd-smi metric --throttle 2>/dev/null || amd-smi metric -t 2>/dev/null || true
      echo "--- amd-smi static --limit ---"
      amd-smi static --limit 2>/dev/null || true
      echo "--- amd-smi ras ---"
      amd-smi ras 2>/dev/null || true
      echo "--- amd-smi monitor (one shot) ---"
      amd-smi monitor 2>/dev/null || true
    fi
    if mi_have rocm-smi; then
      echo "--- rocm-smi -a ---"
      rocm-smi -a 2>/dev/null || true
      echo "--- rocm-smi --showrasinfo ---"
      rocm-smi --showrasinfo 2>/dev/null || true
      echo "--- rocm-smi --showmaxpower --showoverdrive --showperflevel ---"
      rocm-smi --showmaxpower --showoverdrive --showperflevel 2>/dev/null || true
    fi
    echo "--- dmesg gpu/ras (last 80 matching lines) ---"
    dmesg -T 2>/dev/null | grep -iE 'amdgpu|rasinfo|xgmi|ecc|gpu reset|page retir|thermal|throttl' | tail -n 80 || true
  } >> "$out"
}

mi_csv_header() {
  echo "timestamp_utc,epoch_s,phase,device,gpu_util_pct,mem_util_pct,power_w,power_cap_w,temp_edge_c,temp_junction_c,temp_mem_c,sclk_mhz,mclk_mhz,ecc_ce,ecc_ue,notes"
}

# Convert millidegC / microwatt sysfs values into engineering units.
mi_to_c() {
  local v="${1:-}"
  if [[ -z "$v" ]]; then echo ""; return; fi
  awk -v x="$v" 'BEGIN{ if (x+0>=200) printf "%.1f", x/1000; else printf "%.1f", x }'
}

mi_to_w() {
  local v="${1:-}"
  if [[ -z "$v" ]]; then echo ""; return; fi
  awk -v x="$v" 'BEGIN{ if (x+0>=10000) printf "%.1f", x/1000000; else printf "%.1f", x }'
}

mi_parse_kv() {
  local blob="$1" key="$2"
  echo "$blob" | tr ' ' '\n' | awk -F= -v k="$key" '$1==k{print $2}'
}

mi_csv_row_from_sysfs() {
  local phase="$1" card="$2" notes="${3:-}"
  local snap
  snap=$(mi_sysfs_snapshot "$card")
  local util mem_util power_uw power_cap_uw te tj tm sclk mclk ue ce
  util=$(mi_parse_kv "$snap" util)
  mem_util=$(mi_parse_kv "$snap" mem_util)
  power_uw=$(mi_parse_kv "$snap" power_uw)
  power_cap_uw=$(mi_parse_kv "$snap" power_cap_uw)
  te=$(mi_parse_kv "$snap" temp_edge_mC)
  tj=$(mi_parse_kv "$snap" temp_junction_mC)
  tm=$(mi_parse_kv "$snap" temp_mem_mC)
  sclk=$(mi_parse_kv "$snap" sclk_mhz)
  mclk=$(mi_parse_kv "$snap" mclk_mhz)
  ue=$(mi_parse_kv "$snap" ecc_ue)
  ce=$(mi_parse_kv "$snap" ecc_ce)
  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$(mi_now_iso)" "$(mi_now_epoch)" "$phase" "card${card}" \
    "${util}" "${mem_util}" "$(mi_to_w "$power_uw")" "$(mi_to_w "$power_cap_uw")" \
    "$(mi_to_c "$te")" "$(mi_to_c "$tj")" "$(mi_to_c "$tm")" \
    "${sclk}" "${mclk}" "${ce}" "${ue}" "${notes}"
}

mi_capture_baseline_limits() {
  local out="$1"
  {
    echo "# Limits captured at $(mi_now_iso)"
    if mi_have amd-smi; then
      amd-smi static --limit 2>/dev/null || true
      amd-smi static 2>/dev/null || true
    fi
    if mi_have rocm-smi; then
      rocm-smi --showmaxpower --showoverdrive --showclkvolt 2>/dev/null || true
    fi
    local c hwmon
    for c in $(mi_list_card_indices); do
      echo "## card$c sysfs"
      hwmon=$(mi_sysfs_hwmon_dir "$c" || true)
      [[ -n "$hwmon" ]] || continue
      echo "power1_cap=$(mi_read_file "$hwmon/power1_cap")"
      echo "power1_cap_max=$(mi_read_file "$hwmon/power1_cap_max")"
      echo "power1_cap_min=$(mi_read_file "$hwmon/power1_cap_min")"
      echo "temp1_crit=$(mi_read_file "$hwmon/temp1_crit")"
    done
  } > "$out"
}
