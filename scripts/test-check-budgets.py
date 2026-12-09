#!/usr/bin/env python3
"""The Linux test-time budget: three runs, class-sum and wall figures, and what fails a run."""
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

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("check_budgets", ROOT / "scripts/check-budgets.py")
check_budgets = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_budgets)

BUDGETS = json.loads((ROOT / "budgets.json").read_text(encoding="utf-8"))
CLASS_SUM_MAX = BUDGETS["budgets"]["core_test_ms"]["max"]
WALL_MAX = BUDGETS["budgets"]["core_test_wall_ms"]["max"]
RECORDED = json.loads((ROOT / "scripts/fixtures/core-test-classes.json").read_text(encoding="utf-8"))


def log_for(times_ms, executed=None, failures=0):
    """An XCTest log with one result per class (ms) and the 'Selected tests' summary."""
    lines = ["Test Suite 'Selected tests' started at 2026-12-09 00:00:00.000"]
    for name, ms in times_ms.items():
        lines += [f"Test Suite '{name}' passed at 2026-12-09 00:00:00.000",
                  f"\t Executed 1 test, with 0 failures (0 unexpected) in {ms / 1000:.3f} ({ms / 1000:.3f}) seconds"]
    count = len(times_ms) if executed is None else executed
    lines += ["Test Suite 'Selected tests' passed at 2026-12-09 00:00:01.000",
              f"\t Executed {count} tests, with {failures} failures (0 unexpected) in 1.0 (1.0) seconds"]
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
        class_sum, wall, _ = check_budgets.figures(self.runs(), classes_of(RECORDED["runs"][0]["classes"]))
        self.assertLessEqual(class_sum, CLASS_SUM_MAX)
        self.assertLessEqual(wall, WALL_MAX)

    def test_a_300_ms_regression_in_one_class_fails_the_class_sum(self):
        name = "ComposerTextTransformTests"
        class_sum, _, _ = check_budgets.figures(self.runs({name: 300}), classes_of(RECORDED["runs"][0]["classes"]))
        self.assertGreater(class_sum, CLASS_SUM_MAX)

    def test_runner_stalls_in_different_classes_do_not_count(self):
        names = list(RECORDED["runs"][0]["classes"])
        clean, _, _ = check_budgets.figures(self.runs(), classes_of(names))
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
        class_sum, _, _ = check_budgets.figures(stalled, classes_of(names))
        self.assertEqual(class_sum, clean)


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

    def test_a_budget_belongs_to_the_run_its_suite_names(self):
        budgets = {"budgets": {
            "core_test_ms": {"max": 1100, "unit": "ms", "goal": 800},
            "reducer_event_us_p99": {"max": 35, "unit": "us", "goal": 20},
            "speech_test_ms": {"max": 500, "unit": "ms", "goal": 300, "suite": "VaporMacSpeechTests"},
        }}
        self.assertEqual(list(check_budgets.suite_budgets(budgets)), ["core_test_ms", "reducer_event_us_p99"])
        self.assertEqual(list(check_budgets.suite_budgets(budgets, "VaporMacSpeechTests")), ["speech_test_ms"])
        self.assertEqual(check_budgets.wall_key("speech_test_ms"), "speech_test_wall_ms")

    def test_over_and_missing_budgets_fail_and_the_core_ones_are_not_marked_for_ratcheting(self):
        core = {"budgets": {k: BUDGETS["budgets"][k] for k in ("core_test_ms", "core_test_wall_ms")}}
        rows, failed = check_budgets.budget_rows(core, {"core_test_ms": CLASS_SUM_MAX + 1.0, "core_test_wall_ms": 100.0})
        self.assertTrue(failed)
        self.assertIn("FAIL", rows[0])
        rows, failed = check_budgets.budget_rows(core, {"core_test_ms": 100.0})
        self.assertTrue(failed)
        self.assertIn("MISSING", rows[1])
        rows, failed = check_budgets.budget_rows(core, {"core_test_ms": 100.0, "core_test_wall_ms": 100.0})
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
    def main(self, *args, executed=2):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "VaporMacPackageTests.xctest"
            binary.write_text(FAKE_BINARY.replace("EXECUTED", str(executed)))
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
        self.assertEqual(sorted(speech), ["speech_test_ms", "speech_test_wall_ms"])
        self.assertFalse(set(speech) & set(check_budgets.suite_budgets(BUDGETS)))

    def test_a_bundle_directory_gets_a_message(self):
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                code = check_budgets.main(["check-budgets.py", str(ROOT / "budgets.json"), tmp])
        self.assertEqual(code, 2)
        self.assertIn("not an executable test binary", err.getvalue())


if __name__ == "__main__":
    unittest.main()
