#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""No window, display link or live sessions are needed for this check."""

import copy
import runpy
import unittest
from pathlib import Path

report = runpy.run_path(str(Path(__file__).with_name("scroll-report.py")))["report"]


def fixture(hz=60):
    n = 2 * hz
    single = {"visibleThroughout": True, "measuredIntervalsMs": [1000 / hz] * n, "mainThreadMs": [2] * n}
    positions = [min(i, n - i) * 1440 / n for i in range(n + 1)]
    single.update(positions=positions, scrollPointsTraversed=1440)
    return dict(eligible=True, requestedHz=hz, maximumDisplayHz=hz, visibleThroughout=True,
                rows=100, headlineUpdates=16, lateThresholdMs=1500 / hz, scrollPointsTraversed=5760,
                measuredIntervalsMs=single["measuredIntervalsMs"] * 3, mainThreadMs=[2] * (3 * n),
                updateSampleIndices=[2 * n + (i * n + 15) // 16 - 1 for i in range(1, 17)],
                menu=dict(single, links=0), linkedMenu=dict(single, links=15))


class ReportTests(unittest.TestCase):
    def test_slow_suite_cannot_hide_a_clean_fresh_process_or_move_the_first_sample(self):
        sample = fixture()
        sample["freshProcess"] = copy.deepcopy(sample)
        sample["measuredIntervalsMs"][0] = 102
        sample["mainThreadMs"][0] = 18
        sample["measuredIntervalsMs"][119] = 25  # Exactly one and a half frames is on time.
        sample["measuredIntervalsMs"][120] = 26
        text = report([sample], require_pair=True)
        self.assertIn("| Suite | First | 1 | 1/120 | 1 |", text)
        self.assertIn("| Suite | Return | 1 | 1/120 | 0 |", text)
        self.assertIn("| Fresh | First | 0 | 0/120 | 0 |", text)
        self.assertIn("102.00", text)

    def test_update_cost_is_the_interval_after_the_move_even_on_a_fast_display(self):
        sample = fixture(120)
        i = sample["updateSampleIndices"][0]
        sample["measuredIntervalsMs"][i] = 12.51
        sample["mainThreadMs"][i] = 8.34
        sample["measuredIntervalsMs"][i + 1] = 13
        text = report([sample])
        self.assertIn("| Suite | Updating | 1 | 2/240 | 1 |", text)
        self.assertIn("| Suite | On edit | 1 | 1/16 | 1 |", text)
        self.assertIn("12.50 ms", text)

    def test_summary_retains_outliers_and_skips_optional_probes_explicitly(self):
        samples = [fixture() for _ in range(3)]
        for r, worst in zip(samples, [30, 40, 900]):
            r["menu"]["measuredIntervalsMs"] = [worst] + [16] * 119
        text = report(samples)
        self.assertIn("| Suite | Menu | 3 | 3/360 | 0 |", text)
        self.assertIn("| 40.00 | 900.00 |", text)
        self.assertIn("0/3", text)
        self.assertNotIn("| Fresh | First", text)
        self.assertIn("No eligible display", report([dict(eligible=False)], require_pair=True))

    def test_live_and_stress_mission_passes_have_separate_denominators(self):
        one = fixture()
        one["mixed"] = dict(sessionRows=100, missionRows=16, callbackMs=[30] * 120, mainThreadMs=[5] * 120)
        one["trackedMixed"] = dict(sessionRows=84, missionRows=16, callbackMs=[15] * 120, mainThreadMs=[5] * 120)
        text = report([fixture(), one])
        self.assertIn("| Suite | 100 sessions + 16 Missions | 1 | 120/120 |", text)
        self.assertIn("| Suite | 84 sessions + 16 Missions | 0 | 0/120 |", text)
        self.assertIn("1/2", text)

    def test_other_rates_follow_the_display_link_cap_and_variable_edit_stride(self):
        sample = fixture(120)
        sample["maximumDisplayHz"] = 144
        self.assertIn("120 Hz requested", report([sample]))
        self.assertIn("| Suite | On edit | 0 | 0/16", report([fixture(75)]))

    def test_stationary_or_truncated_menu_cannot_post_a_faster_result(self):
        for key in ("menu", "linkedMenu"):
            for changes in (dict(scrollPointsTraversed=0), dict(positions=[0] * 121),
                            dict(positions=[0]), dict(documentHeights=[1000] * 120),
                            dict(afterInput=[0] * 119), dict(positions=list(range(121)))):
                sample = fixture()
                sample[key].update(changes)
                with self.subTest(key=key, fields=list(changes)), self.assertRaises(ValueError):
                    report([sample])

    def test_incomplete_or_mixed_work_does_not_become_a_faster_result(self):
        for changes in (dict(visibleThroughout=False), dict(requestedHz=30),
                        dict(updateSampleIndices=[247] * 16), dict(rows=10),
                        dict(mainThreadMs=[0]), dict(measuredIntervalsMs=[float("nan")] * 360),
                        dict(menu={"visibleThroughout": False}), dict(linkedMenu=None),
                        dict(trackedMixed={"callbackMs": []}), dict(freshProcess=dict(eligible=False))):
            with self.subTest(keys=list(changes)), self.assertRaises(ValueError):
                report([dict(fixture(), **changes)])
        for samples in ([fixture(60), fixture(120)], [dict(fixture(), freshProcess=fixture(120))],
                        [fixture(), dict(eligible=False)]):
            with self.assertRaises(ValueError):
                report(samples)
        with self.assertRaises(ValueError):
            report([fixture()], require_pair=True)


if __name__ == "__main__":
    unittest.main()
