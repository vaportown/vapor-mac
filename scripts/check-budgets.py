#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Time one Linux test target and check the budgets in budgets.json that belong to it.

Usage: check-budgets.py BUDGETS_JSON TEST_BINARY [SUITE BUDGET_KEY]

TEST_BINARY is the built Linux XCTest executable. SUITE (default VaporMacCoreTests) is
the test target to time. BUDGET_KEY (default core_test_ms) names its class-sum budget;
the overhead budget has the same name with `_overhead` before `_ms`. Either may be
absent from budgets.json. A budget belongs to the run whose SUITE matches its "suite"
field, which defaults to VaporMacCoreTests.

The target runs three times. On Linux, XCTest waits for each test's async set-up and
tear-down in 100 ms run-loop slices and can miss the wake-up, so a test can read a 100 ms
step it did not spend. Such a stall usually lands in a different test class each run, so the class-sum figure adds up, over
the test classes, each class's fastest time across the three runs: a stall is dropped,
and a real regression is in every run. The overhead figure is the time outside test classes
(process start, XCTest set-up, gaps between classes, exit): the smallest, across the
runs, of a run's wall time minus its own class sum. PERF_METRIC lines are read from the
first run. A skipped test counts as run, with the time its class reported.

A class-sum budget may set "measure": "test-sum". Its figure is then the sum, over the
tests, of each test's fastest time across the three runs, read from the per-test lines of
the XCTest output: a stall counts only if it hits the same test in all three runs. It is
for suites of many short tests, where a class can carry a stall in every run, and it is
not comparable with class sums. The overhead figure is the same for both measures.

The build, `swift test`'s package loading, and test discovery are outside every timing.
Each run writes its log to a file, has 60 s to finish, and its log is printed when it
ends. A run fails the check if it fails a test, times out, or runs a different number
of tests from the listing.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time

DEFAULT_SUITE = "VaporMacCoreTests"
DEFAULT_BUDGET = "core_test_ms"
RUNS = 3
RUN_TIMEOUT_S = 60
USAGE = "usage: check-budgets.py BUDGETS_JSON TEST_BINARY [SUITE BUDGET_KEY]"

CLASS_RESULT = re.compile(
    r"Test Suite '([^']+)' (passed|failed) at [^\n]*\n\s*Executed (\d+) tests?, with "
    r"(?:(\d+) tests? skipped and )?(\d+) failures? \((\d+) unexpected\) in ([0-9.]+) \("
)

TEST_RESULT = re.compile(r"Test Case '([^'/]+)\.([^'./]+)' (?:passed|failed|skipped) \(([0-9.]+) seconds\)")
TEST_SUM = "test-sum"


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


def overhead_key(key):
    """The overhead budget key that goes with a class-sum key."""
    return key[: -len("_ms")] + "_overhead_ms" if key.endswith("_ms") else key + "_overhead"


def listed_tests(list_output, suite=DEFAULT_SUITE):
    """The tests of `suite` in the binary's `--list-tests` output, whatever their characters."""
    return re.findall(rf"^({re.escape(suite)}\.[^/\s]+/\S+)$", list_output, re.MULTILINE)


def suite_classes(list_output, suite=DEFAULT_SUITE):
    """The test classes of `suite`, from the binary's `--list-tests` output."""
    return sorted({name.split("/")[0] for name in listed_tests(list_output, suite)})


def class_times(log, classes):
    """Each listed class's ms, and the 'Selected tests' (executed, skipped, failures) or None."""
    short = {c.split(".", 1)[1] for c in classes}
    times, total = {}, None
    for name, _, executed, skipped, failures, _, seconds in CLASS_RESULT.findall(log):
        if name == "Selected tests":
            total = (int(executed), int(skipped or 0), int(failures))
        elif name in short:
            times[name] = float(seconds) * 1000
    return times, total


def test_times(log, classes):
    """Each test's ms in one run's log, keyed "Class.test", for the listed classes only."""
    short = {c.split(".", 1)[1] for c in classes}
    return {f"{cls}.{name}": float(seconds) * 1000
            for cls, name, seconds in TEST_RESULT.findall(log) if cls in short}


def test_sum(runs, classes):
    """(sum over tests of each test's fastest ms, {test: [ms per run]}, tests missing from a run)."""
    per_test, missing = {}, set()
    logs = [test_times(log, classes) for _, _, log, _ in runs]
    for times in logs:
        for name, ms in times.items():
            per_test.setdefault(name, []).append(ms)
    for name, values in per_test.items():
        if len(values) != len(logs):
            missing.add(name)
    return round(sum(min(v) for v in per_test.values())), per_test, sorted(missing)


