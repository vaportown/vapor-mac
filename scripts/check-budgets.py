#!/usr/bin/env python3
"""Time one test target's run and check the budgets in budgets.json that belong to it.

Usage: check-budgets.py BUDGETS_JSON TEST_BINARY [SUITE BUDGET_KEY]

TEST_BINARY is the built Linux XCTest executable. SUITE (default VaporMacCoreTests) is
the test target to time, and BUDGET_KEY (default core_test_ms) the budget its run time
is judged against. A budget belongs to the run whose SUITE matches its "suite" field,
which defaults to VaporMacCoreTests; PERF_METRIC lines in that run's log fill the others.

Only the test run is timed: the build, `swift test`'s package loading, test discovery,
and printing the test log happen outside the span. The log goes to a file and is
printed afterwards.

Hosted runners differ in speed, so a run over the limit is timed again, up to three
runs, and the fastest one is judged. A test failure in any run fails the check.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import time

DEFAULT_SUITE = "VaporMacCoreTests"
DEFAULT_BUDGET = "core_test_ms"
ATTEMPTS = 3


def runner_cpu():
    """The runner's CPU model and logical CPU count, for reading a timing."""
    model = "unknown"
    try:
        with open("/proc/cpuinfo", encoding="utf-8") as f:
            for line in f:
                if line.startswith("model name"):
                    model = line.split(":", 1)[1].strip()
                    break
    except OSError:
        pass
    return f"{model} ({os.cpu_count()} logical CPUs)"


def suite_classes(list_output, suite=DEFAULT_SUITE):
    """The test classes of `suite`, from the binary's `--list-tests` output."""
    found = re.findall(rf"^({re.escape(suite)}\.[A-Za-z0-9_]+)/", list_output, re.MULTILINE)
    return sorted(set(found))


def time_runs(run_once, max_ms, attempts=ATTEMPTS):
    """Run the suite until a run is within `max_ms`, at most `attempts` times.

    `run_once()` returns `(passed, elapsed_ms, log)`. Returns `(readings, failed_log)`:
    the elapsed time of every run, and the log of the first failing run or None.
    """
    readings = []
    for _ in range(attempts):
        passed, elapsed_ms, log = run_once()
        readings.append((elapsed_ms, log))
        if not passed:
            return readings, log
        if min(ms for ms, _ in readings) <= max_ms:
            break
    return readings, None


def judge_runs(readings, failed_log, max_ms):
    """Whether the suite passes: no run failed and the fastest run is within `max_ms`."""
    if failed_log is not None or not readings:
        return False
    return min(ms for ms, _ in readings) <= max_ms


def run_binary(binary, classes):
    """Run the selected classes once; time only the test process."""
    with tempfile.TemporaryFile(mode="w+", encoding="utf-8", errors="replace") as log:
        start = time.monotonic()
        code = subprocess.run([binary, ",".join(classes)], stdout=log, stderr=subprocess.STDOUT).returncode
        elapsed_ms = int(round((time.monotonic() - start) * 1000))
        log.seek(0)
        return code == 0, elapsed_ms, log.read()


def suite_budgets(budgets, suite=DEFAULT_SUITE):
    """The budgets judged by `suite`'s run."""
    return {key: spec for key, spec in budgets["budgets"].items() if spec.get("suite", DEFAULT_SUITE) == suite}


def budget_rows(budgets, measured, suite=DEFAULT_SUITE):
    """One table row per budget of `suite`, and whether any of them failed."""
    rows, failed = [], False
    for key, spec in suite_budgets(budgets, suite).items():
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
        # A budget with "ratchet": false sits at its intended limit; headroom is not a hint to lower it.
        ratchet = spec.get("ratchet", True) and headroom >= budgets.get("ratchetHeadroomRatio", 0.2)
        status = "FAIL" if not ok else ("RATCHET" if ratchet else "OK")
        failed = failed or not ok
        val_str = f"{int(round(val))}" if unit == "ms" else f"{val:.2f}"
        rows.append(f"| `{key}` | **{val_str} {unit}** | <= {mx:g} {unit} | {goal} {unit} | {status} |")
    return rows, failed


def main(argv):
    budgets_path, binary = argv[1], argv[2]
    suite, key = (argv[3], argv[4]) if len(argv) > 4 else (DEFAULT_SUITE, DEFAULT_BUDGET)
    budgets = json.load(open(budgets_path, encoding="utf-8"))
    if key not in suite_budgets(budgets, suite):
        sys.exit(f"budgets.json has no {key} budget for {suite}.")
    max_ms = float(budgets["budgets"][key]["max"])
    if not os.access(binary, os.X_OK):
        sys.exit(f"{binary} is not an executable test binary; this check runs on Linux.")

    listing = subprocess.run([binary, "--list-tests"], capture_output=True, text=True, check=True).stdout
    classes = suite_classes(listing, suite)
    if not classes:
        sys.exit(f"No {suite} classes found in {binary} --list-tests.")

    cpu = runner_cpu()
    print(f"Runner CPU: {cpu}")
    readings, failed_log = time_runs(lambda: run_binary(binary, classes), max_ms)
    for ms, _ in readings:
        print(f"{suite}: {ms} ms (budget {max_ms:g} ms)")
    # Print the log after timing: the failing run's, else the fastest run's.
    shown = failed_log if failed_log is not None else min(readings, key=lambda r: r[0])[1]
    print(shown, end="" if shown.endswith("\n") else "\n")

    measured = {key: float(min(ms for ms, _ in readings))}
    for m in re.finditer(r"PERF_METRIC\s+([a-zA-Z0-9_]+)=([0-9]+(?:\.[0-9]+)?)", shown):
        measured[m.group(1)] = float(m.group(2))
    rows, failed = budget_rows(budgets, measured, suite)
    passed = judge_runs(readings, failed_log, max_ms) and not failed

    md = "\n".join([
        f"### Performance & Test Budgets (`vapor-mac`, {suite})",
        "",
        f"Runner CPU: {cpu}",
        "",
        f"`{key}` readings: {', '.join(f'{ms} ms' for ms, _ in readings)}"
        + (" (a test failed)" if failed_log is not None else " (fastest judged)"),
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
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
