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


def manifest_timeout():
    # SwiftPM recompiles Package.swift when the measurement flag changes.
    # Allow for a saturated local build host without changing CI or frame budgets.
    if not os.environ.get("CI") and os.getloadavg()[0] > 2 * (os.cpu_count() or 1):
        return 240
    return 60


class DisplayBuildTests(unittest.TestCase):
    def test_busy_build_host_only_extends_local_manifest_compilation(self):
        with mock.patch("os.cpu_count", return_value=8), mock.patch.dict(os.environ, clear=True):
            with mock.patch("os.getloadavg", return_value=(4, 3, 2)):
                self.assertEqual(manifest_timeout(), 60)
            with mock.patch("os.getloadavg", return_value=(32, 23, 20)):
                self.assertEqual(manifest_timeout(), 240)
                os.environ["CI"] = "true"
                self.assertEqual(manifest_timeout(), 60)

    @unittest.skipUnless(sys.platform == "darwin", "Scene checkpoints use the Mac app.")
    def test_release_excludes_the_debug_scene_checkpoints(self):
        # Release timing builds the shared fixture and frame driver. The
        # journey entry points require Debug-only accessibility helpers.
        app = Path(__file__).resolve().parents[1] / "Sources" / "VaporApp"
        sources = [app / f"SnapshotRenderer+{name}.swift" for name in ("Scene", "MenuScene", "ScenePaint")]
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-typecheck", *sources],
                       check=True, timeout=60)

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
                ["xcrun", "swift", "package", *options, "dump-package"], cwd=root, timeout=manifest_timeout()))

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

    def with_scenes(self, hz=120, idle=None):
        sample = self.with_reader(hz, idle)
        sample.update(sceneVersion=1, gridRenderer="compatibility")
        sample["reader"]["renderer"] = "compatibility"
        reader = copy.deepcopy(sample["reader"])
        count = 2 * hz + 2
        reader.update(renderer="retained", links=0, sourceLinks=9, origin="tail", chapterStartVerified=True,
                      latestReplyVerified=True, firstWheelIndex=2, chapterHeights=reader.pop("documentHeights"),
                      frameCostMs=[.1] * count, layerReflows=[7, 1] + [0] * (count - 2))
        for key in ("measuredIntervalsMs", "targetLeadMs", "moveCostMs", "mainThreadMs"):
            reader[key] = reader[key][:count]
        sample["sceneReader"] = reader
        actions = ["select", "mount", "type", "edit", "reply", "read"] + ["down"] * 12 + ["back"] * 12
        size = len(actions)
        sample["sceneWindow"] = dict(
            renderer="sessions-window", requestedHz=hz, targetHz=120, visibleThroughout=True,
            presentationMeasured=False, deadlineStatus=reader["deadlineStatus"],
            idleHz=reader["idleHz"], idleIntervalsMs=reader["idleIntervalsMs"].copy(),
            rows=100, icons=["avatar", "chip", "provider"], states=["launching", "needsYou"],
            activePulses=0, hostReads=1, submissions=0, editorReadyIndex=2, draftRenderedIndex=4,
            firstWheelIndex=6, actions=actions, positions=[60 + min(i, 24 - i) * 15 for i in range(25)],
            clipLagIndices=[1, 13, 24], selectionCostMs=.2, typingCostMs=.6, replyCostMs=.3,
            mainThreadMs=[2] * size, measuredIntervalsMs=[1000 / hz] * size,
            targetLeadMs=[6] * size, moveCostMs=[1] * size)
        return sample

    def test_separates_compatibility_retained_reader_and_real_window(self):
        sample = self.with_scenes()
        sample["freshProcess"] = copy.deepcopy(sample)
        window = sample["sceneWindow"]
        window["measuredIntervalsMs"][:7] = [100, 12, 9, 10, 6, 7, 18]
        window["measuredIntervalsMs"][18] = 14
        window["targetLeadMs"][0] = 0
        sample["sceneReader"]["moveCostMs"][1] = 7
        text = report([sample], require_pair=True)
        self.assertIn("Compatibility", text)
        self.assertIn("nine URLs", text)
        self.assertIn("| Suite | Retained wheel and reply | 16 |", text)
        self.assertIn("| Suite | Window to editor | 2 | 1 | 0 | 0 |", text)
        self.assertIn("| Suite | Window grid burst | 24 | 0 | 0 | 2 |", text)
        self.assertIn("| Suite 1 | 120.00 | 112.00 | 19.00 | 13.00 | 18.00 | 14.00 | 3/24 |", text)
        self.assertIn("| Fresh 1 | 120.00 | 16.67 | 16.67 | 16.67 |", text)
        self.assertIn("1/242", text)
        self.assertIn("1/30", text)
        self.assertIn("Presentation was not measured", text)
        self.assertNotIn("drawable outcomes", text)

    def test_window_opening_is_optional_and_the_offer_can_precede_the_frame(self):
        sample = self.with_scenes()
        self.assertNotIn("Opening the reader", report([sample]))
        trace = dict(mountedMs=1, frameAppliedMs=5, responseAppliedMs=6, offerReadMs=8, editorInstalledMs=10)
        sample["sceneWindow"]["readerOpening"] = trace
        self.assertIn("| Suite 1 | n/a | 1.00 | 5.00 | 6.00 | 8.00 | 10.00 |", report([sample]))
        trace.update(gridNarrowedMs=.5, offerReadMs=3)
        self.assertIn("| Suite 1 | 0.50 | 1.00 | 5.00 | 6.00 | 3.00 | 10.00 |", report([sample]))

    def test_opening_builders_charge_nested_work_once_and_stop_at_mount(self):
        sample = self.with_grid_document()
        legacy = copy.deepcopy(sample)
        times = ["select", "hostLayoutBegin", "sidebarBodyBegin", "sidebarContentBegin", "sidebarContentEnd",
                 "headerBodyBegin", "headerBodyEnd", "sidebarBodyEnd", "headerBodyBegin", "headerBodyEnd",
                 "mount", "headerBodyBegin", "headerBodyEnd", "hostLayoutEnd", "editor"]
        trace = dict(version=1, dropped=0, events=[dict(name=s, cpuMs=i / 10) for i, s in enumerate(times)])
        sample["sceneWindow"]["layoutTrace"] = trace
        self.assertIn("| Suite 1 | 0.90 | 0.20 | 0.40 | 0.30 |", report([sample]))
        old = copy.deepcopy(trace)
        old["events"] = [e for e in old["events"] if not e["name"].startswith(("headerBody", "sidebar"))]
        legacy["sceneWindow"]["layoutTrace"] = old
        self.assertNotIn("Window builders", report([legacy]))
        self.assertIn("| Suite 2 | n/a | n/a | n/a | n/a |", report([sample, legacy]))

    def test_opening_builders_omit_untrustworthy_intervals(self):
        sample = self.with_grid_document()
        names = ["select", "hostLayoutBegin", "headerBodyBegin", "headerBodyEnd",
                 "sidebarContentBegin", "sidebarContentEnd", "mount", "editor"]
        for key, value in (("dropped", 1), ("version", 2), ("name", "sidebarBodyEnd"),
                           ("cpuMs", -1), ("cpuMs", float("inf")), ("cpuMs", True), ("cpuMs", 0)):
            events = [dict(name=s, cpuMs=i / 10) for i, s in enumerate(names)]
            trace = dict(version=1, dropped=0, events=events)
            if key in trace:
                trace[key] = value
            else:
                events[3][key] = value
            sample["sceneWindow"]["layoutTrace"] = trace
            with self.subTest(key=key, value=value):
                self.assertNotIn("Window builders", report([sample]))
        events = [dict(name=s, cpuMs=i * 100) for i, s in enumerate(names)]
        sample["sceneWindow"]["layoutTrace"] = dict(version=1, dropped=0, events=events)
        self.assertNotIn("Window builders", report([sample]))

    def test_window_opening_rejects_incomplete_or_out_of_order_receipts(self):
        sample = self.with_scenes()
        trace = dict(mountedMs=1, frameAppliedMs=5, responseAppliedMs=6, offerReadMs=8, editorInstalledMs=10)
        for key, value in (("gridNarrowedMs", -1), ("mountedMs", 7), ("offerReadMs", 11),
                           ("responseAppliedMs", 4), ("editorInstalledMs", 20), ("frameAppliedMs", True),
                           ("responseAppliedMs", float("nan"))):
            sample["sceneWindow"]["readerOpening"] = {**trace, key: value}
            with self.subTest(key=key, value=value), self.assertRaisesRegex(ValueError, "reader opening"):
                report([sample])
        sample["sceneWindow"]["readerOpening"] = trace
        with self.assertRaisesRegex(ValueError, "mixed reader opening"):
            report([sample, self.with_scenes()])
        del trace["offerReadMs"]
        with self.assertRaisesRegex(ValueError, "reader opening times"):
            report([sample])

    def with_grid_document(self):
        sample = self.with_scenes()
        window = sample["sceneWindow"]
        window["readerOpening"] = dict(mountedMs=1, gridNarrowedMs=3, frameAppliedMs=5,
                                       responseAppliedMs=6, offerReadMs=8, editorInstalledMs=10)
        window["gridDocument"] = dict(
            mount=dict(root=dict(calls=1, cpuMs=.2), fit=dict(calls=0, cpuMs=0), layout=dict(calls=0, cpuMs=0)),
            narrow=dict(root=dict(calls=1, cpuMs=.3), fit=dict(calls=1, cpuMs=.4), layout=dict(calls=0, cpuMs=0)),
            editor=dict(root=dict(calls=2, cpuMs=.6), fit=dict(calls=1, cpuMs=.5), layout=dict(calls=1, cpuMs=.7)))
        return sample

    def test_grid_costs_follow_the_reader_clock_and_stop_at_the_first_editable_frame(self):
        sample = self.with_grid_document()
        window = sample["sceneWindow"]
        text = report([sample], isolated_release=True)
        self.assertIn("| Isolated 1 | mount | 1.00 | 1 | 0.20 | 0 | 0.00 | 0 | 0.00 | 0.20 |", text)
        self.assertIn("| Isolated 1 | narrow | 3.00 | 1 | 0.30 | 1 | 0.40 | 0 | 0.00 | 0.70 |", text)
        self.assertIn("| Isolated 1 | editor | 10.00 | 2 | 0.60 | 1 | 0.50 | 1 | 0.70 | 1.80 |", text)
        window["readerOpening"]["gridNarrowedMs"] = .5
        work = window["gridDocument"]
        work["narrow"], work["mount"] = work["mount"], work["narrow"]
        text = report([sample])
        self.assertLess(text.index("| Suite 1 | narrow |"), text.index("| Suite 1 | mount |"))
        window["readerOpening"]["gridNarrowedMs"] = 11
        del work["narrow"]
        self.assertNotIn("| Suite 1 | narrow |", report([sample]))
        del window["readerOpening"]["gridNarrowedMs"]
        legacy = copy.deepcopy(sample)
        del legacy["sceneWindow"]["gridDocument"]
        self.assertNotIn("Grid document work", report([legacy]))
        with self.assertRaisesRegex(ValueError, "mixed grid document"):
            report([sample, legacy])

    def test_window_host_costs_can_overlap_the_grid_but_must_fit_their_own_intervals(self):
        sample = self.with_grid_document()
        window = sample["sceneWindow"]
        host = window["windowHost"] = dict(
            mount=dict(constraints=dict(calls=1, cpuMs=.8), layout=dict(calls=0, cpuMs=0)),
            narrow=dict(constraints=dict(calls=1, cpuMs=.8), layout=dict(calls=1, cpuMs=1.8)),
            editor=dict(constraints=dict(calls=1, cpuMs=.8), layout=dict(calls=1, cpuMs=2.7)))
        text = report([sample], isolated_release=True)
        self.assertIn("| Isolated 1 | editor | 10.00 | 1 | 0.80 | 1 | 2.70 | 3.50 |", text)
        with self.assertRaisesRegex(ValueError, "mixed window host"):
            report([sample, self.with_grid_document()])
        host["narrow"]["layout"]["cpuMs"] = 2.2
        with self.assertRaisesRegex(ValueError, "window host interval"):
            report([sample])
        del host["narrow"]["constraints"]
        with self.assertRaisesRegex(ValueError, "window host stages"):
            report([sample])
        del window["gridDocument"]
        with self.assertRaisesRegex(ValueError, "window host without grid document"):
            report([sample])

    def with_opening_clocks(self):
        sample = self.with_grid_document()
        window = sample["sceneWindow"]
        # Match the hosted mount-to-narrow differences on 2026-12-27.
        # The host used 56 µs more than the display interval and 6 µs
        # less than the main-thread interval.
        window["windowHost"] = dict(
            mount=dict(constraints=dict(calls=1, cpuMs=.8), layout=dict(calls=0, cpuMs=0)),
            narrow=dict(constraints=dict(calls=1, cpuMs=.8), layout=dict(calls=1, cpuMs=2.056)),
            editor=dict(constraints=dict(calls=1, cpuMs=.8), layout=dict(calls=1, cpuMs=2.7)))
        window["layoutTrace"] = dict(version=1, dropped=0, events=[
            dict(name="select", cpuMs=0), dict(name="mount", cpuMs=.82),
            dict(name="hostLayoutBegin", cpuMs=1), dict(name="narrow", cpuMs=2.882),
            dict(name="hostLayoutEnd", cpuMs=3.2), dict(name="editor", cpuMs=3.99)])
        return sample

    def test_opening_checks_cpu_intervals_but_reports_display_times(self):
        sample = self.with_opening_clocks()
        window = sample["sceneWindow"]
        self.assertIn("| Suite 1 | narrow | 3.00 | 1 | 0.80 | 1 | 2.06 | 2.86 |", report([sample]))
        window["windowHost"]["narrow"]["layout"]["cpuMs"] = 2.113
        with self.assertRaisesRegex(ValueError, "window host interval"):
            report([sample])
        # The grid has 7 ms of elapsed time but only 1.108 ms of CPU left.
        window["windowHost"]["narrow"]["layout"]["cpuMs"] = 2.056
        window["gridDocument"]["editor"]["layout"]["cpuMs"] = .8
        with self.assertRaisesRegex(ValueError, "grid document interval"):
            report([sample])

    def test_opening_work_cannot_borrow_elapsed_time_from_an_earlier_interval(self):
        sample = self.with_opening_clocks()
        sample["sceneWindow"]["readerOpening"]["mountedMs"] = 2.9
        with self.assertRaisesRegex(ValueError, "grid document interval"):
            report([sample])

    def test_incomplete_or_inconsistent_cpu_trace_cannot_extend_a_display_interval(self):
        for index, key, value in [
                (None, "version", 2), (None, "dropped", 1), (None, "events", []),
                (0, "cpuMs", .01), (1, "name", "other"), (2, "name", "mount"),
                (2, "cpuMs", True), (2, "cpuMs", float("nan")), (2, "cpuMs", .1),
                (3, "cpuMs", 3.08), (5, "cpuMs", 5), (5, "name", "other")]:
            sample = self.with_opening_clocks()
            trace = sample["sceneWindow"]["layoutTrace"]
            entry = trace if index is None else trace["events"][index]
            entry[key] = value
            with self.subTest(index=index, key=key, value=value), self.assertRaisesRegex(
                    ValueError, "window host interval"):
                report([sample])

    def test_grid_cpu_must_fit_each_interval_even_when_total_cost_fits(self):
        for stamp, at in (("mountedMs", .1), ("gridNarrowedMs", 1.1)):
            sample = self.with_grid_document()
            sample["sceneWindow"]["readerOpening"][stamp] = at
            with self.subTest(stamp=stamp), self.assertRaisesRegex(ValueError, "grid document interval"):
                report([sample])

    def test_grid_document_rejects_missing_events_and_inconsistent_costs(self):
        for event, stage, key, value in [
                ("mount", "root", "calls", -1), ("mount", "root", "calls", True),
                ("mount", "fit", "cpuMs", .01), ("narrow", "root", "calls", 0),
                ("narrow", "root", "cpuMs", .1), ("narrow", "fit", "cpuMs", float("nan")),
                ("editor", "layout", "calls", 2), ("editor", "layout", "cpuMs", 3.1)]:
            sample = self.with_grid_document()
            sample["sceneWindow"]["gridDocument"][event][stage][key] = value
            with self.subTest(event=event, stage=stage, key=key, value=value), \
                    self.assertRaisesRegex(ValueError, "grid document"):
                report([sample])
        for path in (["readerOpening"], ["gridDocument", "narrow"], ["gridDocument", "editor", "fit"],
                     ["gridDocument", "mount", "layout", "cpuMs"]):
            sample = self.with_grid_document()
            parent = sample["sceneWindow"]
            for key in path[:-1]:
                parent = parent[key]
            del parent[path[-1]]
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "grid document"):
                report([sample])

    def with_presentations(self):
        sample = self.with_scenes(60)
        # The same revision can be redrawn. Completion order can differ from request order.
        frames = [dict(revision=revision, outcome="displayed", requestedAtMs=t, drawnAtMs=t + 3,
                       targetAtMs=t + 10, displayedAtMs=t + cost)
                  for revision, t, cost in ((3, 60, 18), (3, 30, 12), (8, 499, 30))]
        frames.extend(dict(revision=rev, outcome=outcome, requestedAtMs=t, drawnAtMs=t + 4, targetAtMs=t + 9)
                      for rev, outcome, t in ((4, "dropped", 100), (5, "expired", 200), (6, "native", 300)))
        native = dict(revision=3, outcome="native", requestedAtMs=30, drawnAtMs=110)
        surfaces = [dict(id=1, role="grid", attachedAtMs=-20, frames=frames),
                    dict(id=2, role="reader", attachedAtMs=40, frames=[native])]
        sample["sceneWindow"].update(presentationMeasured=True,
                                     presentations=dict(version=1, captureEndMs=750, surfaces=surfaces))
        return sample

    def test_only_displayed_drawables_contribute_latency_even_on_a_slow_display(self):
        sample = self.with_presentations()
        sample["freshProcess"] = copy.deepcopy(sample)
        text = report([sample], require_pair=True)
        self.assertEqual(text.count("| Unscored |"), 6)
        for group in ("Suite", "Fresh"):
            self.assertIn(f"| {group} 1 | grid 1 | -20.00 | 3–8 | 3 | 1 | 1 | 1 | "
                          "18.00 | 18.00 | 30.00 | 15.00 |", text)
            self.assertIn(f"| {group} 1 | reader 2 | 40.00 | 3–3 | 0 | 0 | 0 | 1 | n/a | n/a | n/a | n/a |", text)
        sample = self.with_presentations()
        window = sample["sceneWindow"]
        window["presentationMeasured"] = False
        window["presentations"]["surfaces"][0]["frames"] = []
        text = report([sample], isolated_release=True)
        self.assertIn("| Isolated 1 | grid 1 | -20.00 | n/a | 0 | 0 | 0 | 0 | n/a |", text)

    def test_window_presentation_evidence_requires_consistent_coverage(self):
        sample = self.with_presentations()
        for runs in ([self.with_scenes(60), sample], [dict(sample, freshProcess=self.with_scenes(60))]):
            with self.assertRaisesRegex(ValueError, "mixed presentation"):
                report(runs)
        for key in ("reader", "sceneReader"):
            altered = copy.deepcopy(sample)
            altered[key]["presentations"] = sample["sceneWindow"]["presentations"]
            with self.assertRaises(ValueError):
                report([altered])
        for field, value in (("version", True), ("version", 2), ("captureEndMs", 499),
                             ("captureEndMs", 520), ("surfaces", [])):
            altered = copy.deepcopy(sample)
            altered["sceneWindow"]["presentations"][field] = value
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "presentation"):
                report([altered])
        for field, value in (("id", 1), ("role", "grid"), ("attachedAtMs", 505), ("frames", None)):
            altered = copy.deepcopy(sample)
            altered["sceneWindow"]["presentations"]["surfaces"][1][field] = value
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "presentation"):
                report([altered])
        sample["sceneWindow"]["presentationMeasured"] = False
        with self.assertRaisesRegex(ValueError, "presentation coverage"):
            report([sample])

    def test_window_rejects_invalid_presentation_times_and_duplicate_outcomes(self):
        for key, value in (("outcome", "unknown"), ("outcome", "expired"), ("outcome", "native"),
                           ("outcome", "dropped"), ("revision", True), ("revision", 2**64),
                           ("requestedAtMs", -1), ("requestedAtMs", 501), ("drawnAtMs", 59),
                           ("targetAtMs", float("nan")), ("displayedAtMs", None),
                           ("displayedAtMs", 62), ("displayedAtMs", 751)):
            sample = self.with_presentations()
            sample["sceneWindow"]["presentations"]["surfaces"][0]["frames"][0][key] = value
            with self.subTest(key=key, value=value), self.assertRaisesRegex(ValueError, "presentation"):
                report([sample])
        sample = self.with_presentations()
        frames = sample["sceneWindow"]["presentations"]["surfaces"][0]["frames"]
        frames.append(frames[0].copy())
        with self.assertRaisesRegex(ValueError, "duplicate presentation"):
            report([sample])

    def with_live_links(self, hz=120):
        sample = self.with_scenes(hz)
        sample["sceneVersion"] = 2
        sample["sceneReader"].update(links=9, actionsVerified=9, staleActionRejected=True,
                                     chapterProjections=1, replyProjections=17)
        return sample

    def test_retained_reader_checks_nine_live_links_and_bounds_reprojection(self):
        sample = self.with_live_links()
        sample["freshProcess"] = copy.deepcopy(sample)
        text = report([sample], require_pair=True)
        self.assertIn("nine interactive links", text)
        self.assertIn("17 replies", text)
        self.assertNotIn("URLs as plain text", text)
        self.assertEqual(report([self.with_live_links(60)]).count("| Unscored |"), 3)
        invalid = (("links", 0), ("actionsVerified", 8), ("sourceLinks", 9.0),
                   ("staleActionRejected", 1), ("chapterProjections", 2), ("chapterProjections", True),
                   ("replyProjections", 16))
        for key, value in invalid:
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                sample = self.with_live_links()
                sample["sceneReader"][key] = value
                report([sample])
            with self.subTest(missing=key), self.assertRaises(ValueError):
                sample = self.with_live_links()
                del sample["sceneReader"][key]
                report([sample])

    def test_reader_results_with_different_chapter_lengths_are_never_pooled(self):
        original = self.with_live_links()
        current = dict(self.with_live_links(), readerVersion=2)
        self.assertIn("Reader fixture 2.", report([current]))
        self.assertNotIn("Reader fixture 2.", report([original]))
        for runs in ([original, current], [dict(current, freshProcess=original)]):
            with self.assertRaisesRegex(ValueError, "mixed reader versions"):
                report(runs)
        for version in (True, 2.0, 3):
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, "reader version"):
                report([dict(current, readerVersion=version)])

    def test_mixed_retained_versions_are_never_pooled(self):
        for runs in ([self.with_scenes(), self.with_live_links()],
                     [dict(self.with_live_links(), freshProcess=self.with_scenes())]):
            with self.assertRaisesRegex(ValueError, "mixed scene"):
                report(runs)
        sample = self.with_live_links()
        sample["sceneVersion"] = 1
        with self.assertRaises(ValueError):
            report([sample])

    def test_each_scene_requires_its_own_idle_cadence_and_complete_pair(self):
        for sample in (self.with_scenes(60), self.with_scenes(120, idle=60)):
            text = report([sample], isolated_release=True)
            self.assertEqual(text.count("| Unscored |"), 3)
            self.assertIn("| Isolated | Window grid burst |", text)
        sample = self.with_scenes()
        sample["sceneWindow"].update(idleHz=60, idleIntervalsMs=[1000 / 60] * 24, deadlineStatus="unscored")
        self.assertEqual(report([sample]).count("| Unscored |"), 1)
        for key in ("sceneReader", "sceneWindow", "sceneVersion", "gridRenderer", "reader", "configuration"):
            sample = self.with_scenes()
            del sample[key]
            with self.subTest(missing=key), self.assertRaises(ValueError):
                report([sample])
        for runs in ([self.with_reader(), self.with_scenes()],
                     [dict(self.with_scenes(), freshProcess=self.with_reader())]):
            with self.assertRaisesRegex(ValueError, "mixed scene"):
                report(runs)
        for key in ("sceneReader", "sceneWindow"):
            for field, value in (("renderer", "compatibility"), ("idleHz", 50), ("visibleThroughout", False),
                                 ("requestedHz", 60), ("presentationMeasured", True), ("targetHz", 60),
                                 ("rows", 0), ("deadlineStatus", "unscored"), ("moveCostMs", [])):
                sample = self.with_scenes()
                sample[key][field] = value
                with self.subTest(key=key, field=field), self.assertRaises(ValueError):
                    report([sample])

    def test_retained_frame_work_is_bounded_by_the_same_move(self):
        for key, value in (("links", 9), ("sourceLinks", 0), ("origin", "start"), ("chapterStartVerified", False),
                           ("latestReplyVerified", False), ("firstWheelIndex", 4), ("chapterHeights", [])):
            sample = self.with_scenes()
            sample["sceneReader"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                report([sample])
        for key, index, value in (("frameCostMs", 0, .3), ("frameCostMs", 1, .7), ("frameCostMs", 16, .5),
                                  ("layerReflows", 1, False), ("layerReflows", 1, -1), ("layerReflows", 1, 1.5),
                                  ("chapterHeights", 1, 901), ("gridPositions", 1, 5), ("afterInput", 1, 7)):
            sample = self.with_scenes()
            sample["sceneReader"][key][index] = value
            with self.subTest(key=key, index=index), self.assertRaises(ValueError):
                report([sample])

    def test_clip_lag_distinguishes_an_uncovered_edge_from_extra_area_and_missing_buttons(self):
        sample = self.with_scenes()
        view = sample["sceneWindow"]
        self.assertNotIn("Grid clip coverage", report([sample]))
        first = dict(step=1, section=1, visibleTop=0, visibleHeight=30,
                     viewportTop=0, viewportHeight=15, hasButton=True)
        view["clipLagDetails"] = [
            first, dict(first, step=13, viewportHeight=45),
            dict(first, step=13, section=2, viewportTop=15, viewportHeight=30, hasButton=False),
            dict(first, step=24, viewportHeight=30, hasButton=False),
        ]
        text = report([sample], isolated_release=True)
        self.assertIn("3/24", text)
        self.assertIn("| Isolated 1 | 1 (1), 13 (2) | 13 (1) | 13 (2), 24 (1) |", text)
        with self.assertRaisesRegex(ValueError, "mixed clip"):
            report([sample, self.with_scenes()])
        view.update(clipLagIndices=[], clipLagDetails=[])
        self.assertIn("| Isolated 1 | none | none | none |", report([sample], isolated_release=True))

    def test_clip_lag_requires_a_measured_reason_for_each_late_step(self):
        sample = self.with_scenes()
        view = sample["sceneWindow"]
        view["clipLagIndices"] = [13]
        row = dict(step=13, section=2, visibleTop=0, visibleHeight=30,
                   viewportTop=0, viewportHeight=45, hasButton=True)
        for details in (None, [], [row, row], [row, dict(row, section=1)], [dict(row, step=12)],
                        [dict(row, step=True)], [dict(row, section=0)], [dict(row, viewportHeight=30)],
                        [dict(row, visibleHeight=0)], [dict(row, viewportTop=float("nan"))],
                        [dict(row, viewportHeight=-1)], [dict(row, hasButton=0)], [{"step": 13}]):
            view["clipLagDetails"] = details
            with self.subTest(details=details), self.assertRaisesRegex(ValueError, "clip"):
                report([sample])

    def test_real_window_guards_activation_draft_reply_and_grid_reversal(self):
        for key, value in (("activePulses", True), ("icons", ["chip", "provider"]), ("states", ["launching"]),
                           ("submissions", False), ("submissions", 1), ("hostReads", 0), ("editorReadyIndex", 1),
                           ("draftRenderedIndex", 5), ("firstWheelIndex", 2**40), ("typingCostMs", 2),
                           ("replyCostMs", float("nan")), ("clipLagIndices", [0]), ("clipLagIndices", [25]),
                           ("clipLagIndices", [1, 1]), ("clipLagIndices", [5, 1]), ("clipLagIndices", [True])):
            sample = self.with_scenes()
            sample["sceneWindow"][key] = value
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                report([sample])
        for key, index, value in (("actions", 1, "select"), ("actions", 2, "edit"), ("actions", 4, "read"),
                                  ("actions", 18, "down"), ("positions", 12, 225), ("positions", 24, 75),
                                  ("targetLeadMs", 0, False), ("moveCostMs", 2, .5)):
            sample = self.with_scenes()
            sample["sceneWindow"][key][index] = value
            with self.subTest(key=key, index=index), self.assertRaises(ValueError):
                report([sample])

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
