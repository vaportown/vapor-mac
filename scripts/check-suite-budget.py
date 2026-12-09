#!/usr/bin/env python3
"""Time one test suite that runs outside the VaporMacCoreTests run, against its own budget.

Usage: check-suite-budget.py BUDGETS_JSON BUDGET_KEY TEST_BINARY

The budget in budgets.json names its suite (`"suite": "VaporMacComposeTests"`). TEST_BINARY
is the built Linux XCTest executable. Only the test run is timed: the build, package loading,
test discovery, and printing the test log happen outside the span.

Hosted runners differ in speed, so a run over the limit is timed again, up to three runs, and
the fastest one is judged. A test failure in any run fails the check.

Other budgets naming the same suite are `PERF_METRIC <key>=<value>` lines the suite prints;
each is judged by its smallest value across the runs.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import time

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


def suite_classes(suite, list_output):
    """The test classes of `suite`, from the binary's `--list-tests` output."""
    found = re.findall(rf"^({re.escape(suite)}\.[A-Za-z0-9_]+)/", list_output, re.MULTILINE)
    return sorted(set(found))


def time_runs(run_once, max_ms, attempts=ATTEMPTS):
    """Run the suite until a run is within `max_ms`, at most `attempts` times.

    `run_once()` returns `(passed, elapsed_ms, log)`. Returns `(readings, failed_log)`.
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


def metrics(log):
    """The `PERF_METRIC key=value` lines of a run's log."""
    return {m.group(1): float(m.group(2))
            for m in re.finditer(r"PERF_METRIC\s+([a-zA-Z0-9_]+)=([0-9]+(?:\.[0-9]+)?)", log)}


def run_binary(binary, classes):
    """Run the selected classes once; time only the test process."""
    with tempfile.TemporaryFile(mode="w+", encoding="utf-8", errors="replace") as log:
        start = time.monotonic()
        code = subprocess.run([binary, ",".join(classes)], stdout=log, stderr=subprocess.STDOUT).returncode
        elapsed_ms = int(round((time.monotonic() - start) * 1000))
        log.seek(0)
        return code == 0, elapsed_ms, log.read()


def main(argv):
    if len(argv) != 4:
        sys.exit(__doc__)
    budgets_path, key, binary = argv[1:]
    budgets = json.load(open(budgets_path, encoding="utf-8"))["budgets"]
    budget = budgets[key]
    suite = budget["suite"]
    max_ms = float(budget["max"])
    if not os.access(binary, os.X_OK):
        sys.exit(f"{binary} is not an executable test binary; this check runs on Linux.")

    listing = subprocess.run([binary, "--list-tests"], capture_output=True, text=True, check=True).stdout
    classes = suite_classes(suite, listing)
    if not classes:
        sys.exit(f"No {suite} classes found in {binary} --list-tests.")

    cpu = runner_cpu()
    print(f"Runner CPU: {cpu}")
    readings, failed_log = time_runs(lambda: run_binary(binary, classes), max_ms)
    for ms, _ in readings:
        print(f"{suite}: {ms} ms (budget {max_ms:g} ms)")
    shown = failed_log if failed_log is not None else min(readings, key=lambda r: r[0])[1]
    print(shown, end="" if shown.endswith("\n") else "\n")

    fastest = min(ms for ms, _ in readings)
    passed = failed_log is None and fastest <= max_ms
    status = "FAIL" if not passed else "OK"
    rows = [f"| `{key}` | **{fastest} ms** | <= {max_ms:g} ms | {status} |"]
    for metric, spec in budgets.items():
        if metric == key or spec.get("suite") != suite:
            continue
        values = [v for v in (metrics(log).get(metric) for _, log in readings) if v is not None]
        unit = spec.get("unit", "")
        if not values:
            passed = False
            rows.append(f"| `{metric}` | **MISSING** | <= {spec['max']:g} {unit} | FAIL |")
            continue
        value = min(values)
        ok = value <= float(spec["max"])
        passed = passed and ok
        rows.append(f"| `{metric}` | **{value:.3f} {unit}** | <= {spec['max']:g} {unit} | {'OK' if ok else 'FAIL'} |")
    md = "\n".join([
        f"### `{key}` (`{suite}`)",
        "",
        f"Runner CPU: {cpu}",
        "",
        f"Readings: {', '.join(f'{ms} ms' for ms, _ in readings)}"
        + (" (a test failed)" if failed_log is not None else " (fastest judged)"),
        "",
        "| Metric | Reading | Limit | Status |",
        "| :--- | ---: | ---: | :---: |",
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
