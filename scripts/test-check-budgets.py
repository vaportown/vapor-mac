#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""The Linux test-time budget: three runs, class-sum and overhead figures, and what fails a run."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("check_budgets", ROOT / "scripts/check-budgets.py")
check_budgets = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_budgets)

BUDGETS = json.loads((ROOT / "budgets.json").read_text(encoding="utf-8"))
CLASS_SUM_MAX = BUDGETS["budgets"]["core_test_ms"]["max"]
OVERHEAD_MAX = BUDGETS["budgets"]["core_test_overhead_ms"]["max"]
RECORDED = json.loads((ROOT / "scripts/fixtures/core-test-classes.json").read_text(encoding="utf-8"))


def log_for(times_ms, executed=None, failures=0, skipped=0):
    """An XCTest log with one result per class (ms) and the 'Selected tests' summary."""
    lines = ["Test Suite 'Selected tests' started at 2026-12-09 00:00:00.000"]
    for name, ms in times_ms.items():
        lines += [f"Test Suite '{name}' passed at 2026-12-09 00:00:00.000",
                  f"\t Executed 1 test, with 0 failures (0 unexpected) in {ms / 1000:.3f} ({ms / 1000:.3f}) seconds"]
    count = len(times_ms) if executed is None else executed
    lines += ["Test Suite 'Selected tests' passed at 2026-12-09 00:00:01.000",
              f"\t Executed {count} tests, with " + (f"{skipped} tests skipped and " if skipped else "")
              + f"{failures} failures (0 unexpected) in 1.0 (1.0) seconds"]
    return "\n".join(lines) + "\n"


def classes_of(times_ms):
    return [f"VaporMacCoreTests.{name}" for name in times_ms]


class RecordedReadingsTests(unittest.TestCase):
    """Per-class times from three runs of one CI job on the slowest runner class seen."""

    def runs(self, extra_ms=None):
        out = []
        for run in RECORDED["runs"]:
            times = dict(run["classes"])
            for name, ms in (extra_ms or {}).items():
                times[name] += ms
            out.append((True, run["wall_ms"] + sum((extra_ms or {}).values()), log_for(times), False))
        return out

    def test_the_recorded_runs_pass_both_budgets(self):
        class_sum, overhead, _, _ = check_budgets.figures(self.runs(), classes_of(RECORDED["runs"][0]["classes"]))
        self.assertLessEqual(class_sum, CLASS_SUM_MAX)
        self.assertLessEqual(overhead, OVERHEAD_MAX)

    def test_on_the_slowest_recorded_job_a_regression_fails_just_past_the_headroom(self):
        classes = classes_of(RECORDED["runs"][0]["classes"])
        clean, _, _, _ = check_budgets.figures(self.runs(), classes)
        headroom = CLASS_SUM_MAX - clean
        name = "ComposerTextTransformTests"
        over, _, _, _ = check_budgets.figures(self.runs({name: headroom + 1}), classes)
        under, _, _, _ = check_budgets.figures(self.runs({name: headroom}), classes)
        self.assertGreater(over, CLASS_SUM_MAX)
        self.assertLessEqual(under, CLASS_SUM_MAX)

    def test_planted_sleeps_in_ci_pass_or_fail_as_recorded(self):
        # Class sums of throwaway CI jobs with a sleep in one core test, by runner CPU.
        planted = [(300, "AMD EPYC 7763", 1072, True), (300, "Intel Xeon Platinum 8573C", 995, True),
                   (300, "Intel Xeon Platinum 8573C", 990, True), (300, "AMD EPYC 9V74", 886, True),
                   (500, "AMD EPYC 9V74", 1156, False)]
        core = {"budgets": {"core_test_ms": BUDGETS["budgets"]["core_test_ms"]}}
        for sleep_ms, cpu, class_sum, passes in planted:
            _, failed = check_budgets.budget_rows(core, {"core_test_ms": float(class_sum)})
            self.assertEqual(not failed, passes, f"{sleep_ms} ms on {cpu}")

    def test_runner_stalls_in_different_classes_do_not_count(self):
        names = list(RECORDED["runs"][0]["classes"])
        clean, _, _, _ = check_budgets.figures(self.runs(), classes_of(names))
        # Each run gains a 100 ms stall in up to four classes that were not fastest in it.
        fastest = {n: min(r["classes"][n] for r in RECORDED["runs"]) for n in names}
        stalled, used = [], set()
        for i, run in enumerate(self.runs()):
            times = dict(RECORDED["runs"][i]["classes"])
            hit = [n for n in names if n not in used and times[n] > fastest[n]][:4]
            self.assertTrue(hit)
            for name in hit:
                times[name] += 100
                used.add(name)
            stalled.append((True, run[1] + 100 * len(hit), log_for(times), False))
        class_sum, _, _, _ = check_budgets.figures(stalled, classes_of(names))
        self.assertEqual(class_sum, clean)


