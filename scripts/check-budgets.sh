#!/usr/bin/env bash
# Code-enforced test-time and reducer hot-path budget gate for vaportown/vapor-mac.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_FILE="$(mktemp)"
trap 'rm -f "$LOG_FILE"' EXIT

# Pre-build tests with warnings-as-errors so core_test_ms measures warm test execution, not compilation.
swift build --package-path "$ROOT_DIR" --build-tests -Xswiftc -warnings-as-errors

START_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
swift test --package-path "$ROOT_DIR" --skip-build --filter VaporMacCoreTests 2>&1 | tee "$LOG_FILE"
END_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
ELAPSED_MS=$((END_MS - START_MS))

python3 - "$ROOT_DIR/budgets.json" "$ELAPSED_MS" "$LOG_FILE" <<'PY'
import json, os, re, sys

cfg = json.load(open(sys.argv[1]))
elapsed = float(sys.argv[2])
log_text = open(sys.argv[3], encoding="utf-8", errors="replace").read()

measured = {"core_test_ms": elapsed}
for m in re.finditer(r"PERF_METRIC\s+([a-zA-Z0-9_]+)=([0-9]+(?:\.[0-9]+)?)", log_text):
    measured[m.group(1)] = float(m.group(2))

ratio = cfg.get("ratchetHeadroomRatio", 0.2)
rows = []
failed = False

for key, spec in cfg["budgets"].items():
    if "suite" in spec:
        continue  # timed in its own CI step by check-suite-budget.py
    unit = spec.get("unit", "")
    mx = float(spec["max"])
    goal = spec.get("goal")
    if key not in measured:
        rows.append(f"| `{key}` | **MISSING** | <= {mx:g} {unit} | {goal} {unit} | FAIL |")
        failed = True
        continue
    val = measured[key]
    ok = val <= mx
    headroom = (mx - val) / mx if mx > 0 else 0.0
    status = "FAIL" if not ok else ("RATCHET" if headroom >= ratio else "OK")
    if not ok:
        failed = True
    val_str = f"{int(round(val))}" if unit == "ms" else f"{val:.2f}"
    rows.append(f"| `{key}` | **{val_str} {unit}** | <= {mx:g} {unit} | {goal} {unit} | {status} |")

md = "\n".join([
    "### Performance & Test Budgets (`vapor-mac`)",
    "",
    "| Metric | Actual | Max Budget | Burn-Down Goal | Status |",
    "| :--- | ---: | ---: | ---: | :---: |",
    *rows,
    "",
])
print(md)
if os.environ.get("GITHUB_STEP_SUMMARY"):
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
        f.write(md + "\n")
if failed:
    sys.exit(1)
PY