def per_test_problems(per_test, missing, listing, suite):
    """Why a test sum cannot be trusted: listed tests without a time in every run, or times for unlisted tests."""
    listed = {name.split(".", 1)[1].replace("/", ".") for name in listed_tests(listing, suite)}
    problems = []
    absent = sorted((listed - set(per_test)) | (set(missing) & listed))
    unlisted = sorted(set(per_test) - listed)
    if absent:
        problems.append(f"no per-test time in every run for {', '.join(absent)}")
    if unlisted:
        problems.append(f"per-test times for tests not in the listing: {', '.join(unlisted)}")
    return problems


def check_run(run, classes, listed_count):
    """Problems with one run: (passed, wall_ms, log, timed_out) -> list of messages."""
    passed, _, log, timed_out = run
    if timed_out:
        return [f"timed out after {RUN_TIMEOUT_S} s"]
    problems = [] if passed else ["a test failed or the test binary crashed"]
    times, total = class_times(log, classes)
    if total is None:
        problems.append("no 'Selected tests' summary in the log")
    else:
        executed, _, failures = total
        if executed == 0 or executed != listed_count:
            problems.append(f"ran {executed} tests, but the listing has {listed_count}")
        if failures:
            problems.append(f"{failures} test failures")
    missing = sorted({c.split(".", 1)[1] for c in classes} - set(times))
    if missing:
        problems.append(f"no duration for {', '.join(missing)}")
    return problems


def figures(runs, classes):
    """(class-sum ms, overhead ms, {class: [ms per run]}, [(wall, class sum) per run])."""
    per_class, per_run = {}, []
    for _, wall_ms, log, _ in runs:
        times, _ = class_times(log, classes)
        for name, ms in times.items():
            per_class.setdefault(name, []).append(ms)
        per_run.append((wall_ms, sum(times.values())))
    class_sum = sum(min(v) for v in per_class.values())
    overhead = min(wall - run_sum for wall, run_sum in per_run)
    return round(class_sum), round(overhead), per_class, per_run


def skipped(runs, classes):
    """The most tests any run skipped."""
    return max((class_times(log, classes)[1] or (0, 0, 0))[1] for _, _, log, _ in runs)


def perf_metrics(log):
    return {m.group(1): float(m.group(2)) for m in re.finditer(r"PERF_METRIC\s+([a-zA-Z0-9_]+)=([0-9]+(?:\.[0-9]+)?)", log)}


def run_binary(binary, classes):
    """Run the selected classes once: (passed, wall_ms, log, timed_out).

    The wait blocks on the child's exit, so the wall time is not rounded up to a polling
    step; a timer kills the child after RUN_TIMEOUT_S.
    """
    with tempfile.TemporaryFile(mode="w+", encoding="utf-8", errors="replace") as log:
        start = time.monotonic()
        child = subprocess.Popen([binary, ",".join(classes)], stdout=log, stderr=subprocess.STDOUT)
        killed = threading.Event()

        def kill():
            killed.set()
            child.kill()

        timer = threading.Timer(RUN_TIMEOUT_S, kill)
        timer.start()
        code = child.wait()
        wall_ms = (time.monotonic() - start) * 1000
        timer.cancel()
        log.seek(0)
        return code == 0 and not killed.is_set(), wall_ms, log.read(), killed.is_set()


def suite_budgets(budgets, suite=DEFAULT_SUITE):
    """The budgets judged by `suite`'s run."""
    return {key: spec for key, spec in budgets["budgets"].items() if spec.get("suite", DEFAULT_SUITE) == suite}


def budget_rows(budgets, measured, suite=DEFAULT_SUITE, *, cpu=None):
    """One table row per budget of `suite`, and whether any of them failed."""
    rows, failed = [], False
    for key, spec in suite_budgets(budgets, suite).items():
        unit = spec.get("unit", "")
        # Match the complete model and logical CPU count printed above the table.
        mx = float(spec.get("maxByRunnerCPU", {}).get(cpu, spec["max"]))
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


def timing_table(label, timings, limit=None):
    """Rank classes or tests by their fastest run so a single stall can't lead the table."""
    lines = [f"| {label} | " + " | ".join(f"Run {i + 1}" for i in range(RUNS)) + " | Fastest |",
             "| :--- |" + " ---: |" * (RUNS + 1)]
    for name, values in sorted(timings.items(), key=lambda kv: -min(kv[1]))[:limit]:
        lines.append(f"| {name} | " + " | ".join(f"{v:.0f}" for v in values) + f" | {min(values):.0f} |")
    return lines