def per_test_log(times_ms):
    """An XCTest log with a line per test ("Class.test": ms) and each class's total."""
    lines, classes = ["Test Suite 'Selected tests' started at 2026-12-09 00:00:00.000"], {}
    for name, ms in times_ms.items():
        lines.append(f"Test Case '{name}' started at 2026-12-09 00:00:00.000")
        lines.append(f"Test Case '{name}' passed ({ms / 1000:.3f} seconds)")
        cls = name.split(".")[0]
        classes[cls] = classes.get(cls, 0) + ms
    for cls, ms in classes.items():
        lines += [f"Test Suite '{cls}' passed at 2026-12-09 00:00:00.000",
                  f"\t Executed 1 test, with 0 failures (0 unexpected) in {ms / 1000:.3f} ({ms / 1000:.3f}) seconds"]
    return "\n".join(lines) + "\n"


class TestSumTests(unittest.TestCase):
    """The "test-sum" measure: each test's fastest time across the runs, summed over tests."""

    classes = ["VaporMacSpeechServiceTests.CoreTests", "VaporMacSpeechServiceTests.WireTests"]
    clean = {"CoreTests.testA": 1.0, "CoreTests.testB": 2.0, "CoreTests.testProperty": 70.0, "WireTests.testC": 5.0}

    def runs(self, *stalls):
        """One run per entry; each entry names the tests that gain a 100 ms stall in that run."""
        out = []
        for hit in stalls:
            times = {name: ms + (100 if name in hit else 0) for name, ms in self.clean.items()}
            out.append((True, sum(times.values()) + 20, per_test_log(times), False))
        return out

    def test_a_test_stalled_in_two_of_three_runs_counts_at_its_fastest(self):
        # testA stalls in runs 1 and 3 and testB in run 2: every CoreTests run carries a stall.
        runs = self.runs({"CoreTests.testA"}, {"CoreTests.testB"}, {"CoreTests.testA"})
        class_sum, _, _, _ = check_budgets.figures(runs, self.classes)
        tests_sum, per_test, missing = check_budgets.test_sum(runs, self.classes)
        self.assertEqual(class_sum, 178)
        self.assertEqual(tests_sum, 78)
        self.assertEqual(per_test["CoreTests.testA"], [101.0, 1.0, 101.0])
        self.assertEqual(missing, [])

    def test_a_test_slow_in_every_run_counts(self):
        every = {"CoreTests.testProperty"}
        tests_sum, _, _ = check_budgets.test_sum(self.runs(every, every, every), self.classes)
        self.assertEqual(tests_sum, 178)

    def test_a_test_missing_from_a_run_is_reported(self):
        runs = self.runs(set(), set(), set())
        runs[1] = (True, 100.0, runs[1][2].replace("'CoreTests.testB' passed", "'CoreTests.testB' hung"), False)
        _, _, missing = check_budgets.test_sum(runs, self.classes)
        self.assertEqual(missing, ["CoreTests.testB"])

    def test_tests_of_other_classes_are_not_counted(self):
        tests_sum, per_test, _ = check_budgets.test_sum(self.runs(set(), set(), set()), self.classes[:1])
        self.assertEqual((tests_sum, sorted(per_test)), (73, ["CoreTests.testA", "CoreTests.testB", "CoreTests.testProperty"]))

    def test_only_the_speech_service_budget_is_a_test_sum(self):
        by_test = sorted(k for k, v in BUDGETS["budgets"].items() if v.get("measure") == check_budgets.TEST_SUM)
        self.assertEqual(by_test, ["speech_service_test_ms"])
        self.assertNotIn("measure", BUDGETS["budgets"]["speech_service_test_overhead_ms"])


