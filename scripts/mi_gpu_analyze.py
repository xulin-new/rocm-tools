#!/usr/bin/env python3
"""Analyze MI GPU stability CSV logs and emit a pass/fail report.

Expected columns (from mi_gpu_monitor.sh):
  timestamp_utc,epoch_s,phase,device,gpu_util_pct,mem_util_pct,power_w,
  power_cap_w,temp_edge_c,temp_junction_c,temp_mem_c,sclk_mhz,mclk_mhz,
  ecc_ce,ecc_ue,notes
"""
from __future__ import annotations

import argparse
import csv
import json
import math
import os
import statistics
import sys
from collections import defaultdict
from typing import Any


DEFAULT_THRESHOLDS = {
    "temp_junction_warn_c": 95.0,
    "temp_junction_fail_c": 100.0,
    "temp_edge_fail_c": 90.0,
    "temp_mem_fail_c": 95.0,
    "power_over_cap_pct": 5.0,
    "ecc_ue_fail": 0,
    "ecc_ce_warn_per_hour": 10,
    "ecc_ce_fail_per_hour": 100,
    "ecc_ce_rate_min_hours": 0.25,
    "util_abs_tol_pct": 15.0,
    "unexpected_throttle_sclk_drop_pct": 20.0,
    "min_samples_per_phase": 5,
}


def fnum(v: str) -> float | None:
    if v is None:
        return None
    s = str(v).strip()
    if s == "":
        return None
    try:
        return float(s)
    except ValueError:
        return None


def stats(vals: list[float]) -> dict[str, float]:
    if not vals:
        return {}
    return {
        "n": len(vals),
        "min": min(vals),
        "max": max(vals),
        "avg": statistics.fmean(vals),
        "p95": sorted(vals)[max(0, math.ceil(0.95 * len(vals)) - 1)],
    }


def load_csv(path: str) -> list[dict[str, Any]]:
    rows = []
    with open(path, newline="") as f:
        for row in csv.DictReader(f):
            rows.append(row)
    return rows


def duration_hours(rows: list[dict[str, Any]]) -> float:
    epochs = [fnum(r.get("epoch_s", "")) for r in rows]
    epochs = [e for e in epochs if e is not None]
    if len(epochs) < 2:
        return 0.0
    return max(0.0, (max(epochs) - min(epochs)) / 3600.0)