def main(argv):
    if len(argv) not in (3, 5):
        print(USAGE, file=sys.stderr)
        return 2
    budgets_path, binary = argv[1], argv[2]
    suite, key = (argv[3], argv[4]) if len(argv) == 5 else (DEFAULT_SUITE, DEFAULT_BUDGET)
    with open(budgets_path, encoding="utf-8") as stream:
        budgets = json.load(stream)
    mine = suite_budgets(budgets, suite)
    if key not in mine and overhead_key(key) not in mine:
        print(f"budgets.json has neither {key} nor {overhead_key(key)} for {suite}.", file=sys.stderr)
        return 2
    if not (os.path.isfile(binary) and os.access(binary, os.X_OK)):
        print(f"{binary} is not an executable test binary; this check runs on Linux.", file=sys.stderr)
        return 2

    listing = subprocess.run([binary, "--list-tests"], capture_output=True, text=True, check=True).stdout
    classes = suite_classes(listing, suite)
    listed_count = len(listed_tests(listing, suite))
    if not classes:
        print(f"No {suite} classes found in {binary} --list-tests.", file=sys.stderr)
        return 1

    cpu = runner_cpu()
    print(f"Runner CPU: {cpu}")
    runs, problems = [], []
    for i in range(RUNS):
        run = run_binary(binary, classes)
        runs.append(run)
        print(f"::group::{suite} run {i + 1}: {run[1]:.1f} ms")
        print(run[2], end="" if run[2].endswith("\n") else "\n")
        print("::endgroup::")
        problems = [f"run {i + 1}: {p}" for p in check_run(run, classes, listed_count)]
        if problems:
            break

    lines = ["### Performance & Test Budgets (`vapor-mac`, " + suite + ")", "", f"Runner CPU: {cpu}", ""]
    if problems:
        lines += ["**Failed:** " + "; ".join(problems), ""]
        passed = False
    else:
        class_sum, overhead, per_class, per_run = figures(runs, classes)
        by_test = mine.get(key, {}).get("measure") == TEST_SUM
        figure_line = []
        if by_test:
            tests_sum, per_test, missing = test_sum(runs, classes)
            problems = per_test_problems(per_test, missing, listing, suite)
            figure_line = [f"`{key}` is a test sum (each test's fastest run, summed over tests): {tests_sum} ms. "
                           "It is not comparable with class-sum figures.", ""]
        measured = {key: float(tests_sum if by_test else class_sum), overhead_key(key): float(overhead)}
        measured.update(perf_metrics(runs[0][2]))
        rows, failed = budget_rows(budgets, measured, suite, cpu=cpu)
        if problems:
            rows.append("| per-test times | **" + "; ".join(problems) + "** | | | FAIL |")
            failed = True
        passed = not failed
        lines += [
            "| Run | Wall | Class sum | Overhead |",
            "| :--- | ---: | ---: | ---: |",
            *(f"| {i + 1} | {w:.1f} ms | {c:.1f} ms | {w - c:.1f} ms |" for i, (w, c) in enumerate(per_run)),
            "",
            f"Class sum (each class's fastest run): {class_sum} ms. Overhead (smallest run): {overhead} ms. "
            f"Skipped tests: {skipped(runs, classes)}, counted as run. PERF_METRIC values are from run 1.",
            "",
            *figure_line,
            "| Metric | Actual | Max Budget | Burn-Down Goal | Status |",
            "| :--- | ---: | ---: | ---: | :---: |",
            *rows,
            "",
            "<details><summary>Per-class times (ms)</summary>",
            "",
            *timing_table("Class", per_class),
            "",
            "</details>",
            "",
        ]
        # Surface persistent setup costs before the class budget fails. A rotating
        # stall can raise every class time even when each test has one fast run.
        goal = mine.get(key, {}).get("goal")
        if suite == DEFAULT_SUITE and key == DEFAULT_BUDGET and not by_test and goal is not None and class_sum > goal:
            total, times, missing = test_sum(runs, classes)
            if not per_test_problems(times, missing, listing, suite):
                lines += [
                    "### Slowest core tests (ms)", "",
                    f"Individual test minima total {total} ms. The budget uses the {class_sum} ms class sum.", "",
                    *timing_table("Test", times, limit=5), "",
                ]
    md = "\n".join(lines)
    print(md)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
            f.write(md + "\n")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