class RunChecksTests(unittest.TestCase):
    times = {"ATests": 10.0, "BTests": 20.0}

    def check(self, run, listed=2):
        return check_budgets.check_run(run, classes_of(self.times), listed)

    def test_a_clean_run_has_no_problems(self):
        self.assertEqual(self.check((True, 50, log_for(self.times), False)), [])

    def test_a_failing_test_fails_the_run(self):
        self.assertTrue(self.check((False, 50, log_for(self.times, failures=1), False)))

    def test_a_timeout_fails_the_run(self):
        self.assertEqual(self.check((False, 60000, "partial", True)), ["timed out after 60 s"])

    def test_the_executed_count_must_match_the_listing(self):
        self.assertTrue(self.check((True, 50, log_for(self.times, executed=1), False)))
        self.assertTrue(self.check((True, 50, log_for({}, executed=0), False), listed=0))

    def test_skipped_tests_count_as_run(self):
        self.assertEqual(self.check((True, 50, log_for(self.times, skipped=1), False)), [])
        runs = [(True, 50.0, log_for(self.times, skipped=1), False)] * 3
        self.assertEqual(check_budgets.skipped(runs, classes_of(self.times)), 1)

    def test_overhead_is_the_smallest_time_outside_classes(self):
        runs = [(True, 100.0, log_for(self.times), False), (True, 60.0, log_for(self.times), False),
                (True, 400.0, log_for({"ATests": 300.0, "BTests": 20.0}), False)]
        class_sum, overhead, _, per_run = check_budgets.figures(runs, classes_of(self.times))
        self.assertEqual((class_sum, overhead), (30, 30))
        self.assertEqual([round(w - c) for w, c in per_run], [70, 30, 80])

    def test_a_missing_class_or_summary_fails_the_run(self):
        self.assertTrue(self.check((True, 50, log_for({"ATests": 10.0}, executed=2), False)))
        self.assertTrue(self.check((True, 50, "nothing ran\n", False)))


class DiscoveryAndRowsTests(unittest.TestCase):
    def test_each_linux_test_target_is_timed_alone(self):
        manifest = (ROOT / "Package@swift-6.0.swift").read_text(encoding="utf-8")
        targets = re.findall(r'\.testTarget\(name: "([A-Za-z0-9_]+)"', manifest)
        self.assertIn("VaporMacCoreTests", targets)
        self.assertIn("VaporMacSpeechTests", targets)
        listing = "".join(f"{t}.SomeTests/testA\n{t}.OtherTests/testB\n" for t in targets)
        for target in targets:
            self.assertEqual(check_budgets.suite_classes(listing, target), [f"{target}.OtherTests", f"{target}.SomeTests"])
            self.assertEqual(len(check_budgets.listed_tests(listing, target)), 2)

    def test_names_outside_ascii_are_listed_and_selected(self):
        listing = "VaporMacCoreTests.ÜmlautTests/testÄ\nVaporMacCoreTests.ÜmlautTests/test_b\n"
        self.assertEqual(check_budgets.suite_classes(listing), ["VaporMacCoreTests.ÜmlautTests"])
        self.assertEqual(len(check_budgets.listed_tests(listing)), 2)

    def test_a_budget_belongs_to_the_run_its_suite_names(self):
        budgets = {"budgets": {
            "core_test_ms": {"max": 1100, "unit": "ms", "goal": 800},
            "reducer_event_us_p99": {"max": 35, "unit": "us", "goal": 20},
            "speech_test_ms": {"max": 500, "unit": "ms", "goal": 300, "suite": "VaporMacSpeechTests"},
        }}
        self.assertEqual(list(check_budgets.suite_budgets(budgets)), ["core_test_ms", "reducer_event_us_p99"])
        self.assertEqual(list(check_budgets.suite_budgets(budgets, "VaporMacSpeechTests")), ["speech_test_ms"])
        self.assertEqual(check_budgets.overhead_key("speech_test_ms"), "speech_test_overhead_ms")

    def test_over_and_missing_budgets_fail_and_the_core_ones_are_not_marked_for_ratcheting(self):
        core = {"budgets": {k: BUDGETS["budgets"][k] for k in ("core_test_ms", "core_test_overhead_ms")}}
        rows, failed = check_budgets.budget_rows(core, {"core_test_ms": CLASS_SUM_MAX + 1.0, "core_test_overhead_ms": 10.0})
        self.assertTrue(failed)
        self.assertIn("FAIL", rows[0])
        rows, failed = check_budgets.budget_rows(core, {"core_test_ms": 100.0})
        self.assertTrue(failed)
        self.assertIn("MISSING", rows[1])
        rows, failed = check_budgets.budget_rows(core, {"core_test_ms": 100.0, "core_test_overhead_ms": 10.0})
        self.assertFalse(failed)
        self.assertTrue(all("| OK |" in r for r in rows))