def analyze_phase(
    name: str, rows: list[dict[str, Any]], th: dict[str, Any]
) -> dict[str, Any]:
    findings: list[dict[str, Any]] = []
    cols = [
        "gpu_util_pct",
        "power_w",
        "power_cap_w",
        "temp_edge_c",
        "temp_junction_c",
        "temp_mem_c",
        "sclk_mhz",
        "mclk_mhz",
        "ecc_ce",
        "ecc_ue",
    ]
    series = {c: [] for c in cols}
    for r in rows:
        for c in cols:
            v = fnum(r.get(c, ""))
            if v is not None:
                series[c].append(v)

    summary = {c: stats(series[c]) for c in cols}

    n = len(rows)
    if n < th["min_samples_per_phase"]:
        findings.append(
            {
                "severity": "FAIL",
                "code": "insufficient_samples",
                "msg": f"phase {name}: only {n} samples (min {th['min_samples_per_phase']})",
            }
        )

    tj = summary["temp_junction_c"]
    if tj.get("max", 0) >= th["temp_junction_fail_c"]:
        findings.append(
            {
                "severity": "FAIL",
                "code": "temp_junction",
                "msg": f"junction max {tj['max']:.1f}C >= fail {th['temp_junction_fail_c']}C",
            }
        )
    elif tj.get("max", 0) >= th["temp_junction_warn_c"]:
        findings.append(
            {
                "severity": "WARN",
                "code": "temp_junction",
                "msg": f"junction max {tj['max']:.1f}C >= warn {th['temp_junction_warn_c']}C",
            }
        )

    te = summary["temp_edge_c"]
    if te.get("max", 0) >= th["temp_edge_fail_c"]:
        findings.append(
            {
                "severity": "FAIL",
                "code": "temp_edge",
                "msg": f"edge max {te['max']:.1f}C >= fail {th['temp_edge_fail_c']}C",
            }
        )

    tm = summary["temp_mem_c"]
    if tm.get("max", 0) >= th["temp_mem_fail_c"]:
        findings.append(
            {
                "severity": "FAIL",
                "code": "temp_mem",
                "msg": f"mem max {tm['max']:.1f}C >= fail {th['temp_mem_fail_c']}C",
            }
        )

    pw = series["power_w"]
    cap = series["power_cap_w"]
    if pw and cap:
        over = 0
        for p, c in zip(pw, cap):
            if c > 0 and p > c * (1.0 + th["power_over_cap_pct"] / 100.0):
                over += 1
        if over:
            findings.append(
                {
                    "severity": "FAIL",
                    "code": "power_over_cap",
                    "msg": f"{over} samples exceeded power cap by >{th['power_over_cap_pct']}%",
                }
            )

    ue = series["ecc_ue"]
    if ue and max(ue) - min(ue) > th["ecc_ue_fail"]:
        findings.append(
            {
                "severity": "FAIL",
                "code": "ecc_ue",
                "msg": f"uncorrectable ECC increased by {max(ue) - min(ue)}",
            }
        )

    hours = duration_hours(rows)
    ce = series["ecc_ce"]
    if ce:
        delta = max(ce) - min(ce)
        min_h = float(th.get("ecc_ce_rate_min_hours", 0.25))
        if hours >= min_h:
            rate = delta / hours
            if rate >= th["ecc_ce_fail_per_hour"]:
                findings.append(
                    {
                        "severity": "FAIL",
                        "code": "ecc_ce_rate",
                        "msg": f"CE rate {rate:.1f}/h (delta={delta}, {hours:.2f}h)",
                    }
                )
            elif rate >= th["ecc_ce_warn_per_hour"]:
                findings.append(
                    {
                        "severity": "WARN",
                        "code": "ecc_ce_rate",
                        "msg": f"CE rate {rate:.1f}/h (delta={delta}, {hours:.2f}h)",
                    }
                )
        elif delta >= th["ecc_ce_fail_per_hour"]:
            findings.append(
                {
                    "severity": "FAIL",
                    "code": "ecc_ce_burst",
                    "msg": f"CE jumped {delta} in {hours:.4f}h (short window)",
                }
            )

    # Load targeting: phase names like load50 / load80 / load100 / idle
    target = None
    if name.startswith("load"):
        try:
            target = float(name[4:])
        except ValueError:
            target = None
    if name in ("idle", "idle_post"):
        target = 0.0
    util = summary["gpu_util_pct"]
    if target is not None and util:
        avg = util["avg"]
        if abs(avg - target) > th["util_abs_tol_pct"]:
            sev = "WARN" if name.startswith("load") else "WARN"
            findings.append(
                {
                    "severity": sev,
                    "code": "util_miss",
                    "msg": f"avg util {avg:.1f}% vs target {target:.0f}% (tol {th['util_abs_tol_pct']}%)",
                }
            )

    # Unexpected throttle: sclk dropped a lot while power and temp are well
    # below walls (not idle).
    sclk = series["sclk_mhz"]
    if (name.startswith("load") or name == "soak") and sclk and pw and cap and tj:
        smax = max(sclk)
        smin = min(sclk)
        if smax > 0 and (smax - smin) / smax * 100.0 >= th["unexpected_throttle_sclk_drop_pct"]:
            near_power = any(
                c > 0 and p >= 0.95 * c for p, c in zip(pw, cap)
            )
            near_temp = max(series["temp_junction_c"] or [0]) >= th["temp_junction_warn_c"] - 5
            if not near_power and not near_temp:
                findings.append(
                    {
                        "severity": "WARN",
                        "code": "unexpected_sclk_drop",
                        "msg": (
                            f"sclk {smin:.0f}-{smax:.0f} MHz dropped "
                            f">{th['unexpected_throttle_sclk_drop_pct']}% without power/temp wall"
                        ),
                    }
                )
            else:
                findings.append(
                    {
                        "severity": "INFO",
                        "code": "expected_wall",
                        "msg": (
                            f"sclk dropped to {smin:.0f} MHz with "
                            f"{'power wall' if near_power else ''}"
                            f"{' temp wall' if near_temp else ''}"
                        ).strip(),
                    }
                )

    worst = "PASS"
    for f in findings:
        if f["severity"] == "FAIL":
            worst = "FAIL"
        elif f["severity"] == "WARN" and worst == "PASS":
            worst = "WARN"

    return {
        "phase": name,
        "samples": n,
        "hours": round(hours, 4),
        "metrics": summary,
        "result": worst,
        "findings": findings,
    }


