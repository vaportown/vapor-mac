#!/usr/bin/env python3
"""The core_test_ms decision: time again only when over, judge the fastest, fail on any test failure."""
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("check_budgets", ROOT / "scripts/check-budgets.py")
check_budgets = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_budgets)

MAX_MS = 3500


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
        self.assertEqual(decide((True, 1200)), (True, [1200]))

    def test_all_three_runs_over_the_budget_fail(self):
        self.assertEqual(decide((True, 3600), (True, 3700), (True, 3501)), (False, [3600, 3700, 3501]))

    def test_one_run_under_the_budget_passes_and_stops_the_retries(self):
        self.assertEqual(decide((True, 3700), (True, 3100), (True, 9999)), (True, [3700, 3100]))

    def test_a_run_at_the_budget_passes(self):
        self.assertEqual(decide((True, 3500)), (True, [3500]))

    def test_a_test_failure_fails_regardless_of_time(self):
        self.assertEqual(decide((False, 900)), (False, [900]))
        self.assertEqual(decide((True, 3700), (False, 1000)), (False, [3700, 1000]))

    def test_the_failing_runs_log_is_kept(self):
        run_once, _ = runs((True, 3700), (False, 1000))
        _, failed_log = check_budgets.time_runs(run_once, MAX_MS)
        self.assertEqual(failed_log, "run 2\n")

    def test_the_fastest_reading_goes_in_the_table(self):
        budgets = {"budgets": {"core_test_ms": {"max": MAX_MS, "unit": "ms", "goal": 1500}}}
        rows, failed = check_budgets.budget_rows(budgets, {"core_test_ms": 3501.0})
        self.assertTrue(failed)
        self.assertIn("FAIL", rows[0])
        rows, failed = check_budgets.budget_rows(budgets, {})
        self.assertTrue(failed)
        self.assertIn("MISSING", rows[0])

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


if __name__ == "__main__":
    unittest.main()
