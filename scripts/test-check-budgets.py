#!/usr/bin/env python3
"""The core_test_ms decision: time again only when over, judge the fastest, fail on any test failure."""
import importlib.util
import json
import re
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("check_budgets", ROOT / "scripts/check-budgets.py")
check_budgets = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_budgets)

BUDGETS = json.loads((ROOT / "budgets.json").read_text(encoding="utf-8"))
MAX_MS = BUDGETS["budgets"]["core_test_ms"]["max"]
# The slowest reading of the span on the slowest runner class seen when the limit was set.
SLOWEST_MS = 1001


def runs(*results):
    """A fake suite that returns the given (passed, elapsed_ms) results in order."""
    pending = list(results)
    calls = []

    def run_once():
        passed, ms = pending.pop(0)
        calls.append(ms)
        return passed, ms, f"run {len(calls)}\n"

    return run_once, calls


def decide(*results):
    run_once, calls = runs(*results)
    readings, failed_log = check_budgets.time_runs(run_once, MAX_MS)
    return check_budgets.judge_runs(readings, failed_log, MAX_MS), calls


class CoreTestDecisionTests(unittest.TestCase):
    def test_a_run_within_the_budget_is_timed_once(self):
        self.assertEqual(decide((True, 900)), (True, [900]))

    def test_all_three_runs_over_the_budget_fail(self):
        self.assertEqual(decide((True, MAX_MS + 100), (True, MAX_MS + 200), (True, MAX_MS + 1)), (False, [MAX_MS + 100, MAX_MS + 200, MAX_MS + 1]))

    def test_one_run_under_the_budget_passes_and_stops_the_retries(self):
        self.assertEqual(decide((True, MAX_MS + 200), (True, MAX_MS - 400), (True, 9999)), (True, [MAX_MS + 200, MAX_MS - 400]))

    def test_a_run_at_the_budget_passes(self):
        self.assertEqual(decide((True, MAX_MS)), (True, [MAX_MS]))

    def test_a_test_failure_fails_regardless_of_time(self):
        self.assertEqual(decide((False, 900)), (False, [900]))
        self.assertEqual(decide((True, MAX_MS + 200), (False, 600)), (False, [MAX_MS + 200, 600]))

    def test_the_failing_runs_log_is_kept(self):
        run_once, _ = runs((True, MAX_MS + 200), (False, 600))
        _, failed_log = check_budgets.time_runs(run_once, MAX_MS)
        self.assertEqual(failed_log, "run 2\n")

    def test_the_fastest_reading_goes_in_the_table(self):
        budgets = {"budgets": {"core_test_ms": {"max": MAX_MS, "unit": "ms", "goal": 800}}}
        rows, failed = check_budgets.budget_rows(budgets, {"core_test_ms": MAX_MS + 1.0})
        self.assertTrue(failed)
        self.assertIn("FAIL", rows[0])
        rows, failed = check_budgets.budget_rows(budgets, {})
        self.assertTrue(failed)
        self.assertIn("MISSING", rows[0])

    def test_a_700_ms_regression_on_the_slowest_runner_fails(self):
        slow = SLOWEST_MS + 700
        self.assertEqual(decide((True, slow), (True, slow), (True, slow)), (False, [slow, slow, slow]))

    def test_the_core_budget_is_not_marked_for_ratcheting(self):
        rows, failed = check_budgets.budget_rows(
            {"budgets": {"core_test_ms": BUDGETS["budgets"]["core_test_ms"]}}, {"core_test_ms": 600.0}
        )
        self.assertFalse(failed)
        self.assertIn("| OK |", rows[0])
        rows, _ = check_budgets.budget_rows(
            {"budgets": {"x": {"max": 100, "unit": "us", "goal": 50}}}, {"x": 10.0}
        )
        self.assertIn("RATCHET", rows[0])

    def test_discovery_keeps_only_the_core_suite(self):
        listing = (
            "VaporMacCoreTests.AccountOnboardingTests/testA\n"
            "VaporMacCoreTests.AccountOnboardingTests/testB\n"
            "VaporMacSpeechTests.SpeechControlTests/testC\n"
            "VaporMacCoreTests.WireContractTests/testD\n"
        )
        self.assertEqual(
            check_budgets.suite_classes(listing),
            ["VaporMacCoreTests.AccountOnboardingTests", "VaporMacCoreTests.WireContractTests"],
        )


    def test_each_linux_test_target_is_timed_alone(self):
        manifest = (ROOT / "Package@swift-6.0.swift").read_text(encoding="utf-8")
        targets = re.findall(r'\.testTarget\(name: "([A-Za-z0-9_]+)"', manifest)
        self.assertIn("VaporMacCoreTests", targets)
        self.assertIn("VaporMacSpeechTests", targets)
        listing = "".join(f"{t}.SomeTests/testA\n{t}.OtherTests/testB\n" for t in targets)
        for target in targets:
            self.assertEqual(
                check_budgets.suite_classes(listing, target),
                [f"{target}.OtherTests", f"{target}.SomeTests"],
            )

    def test_a_budget_belongs_to_the_run_its_suite_names(self):
        budgets = {"budgets": {
            "core_test_ms": {"max": 1500, "unit": "ms", "goal": 800},
            "reducer_event_us_p99": {"max": 35, "unit": "us", "goal": 20},
            "speech_test_ms": {"max": 500, "unit": "ms", "goal": 300, "suite": "VaporMacSpeechTests"},
        }}
        self.assertEqual(list(check_budgets.suite_budgets(budgets)), ["core_test_ms", "reducer_event_us_p99"])
        self.assertEqual(list(check_budgets.suite_budgets(budgets, "VaporMacSpeechTests")), ["speech_test_ms"])
        rows, failed = check_budgets.budget_rows(budgets, {"speech_test_ms": 200.0}, "VaporMacSpeechTests")
        self.assertFalse(failed)
        self.assertEqual(len(rows), 1)
    def test_the_speech_budget_is_judged_only_by_the_speech_run(self):
        self.assertIn("speech_test_ms", check_budgets.suite_budgets(BUDGETS, "VaporMacSpeechTests"))
        self.assertNotIn("speech_test_ms", check_budgets.suite_budgets(BUDGETS))
        self.assertEqual(list(check_budgets.suite_budgets(BUDGETS, "VaporMacSpeechTests")), ["speech_test_ms"])


if __name__ == "__main__":
    unittest.main()