FAKE_BINARY = """#!/bin/sh
if [ "$1" = --list-tests ]; then
  printf 'VaporMacCoreTests.ATests/testA\\nVaporMacCoreTests.BTests/testB\\nVaporMacSpeechTests.CTests/testC\\n'
  exit 0
fi
printf "Test Suite 'ATests' passed at x\\n\\t Executed 1 test, with 0 failures (0 unexpected) in 0.010 (0.010) seconds\\n"
printf "Test Suite 'BTests' passed at x\\n\\t Executed 1 test, with 0 failures (0 unexpected) in 0.020 (0.020) seconds\\n"
printf "Test Suite 'Selected tests' passed at x\\n\\t Executed EXECUTED tests, with 0 failures (0 unexpected) in 0.03 (0.03) seconds\\n"
printf "PERF_METRIC reducer_event_us_p99=3.0\\nPERF_METRIC grid_arrange_ms_p99=0.2\\n"
"""


class MainTests(unittest.TestCase):
    def setUp(self):
        # Keep the default-limit fixtures independent of the machine running them.
        cpu = patch.object(check_budgets, "runner_cpu", return_value="unknown")
        self.runner = cpu.start()
        self.addCleanup(cpu.stop)

    def test_provisional_limit_only_applies_to_the_measured_runner(self):
        measured = "AMD EPYC 7763 64-Core Processor (4 logical CPUs)"
        for cpu, limit, readings in [
            (measured, 1250, [1160, 1165, 1174, 1176, 1181, 1200, 1201, 1222, 1250, 1251, 1176 + 300]),
            (measured.replace("4 logical", "8 logical"), 1150, [1151, 1222]),
            ("AMD EPYC 9V74 80-Core Processor (4 logical CPUs)", 1150, [883, 913, 1156, 1222]),
            ("unknown", 1150, [1150, 1151]),
        ]:
            self.runner.return_value = cpu
            for total in readings:
                with self.subTest(cpu=cpu, total=total):
                    # The same added time appears in all three runs.
                    script = FAKE_BINARY.replace("0.020", f"{(total - 10) / 1000:.3f}")
                    code, out = self.main(script=script)
                    self.assertEqual(code, int(total > limit), out)
                    self.assertIn(f"| `core_test_ms` | **{total} ms** | <= {limit} ms |", out)
                    self.assertIn("| `core_test_overhead_ms` |", out)
                    self.assertIn("| <= 250 ms |", out)

    def main(self, *args, executed=2, script=FAKE_BINARY):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "VaporMacPackageTests.xctest"
            binary.write_text(script.replace("EXECUTED", str(executed)))
            binary.chmod(binary.stat().st_mode | stat.S_IXUSR)
            out, err = io.StringIO(), io.StringIO()
            env = os.environ.pop("GITHUB_STEP_SUMMARY", None)
            try:
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    code = check_budgets.main(["check-budgets.py", str(ROOT / "budgets.json"), str(binary), *args])
            finally:
                if env is not None:
                    os.environ["GITHUB_STEP_SUMMARY"] = env
            return code, out.getvalue() + err.getvalue()

    def test_the_core_run_passes_with_both_figures(self):
        code, out = self.main()
        self.assertEqual(code, 0, out)
        self.assertIn("Class sum (each class's fastest run): 30 ms", out)
        self.assertEqual(out.count("::group::VaporMacCoreTests run"), 3)
        self.assertNotIn("Slowest core tests", out)

    def test_slow_cases_are_reported_above_goal_without_replacing_the_class_gate(self):
        for class_ms, expected in [(BUDGETS["budgets"]["core_test_ms"]["goal"] + 1, 0), (CLASS_SUM_MAX + 1, 1)]:
            with self.subTest(class_ms=class_ms):
                script = FAKE_BINARY.replace("0.020", f"{(class_ms - 10) / 1000:.3f}")
                script += """printf "Test Case 'ATests.testA' passed (0.010 seconds)\\n"
printf "Test Case 'BTests.testB' passed (0.070 seconds)\\n"
"""
                code, out = self.main(script=script)
                self.assertEqual(code, expected, out)
                self.assertIn(f"Individual test minima total 80 ms. The budget uses the {class_ms} ms class sum.", out)
                self.assertLess(out.index("| BTests.testB |"), out.index("| ATests.testA |"))

    def test_partial_case_times_do_not_produce_a_misleading_total(self):
        script = FAKE_BINARY.replace("0.020", f"{CLASS_SUM_MAX / 1000:.3f}")
        script += """printf "Test Case 'ATests.testA' passed (0.010 seconds)\\n"\n"""
        code, out = self.main(script=script)
        self.assertEqual(code, 1, out)
        self.assertNotIn("Slowest core tests", out)

    def test_a_run_of_fewer_tests_than_listed_fails(self):
        code, out = self.main(executed=1)
        self.assertEqual(code, 1)
        self.assertIn("ran 1 tests, but the listing has 2", out)

    def test_a_lone_or_extra_argument_is_rejected(self):
        self.assertEqual(self.main("VaporMacSpeechTests")[0], 2)
        self.assertEqual(self.main("VaporMacCoreTests", "core_test_ms", "extra")[0], 2)

    def test_a_target_without_budgets_is_rejected(self):
        self.assertEqual(self.main("VaporMacOtherTests", "other_test_ms")[0], 2)

    def test_the_speech_budgets_are_judged_only_by_the_speech_run(self):
        speech = check_budgets.suite_budgets(BUDGETS, "VaporMacSpeechTests")
        self.assertEqual(sorted(speech), ["speech_test_ms", "speech_test_overhead_ms"])
        self.assertFalse(set(speech) & set(check_budgets.suite_budgets(BUDGETS)))

    def test_a_hung_run_is_killed_and_reported_as_a_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            # Launch an installed executable. Checking a new executable on macOS
            # can consume the whole timeout before the child emits any output.
            script = Path(tmp) / "hang.sh"
            script.write_text("echo started\nexec /bin/sleep 30\n")
            saved, check_budgets.RUN_TIMEOUT_S = check_budgets.RUN_TIMEOUT_S, 0.3
            try:
                passed, wall_ms, log, timed_out = check_budgets.run_binary("/bin/sh", [str(script)])
            finally:
                check_budgets.RUN_TIMEOUT_S = saved
        self.assertEqual((passed, timed_out), (False, True))
        self.assertIn("started", log)
        self.assertLess(wall_ms, 5000)

    def test_a_bundle_directory_gets_a_message(self):
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                code = check_budgets.main(["check-budgets.py", str(ROOT / "budgets.json"), tmp])
        self.assertEqual(code, 2)
        self.assertIn("not an executable test binary", err.getvalue())


