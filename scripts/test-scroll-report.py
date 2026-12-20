#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""No window, display link or live sessions are needed for this check."""

import copy
import json
import os
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

report = runpy.run_path(str(Path(__file__).with_name("scroll-report.py")))["report"]


class DisplayBuildTests(unittest.TestCase):
    def test_all_macos_test_routes_keep_the_session_boundary_without_caller_credentials(self):
        launcher = runpy.run_path(str(Path(__file__).with_name("run-xctest.py")))
        runner = Path(__file__).with_name("check-apple.sh").read_text()
        self.assertEqual(runner.count("scripts/run-xctest.py"), 4)
        self.assertNotIn("xcrun xctest", runner)
        self.assertNotIn('"xcrun", "xctest"', runner)
        self.assertIn("scripts/run-scroll-test.py", runner)
        with tempfile.TemporaryDirectory() as folder:
            bundle = Path(folder) / "Derived Data/VaporMacCoreTests.xctest"
            executable = bundle / "Contents/MacOS" / bundle.stem
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b"fixture")
            executable.chmod(0o700)
            inputs = dict(HOME=folder, TMPDIR=folder, CFFIXED_USER_HOME=folder,
                          DO_NOT_TRACK="1", VAPOR_TELEMETRY_DISABLED="1",
                          VAPOR_MAC_STATE_PATH="synthetic.json", VAPOR_MAC_LOG_PATH="synthetic.jsonl",
                          VAPOR_MAC_PENDING_DISPATCHES_PATH="dispatches.json", VAPOR_MAC_MARKS_PATH="marks.json",
                          VAPOR_SCROLL_RECEIPT="test.json",
                          VAPOR_READER_WORK="1", GITHUB_ACTIONS="true", RUNNER_OS="macOS")
            unrelated = dict(VAPOR_AUTH_TOKEN="fixture", NEW_KEY="fixture", GITHUB_TOKEN="fixture",
                             DYLD_INSERT_LIBRARIES="fixture", VAPOR_TEST_FUTURE_PASSWORD="fixture")
            for key in (None, "VAPOR_ACCOUNT_ID", "VAPOR_SESSION_ID", "VAPOR_TASK_ID",
                        "VAPOR_SESSION_TOKEN", "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL"):
                for selector in ([], ["-XCTest", "VaporMacCoreTests.Selection"]):
                    env = dict(inputs, **unrelated)
                    expected = inputs.copy()
                    if key:
                        env[key] = "fixture"
                        expected[key] = ""
                    with self.subTest(key=key, selected=bool(selector)), mock.patch.dict(os.environ, env, clear=True), \
                            mock.patch("os.execve") as execute:
                        launcher["run"]([*selector, str(bundle)])
                        execute.assert_called_once_with(
                            "/usr/bin/xcrun", ["xcrun", "xctest", *selector, str(bundle.resolve())], expected)
                        self.assertEqual(dict(os.environ), env)
            with self.assertRaises(SystemExit):
                launcher["run"](["-XCTest", "case", "/Applications/Vapor.app"])

    def test_missing_test_bundle_never_reaches_the_child(self):
        launch = runpy.run_path(str(Path(__file__).with_name("run-scroll-test.py")))["run"]
        with tempfile.TemporaryDirectory() as folder, mock.patch("subprocess.check_output") as find, \
                mock.patch("subprocess.run") as process:
            products = Path(folder)
            sparkle = products / "PackageFrameworks/Sparkle.framework/Versions/B/Sparkle"
            sparkle.parent.mkdir(parents=True)
            sparkle.touch()
            executable = products / "VaporAppTests.xctest/Contents/MacOS/VaporAppTests"
            executable.parent.mkdir(parents=True)
            for shape in ("missing", "empty", "not executable"):
                with self.subTest(shape=shape):
                    if shape != "missing":
                        executable.write_bytes(b"" if shape == "empty" else b"fixture")
                        executable.chmod(0o700 if shape == "empty" else 0o600)
                    with self.assertRaisesRegex(SystemExit, "VaporAppTests"):
                        launch(products, "VaporAppTests.Synthetic")
            find.assert_not_called()
            process.assert_not_called()

    def test_release_launcher_uses_the_resolved_tool_and_only_the_verified_framework_directory(self):
        launch = runpy.run_path(str(Path(__file__).with_name("run-scroll-test.py")))["run"]
        selector = "VaporAppTests.DisplayScrollTests/testVisibleSessionListAtDisplayRate"
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.dict(os.environ, clear=True, DYLD_FRAMEWORK_PATH="prior", VAPOR_SCROLL_RECEIPT="run-2.json",
                                VAPOR_SESSION_TOKEN="fixture", VAPOR_SESSION_LINK_CREDENTIAL="fixture",
                                VAPOR_SESSION_CREDENTIAL="fixture", VAPOR_SESSION_ID="fixture",
                                UNRELATED="fixture", DEVELOPER_DIR="Xcode"), \
                mock.patch("subprocess.check_output", return_value="/Xcode/bin/xctest\n") as find, \
                mock.patch("subprocess.run") as process:
            products = Path(folder) / "Build Products"
            frameworks = products / "PackageFrameworks"
            with self.assertRaisesRegex(SystemExit, "Sparkle"):
                launch(products, selector)
            process.assert_not_called()
            binary = frameworks / "Sparkle.framework/Versions/B/Sparkle"
            binary.parent.mkdir(parents=True)
            binary.touch()
            executable = products / "VaporAppTests.xctest/Contents/MacOS/VaporAppTests"
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b"fixture")
            executable.chmod(0o700)
            launch(products, selector)
            expected = dict(DEVELOPER_DIR="Xcode", VAPOR_SCROLL_RECEIPT="run-2.json",
                            VAPOR_SESSION_ID="", VAPOR_SESSION_CREDENTIAL="",
                            VAPOR_SESSION_LINK_CREDENTIAL="", VAPOR_SESSION_TOKEN="")
            find.assert_called_once_with(["xcrun", "--find", "xctest"], env=expected, text=True, timeout=12)
            process.assert_called_once_with(
                ["/Xcode/bin/xctest", "-XCTest", selector, str(products / "VaporAppTests.xctest")],
                env=dict(expected, DYLD_FRAMEWORK_PATH=str(frameworks)), check=True, timeout=150)
            self.assertEqual(os.environ["DYLD_FRAMEWORK_PATH"], "prior")
            self.assertEqual(os.environ["VAPOR_SESSION_TOKEN"], "fixture")

    @unittest.skipUnless(sys.platform == "darwin", "The app targets are declared on macOS.")
    def test_measurement_manifest_only_replaces_test_targets_and_leaves_no_cached_override(self):
        root = Path(__file__).resolve().parents[1]

        def manifest(*options):
            return json.loads(subprocess.check_output(
                ["xcrun", "swift", "package", *options, "dump-package"], cwd=root, timeout=60))

        ordinary = manifest()
        measured = manifest("-Xbuild-tools-swiftc", "-DVAPOR_SCROLL_MEASUREMENT")
        self.assertEqual(manifest(), ordinary)
        tests = {t["name"]: t for t in ordinary["targets"] if t["type"] == "test"}
        self.assertIn("VaporMacCoreTests", tests)
        app = tests["VaporAppTests"]
        self.assertIsNone(app.get("path"))
        self.assertIn("MediaFixtures", [r["path"] for r in app["resources"]])
        expected = [t for t in ordinary["targets"] if t["type"] != "test"]
        expected.append(dict(app, path="Tests/VaporAppTests/Scroll", resources=[]))
        self.assertEqual(measured, dict(ordinary, targets=expected))

    def test_only_a_filtered_release_scroll_run_builds_the_measurement_sources(self):
        visible = "VaporAppTests.DisplayScrollTests/testVisibleSessionListAtDisplayRate"
        reader = "VaporAppTests.ReaderDisplayPassTests"
        focused = "-c release --build-tests -Xbuild-tools-swiftc -DVAPOR_SCROLL_MEASUREMENT"
        with tempfile.TemporaryDirectory() as folder:
            scripts = Path(folder) / "scripts"
            scripts.mkdir()
            runner = scripts / "check-apple.sh"
            runner.write_bytes(Path(__file__).with_name(runner.name).read_bytes())
            # Stop before resolving packages or starting XCTest, including on a Mac.
            (scripts / "apple-toolchain.sh").write_text('vapor_swift_test_build() { echo "$*"; exit 37; }\n')
            env = dict(os.environ, VAPOR_SCROLL_RECEIPT=str(Path(folder) / "scroll.json"))
            for arguments, expected in [
                (["release", visible], focused),
                (["release", reader], focused),
                (["release", reader + "/testWheelVisitsTheSameExtentAtEveryDisplayRate"], focused),
                (["debug", visible], "-c debug --build-tests"),
                ([], "-c debug --build-tests"),
                (["release"], "-c release --build-tests"),
                (["release", "VaporAppTests"], "-c release --build-tests"),
                (["release", reader + "Other"], "-c release --build-tests"),
                (["release", "VaporMLTests.DisplayScrollTests"], "-c release --build-tests"),
            ]:
                with self.subTest(arguments=arguments):
                    run = subprocess.run(["bash", runner, *arguments], env=env, text=True,
                                         capture_output=True, timeout=10)
                    self.assertEqual(run.returncode, 37, run.stderr)
                    self.assertEqual(run.stdout.strip(), expected)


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
    def with_targets(self, hz=120):
        sample = fixture(hz)
        sample["configuration"] = "release"
        for scope in (sample, sample["menu"], sample["linkedMenu"]):
            n = len(scope["mainThreadMs"])
            scope.update(targetLeadMs=[6] * n, moveCostMs=[1] * n)
        return sample

    def with_reader(self, hz=120, idle=None):
        sample = self.with_targets(hz)
        n, start = 2 * hz, 4
        idle = idle or hz
        pos = [min(i, n - i) * 720 // n for i in range(n + 1)]
        sample["readerVersion"] = 1
        sample["reader"] = dict(
            visibleThroughout=True, presentationMeasured=False, requestedHz=hz, targetHz=120,
            idleHz=idle, idleIntervalsMs=[1000 / idle] * 24, rows=100, links=9,
            deadlineStatus="estimate" if idle == hz == 120 else "unscored",
            firstWheelIndex=start, measuredIntervalsMs=[1000 / hz] * (start + n),
            mainThreadMs=[2] * (start + n), targetLeadMs=[6] * (start + n), moveCostMs=[1] * (start + n),
            selectionCostMs=.8, replyCostMs=[.4] * 17, wheelCostMs=[.2] * n,
            wheelReplyIndices=[(i * n + 15) // 16 - 1 for i in range(1, 17)],
            positions=pos, afterInput=pos[1:], documentHeights=[900] * (n + 1), gridPositions=[0] * (n + 1),
            scrollPointsTraversed=720)
        return sample

    def test_isolated_release_reports_every_reader_without_scoring_a_slow_display(self):
        samples = [self.with_reader(60) for _ in range(3)]
        samples[0]["reader"]["measuredIntervalsMs"][0] = 210
        text = report(samples, isolated_release=True)
        self.assertIn("| Isolated | Reader from selection | 1 | 1/372 |", text)
        self.assertIn("| Isolated | Reader wheel and reply | 48 |", text)
        self.assertIn("| Isolated 3 | 60.00 |", text)
        self.assertEqual(text.count("| Unscored |"), 3)
        self.assertIn("Presentation was not measured", text)
        self.assertNotIn("Fresh runs cover", text)
        self.assertNotIn("Suite", text)

    def test_isolated_release_rejects_missing_or_mixed_measurements(self):
        sample = self.with_reader()
        for invalid in (dict(sample, configuration="debug"), self.with_targets(),
                        dict(eligible=False, maximumDisplayHz=0), dict(sample, freshProcess=sample)):
            with self.assertRaisesRegex(ValueError, "isolated Release"):
                report([invalid], isolated_release=True)
        damaged = copy.deepcopy(sample)
        damaged["reader"]["measuredIntervalsMs"].pop()
        with self.assertRaises(ValueError):
            report([sample, damaged], isolated_release=True)

    def test_reader_pairs_each_live_reply_with_its_wheel_and_keeps_layout_delay(self):
        sample = self.with_reader()
        sample["freshProcess"] = copy.deepcopy(sample)
        reader = sample["reader"]
        i = reader["firstWheelIndex"] + reader["wheelReplyIndices"][0]
        reader["moveCostMs"][i] = 6
        reader["targetLeadMs"][0] = -1
        reader["measuredIntervalsMs"][i] = 18
        text = report([sample], require_pair=True)
        self.assertIn("| Suite | Reader from selection | 244 | 1 | 1 | 0 |", text)
        self.assertIn("| Suite | Reader wheel and reply | 16 | 0 | 1 | 0 |", text)
        self.assertIn("| Suite 1 | 120.00 | 0.80 | 0.40 | 33.33 | 0.20 | 0.40 | 2/244 |", text)
        self.assertIn("| Fresh 1 | 120.00 | 0.80 | 0.40 | 33.33 | 0.20 | 0.40 | 0/244 |", text)
        self.assertIn("Presentation was not measured", text)
        self.assertEqual(report([sample], require_pair=True), text)

    def test_slow_reader_cadence_keeps_diagnostics_without_a_120_hz_result(self):
        for sample in (self.with_reader(59), self.with_reader(60), self.with_reader(120, idle=60)):
            self.assertIn("| Unscored |", report([sample]))
            sample["reader"]["deadlineStatus"] = "estimate"
            with self.assertRaisesRegex(ValueError, "reader deadline status"):
                report([sample])
        self.assertNotIn("Reader wheel", report([self.with_targets()]))

    def test_reader_receipts_require_consistent_work_and_geometry(self):
        for field, value in (("firstWheelIndex", 1), ("idleHz", 110), ("targetHz", 60),
                             ("visibleThroughout", False), ("presentationMeasured", True),
                             ("links", 0), ("rows", 50), ("selectionCostMs", 2), ("scrollPointsTraversed", 0)):
            sample = self.with_reader()
            sample["reader"][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                report([sample])
        for field, value in (("positions", 0), ("documentHeights", 950), ("gridPositions", 12),
                             ("afterInput", -2), ("wheelReplyIndices", 2), ("wheelCostMs", 3),
                             ("replyCostMs", .9), ("idleIntervalsMs", 0), ("targetLeadMs", True)):
            sample = self.with_reader()
            sample["reader"][field][1] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                report([sample])
        sample = self.with_reader()
        # Even a monotone, round-trip sweep can cover too little ground.
        reader = sample["reader"]
        reader["positions"] = [x * .75 for x in reader["positions"]]
        reader["afterInput"] = reader["positions"][1:]
        reader["scrollPointsTraversed"] *= .75
        with self.assertRaisesRegex(ValueError, "reader continuity"):
            report([sample])
        sample = self.with_reader()
        del sample["reader"]
        with self.assertRaisesRegex(ValueError, "visible reader"):
            report([sample])
        with self.assertRaisesRegex(ValueError, "mixed reader coverage"):
            report([self.with_targets(), self.with_reader()])

    def test_a_late_start_is_distinct_from_a_slow_move_and_work_after_return(self):
        sample = self.with_targets()
        sample["freshProcess"] = copy.deepcopy(sample)
        # A late callback can follow a move that returned before its target.
        sample["measuredIntervalsMs"][0] = 23
        sample["targetLeadMs"][1] = -1
        sample["moveCostMs"][2] = 6
        sample["moveCostMs"][3] = 6.5
        sample["moveCostMs"][sample["updateSampleIndices"][0]] = 8
        sample["linkedMenu"]["targetLeadMs"][-1] = 0
        text = report([sample], require_pair=True)
        self.assertIn("release", text)
        self.assertIn("| Suite | First | 240 | 1 | 2 | 1 |", text)
        self.assertIn("| Suite | On edit | 16 | 0 | 1 | 0 |", text)
        self.assertIn("| Suite | Menu with links | 240 | 1 | 0 | 0 |", text)
        self.assertIn("| Fresh | First | 240 | 0 | 0 | 0 |", text)
        self.assertIn("presentation", text)

    def test_no_partial_or_incompatible_target_reports(self):
        for bad in (None, True, float("nan"), float("inf"), [], "2"):
            sample = self.with_targets()
            sample["menu"]["targetLeadMs"][1] = bad
            with self.assertRaisesRegex(ValueError, "targetLeadMs"):
                report([sample])
        for bad in (-1, False, float("inf"), float("nan")):
            sample = self.with_targets()
            sample["moveCostMs"][0] = bad
            with self.assertRaisesRegex(ValueError, "moveCostMs"):
                report([sample])
        sample = self.with_targets()
        del sample["linkedMenu"]["targetLeadMs"]
        with self.assertRaisesRegex(ValueError, "targetLeadMs"):
            report([sample])
        sample = self.with_targets()
        sample["targetLeadMs"].pop()
        with self.assertRaisesRegex(ValueError, "targetLeadMs"):
            report([sample])
        sample = self.with_targets()
        with self.assertRaisesRegex(ValueError, "configuration"):
            report([sample, dict(sample, configuration="debug")])
        with self.assertRaisesRegex(ValueError, "configuration"):
            report([dict(sample, freshProcess=fixture(120))])
        with self.assertRaisesRegex(ValueError, "configuration"):
            report([dict(sample, configuration="custom")])
        del sample["configuration"]
        with self.assertRaisesRegex(ValueError, "configuration"):
            report([sample])
        self.assertNotIn("No time at entry", report([fixture()]))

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