def analyze(rows: list[dict[str, Any]], th: dict[str, Any]) -> dict[str, Any]:
    by_phase: dict[str, list] = defaultdict(list)
    for r in rows:
        by_phase[r.get("phase") or "unknown"].append(r)
    phases = [analyze_phase(k, v, th) for k, v in sorted(by_phase.items())]
    overall = "PASS"
    for p in phases:
        if p["result"] == "FAIL":
            overall = "FAIL"
        elif p["result"] == "WARN" and overall == "PASS":
            overall = "WARN"

    # Whole-run CE rate (idle+load+soak) once the log is long enough.
    all_ce = [fnum(r.get("ecc_ce", "")) for r in rows]
    all_ce = [v for v in all_ce if v is not None]
    hours_all = duration_hours(rows)
    overall_findings: list[dict[str, Any]] = []
    if all_ce and hours_all >= float(th.get("ecc_ce_rate_min_hours", 0.25)):
        delta = max(all_ce) - min(all_ce)
        rate = delta / hours_all
        if rate >= th["ecc_ce_fail_per_hour"]:
            overall_findings.append(
                {
                    "severity": "FAIL",
                    "code": "ecc_ce_rate_run",
                    "msg": f"run CE rate {rate:.1f}/h (delta={delta}, {hours_all:.2f}h)",
                }
            )
            overall = "FAIL"
        elif rate >= th["ecc_ce_warn_per_hour"]:
            overall_findings.append(
                {
                    "severity": "WARN",
                    "code": "ecc_ce_rate_run",
                    "msg": f"run CE rate {rate:.1f}/h (delta={delta}, {hours_all:.2f}h)",
                }
            )
            if overall == "PASS":
                overall = "WARN"

    return {
        "overall": overall,
        "thresholds": th,
        "phases": phases,
        "run_findings": overall_findings,
        "total_samples": len(rows),
        "run_hours": round(hours_all, 4),
    }


def render_text(report: dict[str, Any]) -> str:
    lines = [
        f"OVERALL: {report['overall']}",
        f"samples: {report['total_samples']}",
        f"run_hours: {report.get('run_hours', 0)}",
        "",
    ]
    for f in report.get("run_findings") or []:
        lines.append(f"[run {f['severity']}] {f['code']}: {f['msg']}")
    if report.get("run_findings"):
        lines.append("")
    for p in report["phases"]:
        lines.append(f"== {p['phase']}  result={p['result']}  n={p['samples']}  hours={p['hours']}")
        m = p["metrics"]
        for key in ("gpu_util_pct", "power_w", "temp_junction_c", "temp_edge_c", "temp_mem_c", "sclk_mhz"):
            st = m.get(key) or {}
            if not st:
                continue
            lines.append(
                f"   {key}: min={st['min']:.1f} avg={st['avg']:.1f} p95={st['p95']:.1f} max={st['max']:.1f}"
            )
        if not p["findings"]:
            lines.append("   findings: none")
        for f in p["findings"]:
            lines.append(f"   [{f['severity']}] {f['code']}: {f['msg']}")
        lines.append("")
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--csv", required=True)
    ap.add_argument("--thresholds", help="JSON file overriding default thresholds")
    ap.add_argument("--json-out")
    ap.add_argument("--text-out")
    args = ap.parse_args()

    th = dict(DEFAULT_THRESHOLDS)
    if args.thresholds:
        with open(args.thresholds) as f:
            th.update(json.load(f))

    rows = load_csv(args.csv)
    report = analyze(rows, th)
    text = render_text(report)
    print(text)
    if args.json_out:
        os.makedirs(os.path.dirname(args.json_out) or ".", exist_ok=True)
        with open(args.json_out, "w") as f:
            json.dump(report, f, indent=2)
    if args.text_out:
        os.makedirs(os.path.dirname(args.text_out) or ".", exist_ok=True)
        with open(args.text_out, "w") as f:
            f.write(text + "\n")
    return 0 if report["overall"] != "FAIL" else 2


if __name__ == "__main__":
    sys.exit(main())