class TestSumMainTests(unittest.TestCase):
    """The whole check on a test-sum budget: three runs of DTests, whose class carries a 100 ms
    stall in every run (testD in runs 1 and 2, testE in run 3), and a skipped testF."""

    budgets = {"budgets": {
        "speech_service_test_ms": {"max": 30, "unit": "ms", "suite": "VaporMacSpeechServiceTests", "measure": "test-sum"},
        "speech_service_test_overhead_ms": {"max": 250, "unit": "ms", "suite": "VaporMacSpeechServiceTests"},
    }}
    listing = ["DTests/testD", "DTests/testE", "DTests/testF"]

    @staticmethod
    def log(tests):
        """A run's log: ("DTests.testX", "passed" or "skipped", ms) per test, the class total, the summary."""
        lines = [f"Test Case '{name}' {result} ({ms / 1000:.3f} seconds)" for name, result, ms in tests]
        total = sum(ms for _, _, ms in tests) / 1000
        lines += [f"Test Suite 'DTests' passed at x", f"\t Executed 3 tests, with 0 failures (0 unexpected) in {total:.3f} ({total:.3f}) seconds",
                  "Test Suite 'Selected tests' passed at x",
                  f"\t Executed 3 tests, with 1 test skipped and 0 failures (0 unexpected) in {total:.3f} ({total:.3f}) seconds"]
        return "\n".join(lines) + "\n"

    def stalled_runs(self):
        d, e = [110, 110, 10], [10, 10, 110]
        return [[("DTests.testD", "passed", d[i]), ("DTests.testE", "passed", e[i]), ("DTests.testF", "skipped", 2)] for i in range(3)]

    def main(self, runs, walls=(140.0, 150.0, 137.0)):
        """Run main() with the listing from a fake binary and each run's log and wall time given."""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "budgets.json"
            path.write_text(json.dumps(self.budgets), encoding="utf-8")
            binary = Path(tmp) / "VaporMacPackageTests.xctest"
            listing = "".join(f"VaporMacSpeechServiceTests.{name}\\n" for name in self.listing)
            binary.write_text(f"#!/bin/sh\nprintf '{listing}'\n")
            binary.chmod(binary.stat().st_mode | stat.S_IXUSR)
            logs = iter([(True, wall, self.log(tests), False) for tests, wall in zip(runs, walls)])
            saved = check_budgets.run_binary
            check_budgets.run_binary = lambda *_: next(logs)
            out = io.StringIO()
            env = os.environ.pop("GITHUB_STEP_SUMMARY", None)
            try:
                with contextlib.redirect_stdout(out):
                    code = check_budgets.main(["check-budgets.py", str(path), str(binary),
                                               "VaporMacSpeechServiceTests", "speech_service_test_ms"])
            finally:
                check_budgets.run_binary = saved
                if env is not None:
                    os.environ["GITHUB_STEP_SUMMARY"] = env
            return code, out.getvalue()

    def test_a_test_sum_budget_reads_each_tests_fastest_run(self):
        code, out = self.main(self.stalled_runs())
        self.assertEqual(code, 0, out)
        # testD 10 + testE 10 + the skipped testF 2, against a class sum of 122 in every run.
        self.assertIn("`speech_service_test_ms` is a test sum (each test's fastest run, summed over tests): 22 ms", out)
        self.assertIn("| `speech_service_test_ms` | **22 ms** |", out)
        self.assertIn("Class sum (each class's fastest run): 122 ms", out)
        # The overhead is the class-sum one for both measures: the smallest wall minus class sum.
        self.assertIn("Overhead (smallest run): 15 ms", out)
        self.assertIn("| `speech_service_test_overhead_ms` | **15 ms** |", out)

    def test_a_test_without_a_time_in_one_run_fails_the_check(self):
        runs = self.stalled_runs()
        runs[1] = runs[1][1:]
        code, out = self.main(runs)
        self.assertEqual(code, 1, out)
        self.assertIn("| per-test times | **no per-test time in every run for DTests.testD** | | | FAIL |", out)

    def test_a_test_without_a_time_in_any_run_fails_the_check(self):
        code, out = self.main([tests[1:] for tests in self.stalled_runs()])
        self.assertEqual(code, 1, out)
        self.assertIn("| per-test times | **no per-test time in every run for DTests.testD** | | | FAIL |", out)

    def test_a_time_for_an_unlisted_test_in_place_of_a_listed_one_fails_the_check(self):
        runs = [[("DTests.testG" if name == "DTests.testD" else name, result, ms) for name, result, ms in tests]
                for tests in self.stalled_runs()]
        code, out = self.main(runs)
        self.assertEqual(code, 1, out)
        self.assertIn("no per-test time in every run for DTests.testD; per-test times for tests not in the listing: DTests.testG", out)


if __name__ == "__main__":
    unittest.main()
