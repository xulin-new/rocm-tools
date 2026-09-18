#!/usr/bin/env python3
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ANALYZE = ROOT / "scripts" / "mi_gpu_analyze.py"
TH = ROOT / "configs" / "thresholds.json"


def run(csv: Path) -> tuple[int, str]:
    p = subprocess.run(
        [sys.executable, str(ANALYZE), "--csv", str(csv), "--thresholds", str(TH)],
        capture_output=True,
        text=True,
        check=False,
    )
    return p.returncode, p.stdout + p.stderr


def main() -> int:
    rc, out = run(ROOT / "tests/fixtures/metrics_pass_warn.csv")
    print(out)
    if rc != 0:
        print("expected pass/warn fixture to exit 0", file=sys.stderr)
        return 1
    if "OVERALL: FAIL" in out:
        print("unexpected FAIL on pass/warn fixture", file=sys.stderr)
        return 1

    rc, out = run(ROOT / "tests/fixtures/metrics_fail.csv")
    print(out)
    if rc == 0:
        print("expected fail fixture to exit non-zero", file=sys.stderr)
        return 1
    if "OVERALL: FAIL" not in out:
        print("fail fixture did not report FAIL", file=sys.stderr)
        return 1
    for code in ("temp_junction", "ecc_ue", "power_over_cap"):
        if code not in out:
            print(f"missing finding {code}", file=sys.stderr)
            return 1
    print("analyze tests ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
