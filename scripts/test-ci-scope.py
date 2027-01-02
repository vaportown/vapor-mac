#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Tests for CI path-gating and required result checks in .github/workflows/ci.yml."""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/ci.yml"
MAC_ONLY_SOURCES = {
    "Sources/VaporApp",
    "Sources/VaporSpeechXPC",
    "Sources/VaporSpeech",
    "Sources/VaporPDFWire",
    "Sources/VaporPDFRenderer",
}


def job_blocks(text):
    blocks = {}
    in_jobs = False
    current = None
    for line in text.splitlines():
        if line.rstrip() == "jobs:":
            in_jobs = True
            continue
        if not in_jobs:
            continue
        if line and not line[0].isspace() and not line.lstrip().startswith("#"):
            break
        if line.startswith("  ") and not line.startswith("   ") and ":" in line:
            key = line.strip().split(":", 1)[0]
            if key and not key.startswith("#"):
                current = key
                blocks[current] = [line]
                continue
        if current is not None:
            blocks[current].append(line)
    return {name: "\n".join(lines) for name, lines in blocks.items()}


def step_run_script(text, step_name):
    lines = text.splitlines()
    target = f"- name: {step_name}"
    for index, line in enumerate(lines):
        if line.strip() != target:
            continue
        step_indent = len(line) - len(line.lstrip(" "))
        cursor = index + 1
        while cursor < len(lines):
            candidate = lines[cursor]
            stripped = candidate.strip()
            indent = len(candidate) - len(candidate.lstrip(" "))
            if stripped and indent <= step_indent:
                break
            if stripped == "run: |":
                body = []
                body_indent = None
                cursor += 1
                while cursor < len(lines):
                    raw = lines[cursor]
                    if not raw.strip():
                        body.append("")
                        cursor += 1
                        continue
                    raw_indent = len(raw) - len(raw.lstrip(" "))
                    if raw_indent <= indent:
                        break
                    if body_indent is None:
                        body_indent = raw_indent
                    body.append(raw[body_indent:])
                    cursor += 1
                return "\n".join(body).rstrip() + "\n"
            cursor += 1
    raise AssertionError(f"Missing `run: |` block for step `{step_name}`")


def parse_ios_paths(check_script):
    lines = check_script.splitlines()
    collecting = False
    paths = []
    for line in lines:
        stripped = line.strip()
        if stripped == "IOS_PATHS=(":
            collecting = True
            continue
        if collecting:
            if stripped == ")":
                return tuple(paths)
            if stripped and not stripped.startswith("#"):
                paths.append(stripped)
    raise AssertionError("Missing IOS_PATHS array in Check changed paths")


def covered_by(candidate, roots):
    return any(candidate == root or candidate.startswith(f"{root}/") for root in roots)


class CIScopeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow_text = WORKFLOW.read_text(encoding="utf-8")
        cls.jobs = job_blocks(cls.workflow_text)
        cls.check_script = step_run_script(cls.workflow_text, "Check changed paths")
        cls.required_script = step_run_script(cls.workflow_text, "Check every build result")
        cls.ios_paths = parse_ios_paths(cls.check_script)

    def test_release_checks_have_a_separate_pending_slot(self):
        queue = self.workflow_text.split("concurrency:", 1)[1].split("permissions:", 1)[0]
        self.assertIn("group: ci-${{ github.event_name == 'push' && "
                      "startsWith(github.event.head_commit.message, 'Release Vapor ') && 'release' || github.ref }}", queue)
        self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", queue)

    def test_release_display_bounds_a_stalled_build_and_reserves_time_for_the_receipt(self):
        text = WORKFLOW.with_name("scroll-performance.yml").read_text(encoding="utf-8")
        job, *steps = job_blocks(text)["display"].split("\n      - ")

        def minutes(block, indent):
            pattern = "^" + " " * indent + r"timeout-minutes: ([1-9][0-9]*)$"
            values = re.findall(pattern, block, re.MULTILINE)
            self.assertEqual(len(values), 1, block.splitlines()[0])
            return int(values[0])

        build, = [step for step in steps if "bash scripts/check-apple.sh release" in step]
        repeat, = [step for step in steps if "python3 -IB scripts/run-scroll-test.py" in step]
        total = minutes(job, 4)
        compile_and_measure = minutes(build, 8)
        replay = minutes(repeat, 8)
        # A warm build took 35 minutes. Two cold builds were cut off at 36.
        self.assertGreaterEqual(compile_and_measure, 45)
        self.assertLessEqual(total, 60)
        self.assertEqual(replay, 6)
        self.assertGreaterEqual(total - compile_and_measure - replay, 4)

    @staticmethod
    def checkpoint_script():
        fixture = (ROOT / "scripts/replay-ios.sh").read_text(encoding="utf-8")
        start = fixture.index("from pathlib import Path", fixture.index('python3 -IB - "$CHECKPOINT"'))
        return compile(fixture[start:fixture.index("\nPY\n", start)], "checkpoint", "exec")

    def test_offline_forum_seed_requires_an_initialized_replica_and_runs_once(self):
        import sqlite3
        from contextlib import closing
        from unittest.mock import patch
        fixture = (ROOT / "scripts/replay-ios.sh").read_text(encoding="utf-8")
        setup = fixture.index("'offline-forum-prepare:")
        edit = fixture.index("'offline-forum-edit:")
        self.assertLess(setup, edit)
        self.assertLess(edit, fixture.index("'offline-forum-reopened:"))
        seed = fixture.split("<<'PYSEED'\n", 1)[1].split("\nPYSEED", 1)[0]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "journey-forum.sqlite")
            with patch("sys.argv", ["-", str(path)]), closing(sqlite3.connect(path)) as db:
                with self.assertRaises(sqlite3.OperationalError):
                    exec(seed, {})
                db.execute("CREATE TABLE _vapor_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
                exec(seed, {})
                with self.assertRaises(sqlite3.IntegrityError):
                    exec(seed, {})
                self.assertEqual(db.execute("SELECT key, value FROM _vapor_meta").fetchall(),
                                 [("paired_last_sync", "1765000600")])

    def test_static_simulator_commands_are_timeboxed(self):
        import io
        import json
        from contextlib import redirect_stdout
        from unittest.mock import call, patch
        fixture = (ROOT / "scripts/replay-ios.sh").read_text()
        marker = 'python3 -IB - "$OUT_DIR/runner.json" "$@" <<\'PY\'\n'
        start = fixture.index(marker, fixture.index("preview_control()")) + len(marker)
        script = compile(fixture[start:fixture.index("\nPY\n", start)], "preview-control", "exec")
        commands = re.findall(r'preview_control (\d+) ([a-z_]+) "\$TASK_DEVICE"', fixture)
        self.assertEqual(commands, [("120", "install"), ("120", "get_app_container"),
                                    ("30", "terminate"), ("120", "launch")])
        device = "12345678-90AB-4CDE-8123-0123456789AB"
        bundle = "town.vapor.ios"
        for limit, action in commands:
            with self.subTest(action=action), tempfile.TemporaryDirectory() as folder, patch("subprocess.run") as run:
                receipt = Path(folder, "runner.json")
                receipt.write_text(json.dumps(dict(ownedSimulator=device, previewBuild="Debug")))
                lookup = action == "get_app_container"
                command = ["xcrun", "simctl", action, device, bundle] + (["data"] if lookup else [])
                args = ["-", str(receipt), limit, *command[2:]]
                run.side_effect = subprocess.TimeoutExpired(action, int(limit))
                with patch("sys.argv", args), self.assertRaisesRegex(SystemExit, f"{action} timed out"):
                    exec(script, {})
                kwargs = {"stdout": subprocess.PIPE, "text": True} if lookup else {}
                calls = [call(command, timeout=int(limit), check=True, **kwargs)]
                if action == "terminate" or lookup:
                    calls.append(call(command, timeout=60, check=True, **kwargs))
                self.assertEqual(run.call_args_list, calls)

        command = ["xcrun", "simctl", "get_app_container", device, bundle, "data"]
        timeout = subprocess.TimeoutExpired(command, 60, output=b"/partial")
        error = subprocess.CalledProcessError(1, command)
        success = subprocess.CompletedProcess(command, 0, stdout="/example/Application Data\n")
        lookup = call(command, timeout=60, check=True, stdout=subprocess.PIPE, text=True)
        for case in ("ready", "late", "failed", "late-error", "relative", "extra", "other-device", "wrong-kind"):
            with self.subTest(lookup=case), tempfile.TemporaryDirectory() as folder, patch("subprocess.run") as run:
                receipt = Path(folder, "runner.json")
                receipt.write_text(json.dumps(dict(ownedSimulator=device, previewBuild="Debug")))
                args = ["-", str(receipt), "60", *command[2:]]
                if case == "other-device":
                    args[4] = device.replace("1", "2")
                if case == "wrong-kind":
                    args[-1] = "app"
                run.side_effect = [success]
                if case.startswith("late"):
                    run.side_effect = [timeout, error if case == "late-error" else success]
                if case == "failed":
                    run.side_effect = error
                if case in ("relative", "extra"):
                    output = "folder\n" if case == "relative" else "/one\n/two\n"
                    run.side_effect = [subprocess.CompletedProcess(command, 0, stdout=output)]
                path = io.StringIO()
                with patch("sys.argv", args), redirect_stdout(path):
                    if case in ("ready", "late"):
                        exec(script, {})
                    elif case in ("failed", "late-error"):
                        with self.assertRaises(subprocess.CalledProcessError):
                            exec(script, {})
                    else:
                        with self.assertRaisesRegex(SystemExit, "task-owned|container path"):
                            exec(script, {})
                self.assertEqual(path.getvalue(), success.stdout if case in ("ready", "late") else "")
                count = 0 if case in ("other-device", "wrong-kind") else 2 if case.startswith("late") else 1
                self.assertEqual(run.call_args_list, [lookup] * count)

        command = ["xcrun", "simctl", "terminate", device, bundle]
        timeout = subprocess.TimeoutExpired(command, 30)
        error = subprocess.CalledProcessError(1, command)
        for case in ("closed", "other-device", "alias", "release", "other-app", "error", "second-error"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder, patch("subprocess.run") as run:
                receipt = Path(folder, "runner.json")
                owned = "booted" if case == "alias" else device
                receipt.write_text(json.dumps(dict(ownedSimulator=owned,
                                                   previewBuild="Release" if case == "release" else "Debug")))
                args = ["-", str(receipt), "30", "terminate", device.replace("1", "2") if case == "other-device" else owned,
                        "other" if case == "other-app" else bundle]
                run.side_effect = [error if case == "error" else timeout, error if case == "second-error" else None]
                with patch("sys.argv", args):
                    if case == "closed":
                        exec(script, {})
                    elif case in ("error", "second-error"):
                        with self.assertRaises(subprocess.CalledProcessError):
                            exec(script, {})
                    else:
                        with self.assertRaisesRegex(SystemExit, "task-owned"):
                            exec(script, {})
                        run.assert_not_called()
                        continue
                calls = [call(command, timeout=30, check=True)]
                if case in ("closed", "second-error"):
                    calls.append(call(command, timeout=60, check=True))
                self.assertEqual(run.call_args_list, calls)

    def test_static_stop_after_timeout_requires_same_captured_preview(self):
        import json
        from unittest.mock import patch

        fixture = (ROOT / "scripts/replay-ios.sh").read_text()
        marker = 'python3 -IB - "$OUT_DIR/runner.json" "$@" <<\'PY\'\n'
        start = fixture.index(marker, fixture.index("preview_control()")) + len(marker)
        script = compile(fixture[start:fixture.index("\nPY\n", start)], "preview-control", "exec")
        device = "12345678-90AB-4CDE-8123-0123456789AB"
        bundle = "town.vapor.ios"
        stop = ["xcrun", "simctl", "terminate", device, bundle]
        inventory = ["xcrun", "simctl", "list", "devices", "-j"]
        lookup = ["xcrun", "simctl", "get_app_container", device, bundle, "data"]
        missing = ("An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=3):\n"
                   "Simulator device failed to terminate town.vapor.ios.\nfound nothing to terminate\n")
        cases = ("gone", "finishing", "primary", "second", "still-running", "first-error", "other-error", "mismatched-error",
                 "dead-before", "wrong-pid", "wrong-scenario", "wrong-saved", "moved", "new-owner",
                 "offline", "duplicate", "other-container", "lookup-error", "expired", "pid-reused",
                 "twice-gone", "twice-running", "twice-moved", "twice-new-owner", "twice-reused",
                 "twice-offline", "twice-expired", "twice-other-container", "slow-second",
                 "success-live", "success-late", "success-new-owner", "success-other-container",
                 "success-inventory-error", "success-lookup-error")
        for case in cases:
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                receipt = Path(folder, "runner.json")
                receipt.write_text(json.dumps(dict(ownedSimulator=device, previewBuild="Debug", runtime="iOS")))
                home = Path(folder, "Application Data")
                source = home / "Documents/preview-checkpoint.json"
                source.parent.mkdir(parents=True)
                source.write_text(json.dumps(dict(scenario="apps-items" if case == "wrong-scenario" else "apps-empty",
                                                  passed=True, processIdentifier=True if case == "wrong-pid" else 6474,
                                                  networkAttempts=0, keychainLoaded=False, pushRegistrationRequested=False)))
                saved = Path(folder, "ios-apps-empty.json")
                saved.write_bytes(b"{}" if case == "wrong-saved" else source.read_bytes())
                calls, clock = [], [10]
                live = [case != "dead-before"]

                def probe(pid, signal):
                    self.assertEqual((pid, signal), (6474, 0))
                    if not live[0]:
                        raise ProcessLookupError

                def run(command, *, timeout, check, **options):
                    self.assertTrue(check)
                    self.assertGreater(timeout, 0)
                    calls.append(command)
                    if len(calls) == 1:
                        self.assertEqual((command, timeout), (stop, 30))
                        if case == "primary":
                            return subprocess.CompletedProcess(command, 0)
                        if case == "first-error":
                            raise subprocess.CalledProcessError(3, command, stderr=missing)
                        if case == "new-owner":
                            receipt.write_text("{}")
                        if case == "moved":
                            source.rename(source.with_suffix(".old"))
                            source.write_bytes(saved.read_bytes())
                        live[0] = case.startswith(("twice-", "success-")) or case in (
                            "finishing", "second", "slow-second", "still-running", "other-error", "mismatched-error")
                        clock[0] += timeout
                        raise subprocess.TimeoutExpired(command, timeout)
                    self.assertLessEqual(clock[0] + timeout, 160)
                    if command == stop:
                        self.assertEqual(len(calls), 2)
                        self.assertTrue(live[0])
                        self.assertEqual(timeout, 90)
                        if case.startswith("twice-"):
                            clock[0] += timeout
                            live[0] = case == "twice-running"
                            if case == "twice-moved":
                                source.rename(source.with_suffix(".old"))
                                source.write_bytes(saved.read_bytes())
                            if case == "twice-new-owner":
                                receipt.write_text("{}")
                            raise subprocess.TimeoutExpired(command, timeout)
                        clock[0] += 82 if case == "slow-second" else 29
                        if case in ("second", "slow-second") or case.startswith("success-"):
                            live[0] = case == "success-live"
                            if case == "success-new-owner":
                                receipt.write_text("{}")
                            if case == "success-late":
                                clock[0] = 161
                            return subprocess.CompletedProcess(command, 0)
                        live[0] = case == "still-running"
                        raise subprocess.CalledProcessError(1 if case == "other-error" else 3, command,
                                                            stderr="unknown" if case == "mismatched-error" else missing)
                    if command == inventory:
                        if case == "success-inventory-error" and calls.count(inventory) == 1:
                            raise subprocess.TimeoutExpired(command, timeout)
                        row = dict(udid=device, state="Booted", isAvailable=case not in ("offline", "twice-offline"))
                        rows = [row, row] if case == "duplicate" else [row]
                        clock[0] += 5
                        return subprocess.CompletedProcess(command, 0, stdout=json.dumps(dict(devices={"iOS": rows})))
                    self.assertEqual(command, lookup)
                    if case in ("lookup-error", "success-lookup-error") and calls.count(lookup) == 1:
                        raise subprocess.TimeoutExpired(command, timeout, output=str(home))
                    if case in ("expired", "twice-expired"):
                        clock[0] = 161
                    live[0] = case in ("pid-reused", "twice-reused", "success-live")
                    container = home.parent if case in ("other-container", "twice-other-container", "success-other-container") else home
                    return subprocess.CompletedProcess(command, 0, stdout=str(container))

                args = ["-", str(receipt), "30", *stop[2:], str(source), "apps-empty:ios-apps-empty"]
                with patch("sys.argv", args), patch("os.kill", probe), patch("subprocess.run", run), \
                        patch("time.monotonic", lambda: clock[0]):
                    if case == "primary":
                        exec(script, {})
                        self.assertEqual(calls, [stop])
                    elif case in ("second", "slow-second", "gone", "finishing", "twice-gone"):
                        exec(script, {})
                        self.assertEqual(calls, [stop] * (1 if case == "gone" else 2) + [inventory, lookup])
                        self.assertLessEqual(clock[0], 160)
                    else:
                        with self.assertRaises((SystemExit, subprocess.SubprocessError)):
                            exec(script, {})
                        if case.startswith("success-"):
                            self.assertLessEqual(calls.count(inventory), 1)
                            self.assertLessEqual(calls.count(lookup), 1)
                        if case == "first-error":
                            self.assertEqual(calls, [stop])
                        if case in ("dead-before", "wrong-pid", "wrong-scenario", "wrong-saved"):
                            self.assertEqual(calls, [])
        self.assertIn('preview_control 30 terminate "$TASK_DEVICE" "$BUNDLE_ID" "$CHECKPOINT" "$previous_pair"', fixture)
        self.assertIn('previous_pair="$pair"\ndone', fixture)

    def test_static_onboarding_launch_recovers_only_a_timely_live_checkpoint(self):
        import json
        import time
        from unittest.mock import patch
        replay = self.checkpoint_script()
        shell = (ROOT / "scripts/replay-ios.sh").read_text()
        # The checkpoint script owns onboarding's one launch. Do not erase
        # stale evidence or also launch it from the shell.
        loop = shell.split('scenario="${pair%%:*}"', 1)[1].split('python3 -IB - "$CHECKPOINT"', 1)[0]
        guarded = re.findall(r'if \[\[ "\$scenario" != onboarding \]\]; then\n(.*?)\n    fi', loop, re.S)
        self.assertEqual(len(guarded), 2)
        for block, action in zip(guarded, ('rm -f "$CHECKPOINT"', 'preview_control 120 launch "$TASK_DEVICE" "$BUNDLE_ID"')):
            self.assertEqual(loop.count(action), 1)
            self.assertIn(action, block)

        device = "7B503864-C080-45A9-8C92-140258C35135"
        bundle = "town.vapor.ios"
        approved = ("ready", "cold", "delayed", "timeout")
        before_launch = ("stale", "alias", "other-device", "release", "other-bundle", "broken-link")
        for case in (*approved, *before_launch, "explicit-error", "late-ack", "bad-ack", "wrong-ack-pid",
                     "missing", "late", "predates", "wrong-screen", "bad-pid", "missing-pid", "wrong-pid",
                     "signed-in", "error", "account", "failed", "network", "boolean-counter", "keychain",
                     "push", "link", "hard-link", "early-timeout",
                     "unbooted", "unavailable", "other-runtime", "other-data", "other-app", "dead",
                     "old-process", "new-process", "restarted", "changed", "verification-timeout", "bad-image"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                root = Path(folder).resolve()
                home, app = root / "data", root / "Vapor.app"
                app.mkdir()
                (app / "Vapor").touch()
                source, dest = home / "Documents/preview-checkpoint.json", root / "01-ios-onboarding.json"
                source.parent.mkdir(parents=True)
                if case == "stale":
                    source.write_text("{}")
                if case == "broken-link":
                    source.symlink_to(root / "missing")
                runner = root / "runner.json"
                owned = "booted" if case == "alias" else device
                runner.write_text(json.dumps(dict(ownedSimulator=owned, runtime="ios",
                                                  previewBuild="Release" if case == "release" else "Debug")))
                args = ["-", str(source), str(dest), "onboarding", "other" if case == "other-device" else owned,
                        "other" if case == "other-bundle" else bundle, ""]
                actions = []
                start_ns = 1_800_000_000_000_000_000
                now = 0

                def checkpoint(seconds):
                    result = dict(scenario="tasks" if case == "wrong-screen" else "onboarding",
                                  passed=case != "failed", signedIn=case == "signed-in",
                                  hasError=case == "error", accountCount=int(case == "account"),
                                  processIdentifier=True if case == "bad-pid" else 7230,
                                  networkAttempts=False if case == "boolean-counter" else int(case == "network"),
                                  keychainLoaded=case == "keychain", pushRegistrationRequested=case == "push")
                    if case == "missing-pid":
                        result.pop("processIdentifier")
                    if case == "link":
                        source.symlink_to(root / "outside")
                    source.write_text(json.dumps(result))
                    if case == "hard-link":
                        os.link(source, root / "outside")
                    stamp = start_ns + int(seconds * 10**9)
                    os.utime(source, ns=(stamp, stamp))

                def wait(seconds):
                    nonlocal now
                    self.assertGreater(seconds, 0)
                    now += seconds
                    self.assertLessEqual(now, 240.001)
                    if case == "delayed" and now >= 77 and not source.exists():
                        checkpoint(now)

                def run(command, *, timeout, **options):
                    nonlocal now
                    self.assertGreater(timeout, 0)
                    if command == ["check-frame"]:
                        actions.append("check")
                        self.assertEqual(options["stdin"].read(), b"onboarding image")
                        return subprocess.CompletedProcess(command, 1 if case == "bad-image" else 0)
                    self.assertTrue(options["check"])
                    if command[0] == "/bin/ps":
                        self.assertIn("123" if case == "wrong-ack-pid" else "7230", command)
                        self.assertLessEqual(timeout, 5)
                        actions.append("pid")
                        if case == "dead":
                            raise subprocess.CalledProcessError(1, command)
                        if case == "changed":
                            source.write_text("{}")
                        after = {"old-process": -1, "new-process": 240}.get(case, 1)
                        if case == "restarted" and actions.count("pid") == 2:
                            after += 1
                        stamp = time.strftime("%a %b %d %H:%M:%S %Y", time.localtime(start_ns // 10**9 + after))
                        return subprocess.CompletedProcess(command, 0, f"{stamp} {app}/Vapor\n")
                    self.assertEqual(command[:2], ["xcrun", "simctl"])
                    action = command[2]
                    actions.append(action)
                    if action == "launch":
                        self.assertEqual(command[3:], [device, bundle])
                        self.assertEqual(options["env"]["SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO"], "onboarding")
                        self.assertEqual(timeout, 240)
                        if case in ("ready", "cold", "delayed", "late-ack", "bad-ack", "wrong-ack-pid"):
                            now = {"cold": 155, "late-ack": 231}.get(case, 2)
                            if case not in ("delayed", "late-ack"):
                                checkpoint(now)
                            pid = "123" if case == "wrong-ack-pid" else "7230"
                            return subprocess.CompletedProcess(command, 0, "" if case == "bad-ack" else f"{bundle}: {pid}\n")
                        now = 120 if case == "early-timeout" else timeout
                        if case != "missing":
                            checkpoint({"predates": -1, "late": 241}.get(case, now - 1))
                        if case == "explicit-error":
                            raise subprocess.CalledProcessError(1, command)
                        partial = b"town.vapor.ios: 999" if case == "wrong-pid" else None
                        raise subprocess.TimeoutExpired(command, timeout, output=partial)
                    if action == "list":
                        self.assertEqual(command[3:], ["devices", "-j"])
                        self.assertLessEqual(timeout, 15)
                        row = dict(udid=device, state="Shutdown" if case == "unbooted" else "Booted",
                                   isAvailable=case != "unavailable")
                        if case == "verification-timeout":
                            now += 46
                        devices = {"wrong" if case == "other-runtime" else "ios": [row]}
                        return subprocess.CompletedProcess(command, 0, json.dumps(dict(devices=devices)))
                    self.assertEqual(command[3], device)
                    if action == "get_app_container":
                        self.assertEqual(command[4], bundle)
                        self.assertLessEqual(timeout, 15)
                        path = {"app": app, "data": home}[command[-1]]
                        return subprocess.CompletedProcess(command, 0, str(root if case == "other-" + command[-1] else path))
                    self.assertEqual(command[2:-1], ["io", device, "screenshot"])
                    command[-1].write_bytes(b"onboarding image")
                    return subprocess.CompletedProcess(command, 0)

                with patch("sys.argv", args), patch.dict(os.environ, VAPOR_IOS_FRAME_CHECK="check-frame"), \
                        patch("builtins.print"), patch("subprocess.run", run), patch("time.sleep", wait), \
                        patch("time.time_ns", return_value=start_ns), patch("time.monotonic", lambda: now):
                    if case in approved:
                        exec(replay, {})
                        self.assertEqual(actions[-2:], ["io", "check"])
                        self.assertEqual(dest.with_suffix(".png").read_bytes(), b"onboarding image")
                        self.assertEqual(dest.read_bytes(), source.read_bytes())
                        self.assertEqual(json.loads(runner.read_text()).get("firstLaunchAcknowledgementTimedOut"),
                                         True if case == "timeout" else None)
                        if case == "timeout":
                            self.assertEqual(actions[:-2], ["launch", "list", "pid", "get_app_container",
                                                           "get_app_container", "pid"])
                    else:
                        failure = {"explicit-error": subprocess.CalledProcessError, "missing": subprocess.TimeoutExpired,
                                   "early-timeout": subprocess.TimeoutExpired}
                        for invalid in ("wrong-screen", "failed", "network", "boolean-counter", "keychain", "push"):
                            failure[invalid] = AssertionError
                        with self.assertRaises(failure.get(case, SystemExit)):
                            exec(replay, {})
                        self.assertFalse(dest.with_suffix(".png").exists())
                        if case != "bad-image":
                            self.assertNotIn("io", actions)
                    self.assertEqual(actions.count("launch"), 0 if case in before_launch else 1)

    def test_slow_static_preview_requires_the_original_live_application(self):
        import json
        from unittest.mock import patch
        replay = self.checkpoint_script()
        # Timed-out read numbers and the complete expected lookup sequence.
        lookups = {
            "slow data": ((1,), ["data", "data", "app"]),
            "slow app": ((2,), ["data", "app", "app"]),
            "less time": ((1,), ["data", "data", "app"]),
            "exhausted": ((1,), ["data"]),
            "replaced": ((1,), ["data"]),
            "lost device": ((1,), ["data"]),
            "wrong data": ((1,), ["data", "data"]),
            "wrong app": ((2,), ["data", "app", "app"]),
            "error": ((), ["data"]),
            "failed retry": ((1,), ["data", "data"]),
            "timeout": ((1, 2), ["data", "data"]),
            "both stall": ((1, 3), ["data", "data", "app"]),
        }
        for fault in ("", "missing", "exited", "start", "late start", "path", "container", "other device",
                      "bad PID", "misdirected", "invalid", "network", "stale", "changed receipt", *lookups):
            with self.subTest(fault=fault), tempfile.TemporaryDirectory() as folder:
                stalls, expected_reads = lookups.get(fault, ((), None))
                root = Path(folder)
                data = root / "Data"
                (data / "Documents").mkdir(parents=True)
                source = data / "Documents/preview-checkpoint.json"
                dest = root / "empty-pool.json"
                installed = root / "Vapor.app"
                installed.mkdir()
                (installed / "Vapor").touch()
                device = "7B503864-C080-45A9-8C92-140258C35135"
                (root / "runner.json").write_text(json.dumps({
                    "ownedSimulator": "other" if fault == "other device" else device,
                    "previewBuild": "Debug"
                }))
                args = ["-", str(source), str(dest), "empty-pool", device, "town.vapor.ios", "town.vapor.ios: 7230"]
                # Simulated waits can finish within one filesystem clock tick.
                launch_ns = 1_700_000_000_000_000_000
                now = 0
                calls = []
                reads = []

                def delay(seconds):
                    nonlocal now
                    now += seconds
                    if now >= 77 and fault != "missing" and not source.exists():
                        source.write_text(json.dumps({
                            "scenario": "pool" if fault == "misdirected" else "empty-pool",
                            "processIdentifier": 88 if fault == "bad PID" else 7230,
                            "passed": fault != "invalid", "networkAttempts": int(fault == "network"),
                            "keychainLoaded": False, "pushRegistrationRequested": False,
                        }))
                        seconds_after_launch = -1 if fault == "stale" else now
                        stamp = launch_ns + round(seconds_after_launch * 1_000_000_000)
                        os.utime(source, ns=(stamp, stamp))

                def run(command, *, timeout, **options):
                    self.assertGreater(timeout, 0)
                    if command == ["check-frame"]:
                        return subprocess.CompletedProcess(command, 0)
                    if command[0] == "/bin/ps":
                        if fault == "changed receipt" and now >= 77:
                            source.write_text("{}")
                        self.assertIn("7230", command)
                        self.assertIn("lstart=", command)
                        calls.append("pid")
                        if fault == "exited" and now >= 60:
                            raise subprocess.CalledProcessError(1, command)
                        replaced = fault == "start" and now >= 60 or fault == "late start" and now >= 77
                        if fault == "replaced" and reads:
                            replaced = True
                        stamp = "Fri Dec 18 11:13:30 2026" if replaced else "Fri Dec 18 11:13:29 2026"
                        path = root / "Other.app/Vapor" if fault == "path" else installed / "Vapor"
                        return subprocess.CompletedProcess(command, 0, f"{stamp} {path}\n")
                    self.assertEqual(command[:2], ["xcrun", "simctl"])
                    self.assertEqual(command[3], device)
                    action = command[2]
                    calls.append(action)
                    if action == "get_app_container":
                        kind = command[-1]
                        self.assertEqual(command[4], "town.vapor.ios")
                        self.assertIn(kind, ("app", "data"))
                        self.assertEqual(timeout, min(15, 120 - now))
                        self.assertTrue(options["check"] and options["capture_output"])
                        reads.append(kind)
                        if fault == "error" or (fault == "failed retry" and len(reads) > 1):
                            raise subprocess.CalledProcessError(1, command)
                        if len(reads) in stalls:
                            if fault == "lost device":
                                (root / "runner.json").write_text("{}")
                            delay({"exhausted": 120 - now, "less time": 117 - now}.get(fault, timeout))
                            raise subprocess.TimeoutExpired(command, timeout, output=b"/partial")
                        target = data if kind == "data" else installed
                        if fault == "container" or fault == "wrong " + kind:
                            target = root / "unrelated"
                        return subprocess.CompletedProcess(command, 0, str(target))
                    if action == "io":
                        command[-1].write_bytes(b"verified")
                        return subprocess.CompletedProcess(command, 0)
                    self.fail(command)

                with patch("sys.argv", args), patch.dict(os.environ, VAPOR_IOS_FRAME_CHECK="check-frame"), \
                        patch("builtins.print"), patch("subprocess.run", run), \
                        patch("time.time_ns", return_value=launch_ns), \
                        patch("time.monotonic", lambda: now), patch("time.sleep", delay):
                    if fault not in ("", "slow data", "slow app", "less time"):
                        failure = {"invalid": AssertionError, "network": AssertionError, "misdirected": AssertionError,
                                   "error": subprocess.CalledProcessError, "failed retry": subprocess.CalledProcessError,
                                   "timeout": subprocess.TimeoutExpired, "both stall": subprocess.TimeoutExpired
                                   }.get(fault, SystemExit)
                        with self.assertRaises(failure):
                            exec(replay, {})
                        self.assertFalse(dest.with_suffix(".png").exists())
                        self.assertNotIn("io", calls)
                    else:
                        exec(replay, {})
                        self.assertEqual(dest.with_suffix(".png").read_bytes(), b"verified")
                        self.assertGreaterEqual(calls.count("pid"), 3)
                    if expected_reads is not None:
                        self.assertEqual(reads, expected_reads)
                    self.assertLessEqual(now, 120.01)
                    self.assertNotIn("launch", calls)

    def test_only_a_missing_live_apps_checkpoint_can_relaunch_once(self):
        from unittest.mock import patch
        replay = self.checkpoint_script()
        with tempfile.TemporaryDirectory() as folder:
            checkpoint = Path(folder, "source.json")
            args = ["-", str(checkpoint), str(Path(folder, "capture.json")), "apps-design", "device", "bundle"]
            with patch("sys.argv", args), patch("builtins.print"), patch("time.monotonic", side_effect=range(0, 5000, 65)), \
                    patch("subprocess.run") as command:
                with self.assertRaises(SystemExit):
                    exec(replay, {})
                self.assertEqual([call.args[0] for call in command.call_args_list], [
                    ["xcrun", "simctl", "terminate", "device", "bundle"],
                    ["xcrun", "simctl", "launch", "device", "bundle"],
                ])
                self.assertEqual(command.call_args.kwargs["env"]["SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO"],
                                 "apps-design")
                command.reset_mock()
                args[3] = "offline-forum-edit"
                with self.assertRaises(SystemExit):
                    exec(replay, {})
                args[3] = "apps-design"
                checkpoint.write_text('{"scenario":"apps-design","passed":false}', encoding="utf-8")
                with self.assertRaises(AssertionError):
                    exec(replay, {})
                command.assert_not_called()

    def test_apps_checkpoint_during_termination_cannot_replace_the_fresh_launch(self):
        import json
        from unittest.mock import patch
        replay = self.checkpoint_script()
        valid = dict(scenario="apps-items", passed=True, networkAttempts=0,
                     keychainLoaded=False, pushRegistrationRequested=False)
        for late, fresh, error in [
            (valid, valid, None),
            (valid, None, SystemExit),
            (valid, dict(valid, passed=False), AssertionError),
            (dict(valid, passed=False), valid, AssertionError),
            (dict(valid, scenario="apps-empty"), valid, AssertionError),
            (dict(valid, networkAttempts=1), valid, AssertionError),
            (dict(valid, keychainLoaded=True), valid, AssertionError),
            (dict(valid, pushRegistrationRequested=True), valid, AssertionError),
        ]:
            with self.subTest(late=late, fresh=fresh), tempfile.TemporaryDirectory() as folder:
                source, dest = Path(folder, "source.json"), Path(folder, "capture.json")
                args = ["-", str(source), str(dest), "apps-items", "device", "bundle"]
                calls = []

                def run(command, *, timeout, **options):
                    self.assertGreater(timeout, 0)
                    if command == ["check-frame"]:
                        self.assertEqual(options["stdin"].read(), b"new frame")
                        return subprocess.CompletedProcess(command, 0)
                    action = command[2]
                    calls.append(action)
                    if action == "terminate":
                        source.write_text(json.dumps(dict(late, launch=1)))
                    elif action == "launch":
                        self.assertFalse(source.exists())
                        if fresh:
                            source.write_text(json.dumps(dict(fresh, launch=2)))
                    elif action == "io":
                        command[-1].write_bytes(b"new frame")
                    else:
                        self.fail(command)

                with patch("sys.argv", args), patch.dict(os.environ, VAPOR_IOS_FRAME_CHECK="check-frame"), \
                        patch("time.monotonic", side_effect=range(0, 5000, 65)), \
                        patch("builtins.print"), patch("subprocess.run", run):
                    if error:
                        with self.assertRaises(error):
                            exec(replay, {})
                        self.assertEqual(calls, ["terminate", "launch"] if late == valid else ["terminate"])
                        self.assertFalse(dest.with_suffix(".png").exists())
                    else:
                        exec(replay, {})
                        self.assertEqual(calls, ["terminate", "launch", "io"])
                        self.assertEqual(json.loads(dest.read_text())["launch"], 2)
                        self.assertEqual(dest.with_suffix(".png").read_bytes(), b"new frame")

    def test_screenshot_retries_are_bounded_and_never_repeat_the_action(self):
        from unittest.mock import patch
        replay = self.checkpoint_script()
        for frames, error in [
            (["visible"], None),
            (["slow", "slow"], None),
            (["loaded", "loaded"], None),
            (["midload", "midload"], None),
            (["loaded", "timeout"], "Simulator screenshot timed out"),
            (["timeout", "timeout"], "Simulator screenshot timed out"),
            (["timeout", "blank", "visible"], None),
            (["timeout", "blank", "timeout"], "Simulator screenshot timed out"),
            (["blank"] * 7 + ["timeout"], "Simulator screenshot timed out"),
            (["blank"] * 7 + ["visible"], None),
            (["blank"] * 8, "Blank iPhone screenshot"),
            (["invalid"], "Could not verify"),
        ]:
            with self.subTest(frames=frames), tempfile.TemporaryDirectory() as folder:
                source, dest = Path(folder, "source.json"), Path(folder, "capture.json")
                source.write_text('{"scenario":"mission-detail","passed":true,"networkAttempts":0,'
                                  '"keychainLoaded":false,"pushRegistrationRequested":false}', encoding="utf-8")
                args = ["-", str(source), str(dest), "mission-detail", "device", "bundle"]
                remaining = list(frames)

                def run(command, *, timeout, **options):
                    self.assertGreater(timeout, 0)
                    if command == ["check-frame"]:
                        result = {b"visible": 0, b"blank": 75, b"invalid": 1}[options["stdin"].read()]
                        return subprocess.CompletedProcess(command, result)
                    self.assertEqual(command[:-1], ["xcrun", "simctl", "io", "device", "screenshot"])
                    self.assertFalse(command[-1].exists())
                    frame = remaining.pop(0)
                    if frame == "slow":
                        # A busy device needs 30 seconds for either invocation.
                        self.assertEqual(timeout, 20 if remaining else 120)
                        frame = "visible" if timeout >= 30 else "timeout"
                    if frame in {"loaded", "midload"}:
                        # Both 16.3s and 27.4s checkpoints preceded stalled 40s retries.
                        self.assertEqual(timeout, 20 if remaining else 120)
                        frame = "visible" if timeout >= 60 else "timeout"
                    command[-1].write_bytes(frame.encode())
                    if frame == "timeout":
                        raise subprocess.TimeoutExpired(command, timeout)
                    return subprocess.CompletedProcess(command, 0)

                with patch("sys.argv", args), patch.dict(os.environ, VAPOR_IOS_FRAME_CHECK="check-frame"), \
                        patch("time.monotonic", side_effect=[0, 0, {"loaded": 27.4, "midload": 16.3}.get(frames[0], 0.1)]), \
                        patch("builtins.print"), patch("time.sleep") as pause, patch("subprocess.run", run):
                    if error:
                        with self.assertRaisesRegex(SystemExit, error):
                            exec(replay, {})
                        self.assertFalse(dest.with_suffix(".png").exists())
                        if frames[-1] in {"invalid", "blank"}:
                            failed = Path(folder, "failed-capture.png")
                            self.assertEqual(failed.read_bytes(), frames[-1].encode())
                    else:
                        exec(replay, {})
                        self.assertEqual(dest.with_suffix(".png").read_bytes(), b"visible")
                        self.assertFalse(Path(folder, "failed-capture.png").exists())
                self.assertEqual(remaining, [])
                if frames[0] == "visible":
                    pause.assert_not_called()
                if frames[:7] == ["blank"] * 7:
                    delays = [call.args[0] for call in pause.call_args_list]
                    self.assertEqual(delays, [0.4, 0.8, 1.6, 3.2, 4, 4, 4])

    def test_stalled_apps_capture_requires_a_fresh_frame_and_the_same_checkpoint(self):
        from unittest.mock import patch
        replay = self.checkpoint_script()
        for case in ("delayed", "changed", "expired"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                source, dest = Path(folder, "source.json"), Path(folder, "capture.json")
                source.write_text('{"scenario":"apps-empty","passed":true,"networkAttempts":0,'
                                  '"keychainLoaded":false,"pushRegistrationRequested":false,"processIdentifier":17}')
                args = ["-", str(source), str(dest), "apps-empty", "device", "bundle"]
                captures = []

                def run(command, *, timeout, **options):
                    if command == ["check-frame"]:
                        self.assertEqual(options["stdin"].read(), b"complete")
                        return subprocess.CompletedProcess(command, 0)
                    self.assertEqual(command[:-1], ["xcrun", "simctl", "io", "device", "screenshot"])
                    candidate = command[-1]
                    self.assertFalse(candidate.exists())
                    captures.append(timeout)
                    # The hosted retry was cut off after 90s. Model a delayed
                    # reply and one that also exceeds the new limit.
                    if len(captures) == 1 or timeout < (121 if case == "expired" else 95):
                        candidate.write_bytes(b"partial")
                        raise subprocess.TimeoutExpired(command, timeout)
                    if case == "changed":
                        source.write_bytes(source.read_bytes().replace(b'17}', b'18}'))
                    candidate.write_bytes(b"complete")
                    return subprocess.CompletedProcess(command, 0)

                with patch("sys.argv", args), patch.dict(os.environ, VAPOR_IOS_FRAME_CHECK="check-frame"), \
                        patch("builtins.print"), patch("subprocess.run", run):
                    if case == "delayed":
                        exec(replay, {})
                        self.assertEqual(dest.with_suffix(".png").read_bytes(), b"complete")
                    else:
                        message = "checkpoint changed" if case == "changed" else "timed out"
                        with self.assertRaisesRegex(SystemExit, message):
                            exec(replay, {})
                        self.assertFalse(dest.with_suffix(".png").exists())
                self.assertEqual(captures, [20, 120])

    def test_stalled_validator_rereads_the_same_png_once_without_repeating_the_action(self):
        from unittest.mock import patch
        replay = self.checkpoint_script()
        for retry, error in [(0, None), (1, "Could not verify"), (None, "Frame validation timed out")]:
            with self.subTest(retry=retry), tempfile.TemporaryDirectory() as folder:
                source, dest = Path(folder, "source.json"), Path(folder, "capture.json")
                source.write_text('{"scenario":"mission-detail","passed":true,"networkAttempts":0,'
                                  '"keychainLoaded":false,"pushRegistrationRequested":false}', encoding="utf-8")
                args = ["-", str(source), str(dest), "mission-detail", "device", "bundle"]
                captures, checks = [], []

                def run(command, *, timeout, **options):
                    if command != ["check-frame"]:
                        self.assertEqual(command[:-1], ["xcrun", "simctl", "io", "device", "screenshot"])
                        captures.append(command[-1])
                        command[-1].write_bytes(b"same capture")
                        return subprocess.CompletedProcess(command, 0)
                    checks.append(timeout)
                    self.assertEqual(options["stdin"].read(), b"same capture")
                    # A loaded runner failed to start the decoder in both 10s and 30s.
                    if timeout < 45 or retry is None:
                        raise subprocess.TimeoutExpired(command, timeout)
                    return subprocess.CompletedProcess(command, retry)

                with patch("sys.argv", args), patch.dict(os.environ, VAPOR_IOS_FRAME_CHECK="check-frame"), \
                        patch("builtins.print"), patch("subprocess.run", run):
                    if error:
                        with self.assertRaisesRegex(SystemExit, error):
                            exec(replay, {})
                    else:
                        exec(replay, {})
                        self.assertEqual(dest.with_suffix(".png").read_bytes(), b"same capture")
                self.assertEqual(len(captures), 1)
                self.assertEqual(checks, [10, 90])
                if retry is None:
                    self.assertFalse(dest.with_suffix(".png").exists())
                    self.assertEqual(Path(folder, "failed-capture.png").read_bytes(), b"same capture")

    def test_checkpoint_requires_its_own_attachment_even_with_a_longer_name(self):
        script = ROOT / "scripts/replay-ios-share.py"
        source = script.read_text(encoding="utf-8")
        segment = source[source.index("def checkpoint_attachment("):source.index("def validate_attachment(")]
        import sys
        context = {"sys": sys}
        exec(compile(segment, str(script), "exec"), context)
        match = context["checkpoint_attachment"]
        page = "ios-turn-image-page"
        review = page + "-review"
        rows = [{"suggestedHumanReadableName": name + "_0_7B58.png", "exportedFileName": name + ".png"}
                for name in (review, page)]
        self.assertEqual(match(rows, page), page + ".png")
        self.assertEqual(match(rows, review), review + ".png")
        for invalid in (rows[:1], rows + rows[1:]):
            with self.assertRaises(SystemExit):
                match(invalid, page)

    def test_prebuilt_replay_rejects_sideways_landscape_attachments(self):
        import struct
        import sys
        script = ROOT / "scripts/replay-ios-share.py"
        source = script.read_text(encoding="utf-8")
        segment = source[source.index("def checkpoint_attachment("):source.index("def validate_attachment(")]
        context = {"sys": sys}
        exec(compile(segment, str(script), "exec"), context)
        check = context["check_png"]
        prefix = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR"
        portrait = prefix + struct.pack(">II", 1179, 2556)
        wide = prefix + struct.pack(">II", 2556, 1179)
        for name in ("ios-turn-image-wide", "ios-turn-image-withdrawn", "Shared tab landscape", "Review handoff landscape"):
            check(wide, name, host_capture=True)
            check(portrait, name, host_capture=False)  # XCUIScreen can store an orientation tag.
            for invalid in (portrait, prefix, wide[:22], b""):
                with self.assertRaises(SystemExit):
                    check(invalid, name, host_capture=True)
        check(portrait, "ios-turn-image-page", host_capture=True)

    def test_access_shards_cover_the_full_journey_once_on_each_runtime(self):
        import json
        from unittest.mock import patch
        journeys = json.loads((ROOT / "vlint.journeys.json").read_bytes())["journeys"]
        script = ROOT / "scripts/replay-ios-share.py"
        source = script.read_text(encoding="utf-8")
        plan = compile(source[:source.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        with tempfile.TemporaryDirectory() as folder:
            def selected(journey):
                context = {"__file__": str(script)}
                with patch("sys.argv", [str(script), "phone", folder, journey]):
                    exec(plan, context)
                return context["selected"]

            self.assertIn("ipad-home", self.jobs["ios-journey"])
            self.assertEqual(journeys["ipad-home"]["run"], ["scripts/replay-ios.sh", "ipad-home"])
            ipad = ("ios-pad-portrait", "ios-pad-landscape", "ios-pad-reader")
            self.assertEqual(selected("ipad-home"), [("PadHomeTests", ipad)])
            self.assertEqual([s["image"] for s in journeys["ipad-home"]["steps"]], [n + ".png" for n in ipad])
            self.assertNotIn("PadHomeTests", dict(selected("composer-history")))
            for runtime in (17, 26):
                Path(folder, "runner.json").write_text('{"runtimeVersion":"%d.0"}' % runtime)
                for group in ("ci", "writing", "composer-history"):
                    kept = dict(selected(group))["SessionRowActionTests/testKeepRunningSessionAndReviewANewPromptAfterRefusal"]
                    self.assertEqual([name + ".png" for name in kept],
                                     [step["image"] for step in journeys["ios-session-mission"]["steps"]])
                    session = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
                    self.assertEqual(re.findall(r'checkpoint\("(ios-session-(?:keep|kept|declined|prompt|queued))", in: app\) \{', session),
                                     list(kept))
                    grid = dict(selected(group))["MissionGridTests"]
                    self.assertEqual(grid, ("ios-mixed-sessions", "ios-mixed-paused", "ios-mixed-original", "ios-mixed-wide",
                                            "ios-mixed-withdrawal", "ios-mixed-recovered", "ios-mixed-session-detail",
                                            "ios-mixed-reading"))
                    self.assertEqual([name + ".png" for name in grid],
                                     [step["image"] for step in journeys["ios-mission-grid"]["steps"]])
                    chats = [frames for suite, frames in selected(group) if suite == "MissionQuestionTests"]
                    self.assertEqual(chats, [("ios-mission-check", "ios-mission-pending", "ios-mission-found", "ios-mission-open", "ios-mission-choices")])
                    self.assertEqual([name + ".png" for name in chats[0]],
                                     [step["image"] for step in journeys["ios-mission-question"]["steps"]])
                access = selected("host-access")
                microphone = [frame for frame in dict(access)["CompanionRecoveryTests"]
                              if frame.startswith("ios-microphone-")]
                self.assertEqual(microphone, ["ios-microphone-off", "ios-microphone-allowed",
                                              "ios-microphone-blocked", "ios-microphone-ready",
                                              "ios-microphone-revoked"])
                self.assertEqual([name + ".png" for name in microphone],
                                 [step["image"] for step in journeys["ios-access-and-hosts"]["steps"]
                                  if step["image"].startswith("ios-microphone-")])
                styles = [name for name in dict(access)["CompanionRecoveryTests"] if name.startswith("ios-text-")]
                self.assertEqual(styles, ["ios-text-reading", "ios-text-code"])
                self.assertEqual([name + ".png" for name in styles],
                                 [step["image"] for step in journeys["ios-access-and-hosts"]["steps"]
                                  if step["image"].startswith("ios-text-")])
                books = dict(access)["ForumInlinePanelTests/testSwipeFromThreadReturnsToForumThenOpenAppsFromSettings"]
                self.assertIn("ios-apps-layout", books)
                self.assertEqual([name + ".png" for name in books if name.startswith("ios-apps-")],
                                 [step["image"] for step in journeys["ios-access-and-hosts"]["steps"]
                                  if step["image"].startswith("ios-apps-")])
                documents = dict(access)["ForumInlinePanelTests/testReadAnAgentCardAndItsOriginalSourceInTheThread"]
                self.assertEqual(documents, ("ios-forum-card", "ios-forum-code", "ios-forum-fallback", "ios-forum-reopened"))
                self.assertEqual([name + ".png" for name in documents],
                                 [step["image"] for step in journeys["ios-forum-documents"]["steps"]])
                sketch = dict(access)["ForumInlinePanelTests/testFindAnIllustratedReplyBeyondTheFirstPageAndReturnToSearch"]
                self.assertEqual(sketch, ("ios-sketch-result", "ios-sketch-drawing", "ios-sketch-enlarged",
                                          "ios-sketch-source", "ios-sketch-thread", "ios-sketch-return"))
                self.assertEqual([name + ".png" for name in sketch],
                                 [step["image"] for step in journeys["ios-forum-sketch"]["steps"]])
                media = selected("session-media")
                details = selected("session-details")
                layout_group = selected("session-layout")
                self.assertEqual([case for case, _ in layout_group], [
                    "SessionRowActionTests/testReviewSessionTabsAfterAChangeAndKeepPersonalEdits",
                ])
                self.assertEqual(journeys["ios-session-tabs"]["run"], ["scripts/replay-ios.sh", "session-layout"])
                actions = selected("session-actions")
                tabs = dict(actions)["PhonePanelTests"]
                self.assertEqual([name + ".png" for name in tabs],
                                 [step["image"] for step in journeys["ios-panel-pins"]["steps"]])
                panel = (ROOT / "ios/UITests/PhonePanelTests.swift").read_text()
                self.assertEqual(re.findall(r'capture\("(ios-tabs-[-a-z]+)"\)', panel), list(tabs))
                combined = access + media + details + layout_group + actions
                self.assertEqual(combined, selected("access"))
                self.assertEqual(len(dict(combined)), len(combined))
                frames = [frame for _, checkpoints in combined for frame in checkpoints]
                self.assertEqual(len(set(frames)), len(frames))
                self.assertEqual("IOSTabTests" in dict(actions), runtime >= 26)
                self.assertEqual("IOSTabScreenTests" in dict(actions), runtime >= 26)
                if runtime >= 26:
                    self.assertEqual(dict(actions)["IOSTabScreenTests"], (
                        "Shared tab on Studio", "Shared tab local setup", "Shared tab portrait",
                        "Review handoff portrait initial", "Review handoff panned", "Review handoff portrait 9 am",
                        "Review handoff portrait 11 am", "Review handoff portrait 10 am", "Shared tab zoomed",
                        "Shared tab landscape", "Review handoff landscape", "Shared tab returned", "Shared tab stopped",
                    ))
                self.assertIn("CompanionRecoveryTests", dict(access))
                for group in ("draft-recovery", "writing", "ci"):
                    interval = dict(selected(group))["MissionScheduleTests"]
                    self.assertEqual([name + ".png" for name in interval],
                                     [step["image"] for step in journeys["ios-mission-schedule-review"]["steps"]])
                    checks = (ROOT / "ios/UITests/MissionScheduleTests.swift").read_text()
                    self.assertEqual(re.findall(r'capture\("(ios-interval-[-a-z]+)"\)', checks), list(interval))
                    self.assertEqual(checks.count("QuestionFrame.request(name)"), 1)
                    self.assertEqual(checks.count("app.state == .runningForeground, showing()"), 2)
                    self.assertIn('attachScreen("ios-mission-check-failed")', checks)
                    preview = checks.split("func preview(_ code: String)", 1)[1].split("func closedPreview", 1)[0]
                    self.assertEqual(preview.count("pressConfirmedButton(scan,"), 1)
                    self.assertIn('attachScreen("schedule-scanner-missing")', preview)
                    self.assertEqual(preview.count("tapSheetTarget(simulated,"), 1)
                    self.assertIn('name == "ios-interval-draft"',
                                  (ROOT / "ios/UITests/QuestionFrame.swift").read_text())
                    frames = dict(selected(group))["PromptDraftRecoveryTests"]
                    notes = [name for name in frames if name.startswith("ios-notes-")]
                    self.assertEqual([name + ".png" for name in notes],
                                     [step["image"] for step in journeys["ios-meeting-notes"]["steps"]])
                    source = (ROOT / "ios/UITests/PromptDraftRecoveryTests.swift").read_text()
                    self.assertEqual(re.findall(r'captureNote\("(ios-notes-[-a-z]+)"\) \{', source), notes)
                    self.assertEqual(source.count("QuestionFrame.request(name)"), 1)
                    self.assertIn('name == "ios-notes-recovered"', (ROOT / "ios/UITests/QuestionFrame.swift").read_text())
                    for body, first in ((checks, interval[0]), (source, notes[0])):
                        self.assertIn('addTeardownBlock { try QuestionFrame.endGroup(startingAt: "' + first + '") }',
                                      body.split("QuestionFrame.request(name)", 1)[0])
                groups = {"session-media": dict(media), "session-actions": dict(actions)}
                for journey, test, shard in [
                    ("ios-nearby-folder", "testNearbyFolderReturnsToTheSameListAndClosesOnDisconnect", "session-media"),
                    ("ios-nearby-file", "testNearbyFilePreviewReplacesTextWithPNGAndDisconnects", "session-media"),
                    ("ios-nearby-reading", "testReadOneSharedPDFAndClearItOnDisconnect", "session-media"),
                    ("ios-turn-image", "testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage", "session-media"),
                    ("ios-reply-practice", "testReviewAPracticeReplyAndKeepTheDraftOnReturn", "session-actions"),
                    ("ios-turn-reply", "testReadOneOriginalReplyFoldAndRecoverAfterWithdrawal", "session-actions"),
                ]:
                    self.assertEqual(journeys[journey]["run"], ["scripts/replay-ios.sh", shard])
                    checkpoints = groups[shard]["SessionRowActionTests/" + test]
                    self.assertEqual([name + ".png" for name in checkpoints],
                                     [step["image"] for step in journeys[journey]["steps"]])
                self.assertIn("SessionRowActionTests/testLiveChangesKeepTheSelectedChapterReadableAndRetireItOnDisconnect", dict(media))
                self.assertIn("SessionRowActionTests/testSummaryHistoryClosesWhenUpdatesPause", dict(details))
                # The scan action needs a session wrapper even with synthetic transport.
                preview = (ROOT / "Sources/VaporIOS/IOSPreview.swift").read_text()
                binding = preview.partition("let sessionBound =")[2].partition("return TaskRecord(")[0]
                self.assertIn('"session-apps"', binding)
                layout = dict(layout_group)["SessionRowActionTests/testReviewSessionTabsAfterAChangeAndKeepPersonalEdits"]
                self.assertEqual([name + ".png" for name in layout],
                                 [step["image"] for step in journeys["ios-session-tabs"]["steps"]])
                installed = dict(actions)["SessionRowActionTests/testOpenAnInstalledAppAndReopenThePrivateItem"]
                self.assertEqual([name + ".png" for name in installed],
                                 [step["image"] for step in journeys["ios-installed-app"]["steps"]])
                images = dict(details)["SessionRowActionTests/testForumOpensOnlyTheReferencedShareAndReturnsAfterWithdrawal"]
                self.assertEqual([name + ".png" for name in images],
                                 [step["image"] for step in journeys["ios-forum-image"]["steps"]])
                music = dict(details)["SessionRowActionTests/testMusicRestoresTwoTakesAndLinksOnlyTheChosenScore"]
                self.assertEqual([name + ".png" for name in music],
                                 [step["image"] for step in journeys["ios-session-music"]["steps"]])
                frames = dict(details)["SessionRowActionTests/testCheckQuestionReceiptAfterLostDeliveryResponse"]
                self.assertEqual([name + ".png" for name in frames],
                                 [step["image"] for step in journeys["ios-session-question"]["steps"]])
                self.assertIn("SessionRowActionTests/testReturningFromALaterSessionKeepsTheListPosition", dict(actions))
        matrix = next(line for line in self.jobs["ios-journey"].splitlines() if "journey: [" in line)
        for shard in ("host-access", "session-media", "session-details", "session-layout", "session-actions"):
            self.assertIn(shard, matrix)
            self.assertIn('== "' + shard + '"', (ROOT / "scripts/replay-ios.sh").read_text())

    def test_new_tab_after_forum_selection_requires_the_settled_new_tab_button(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        case = source.split("func testNewTabFindsAppsAndTheExactSharedItemAfterClosingEveryTab", 1)[1]
        selected = case.split(r"XCTAssertTrue(forum.wait(for: \.isSelected", 1)[1]
        press, result = selected.split('tap("app.music")', 1)
        self.assertEqual(press.count("pressConfirmedButton("), 1)
        self.assertIn('app.buttons.matching(identifier: "vapor.panel.new")', press)
        self.assertIn('NSPredicate(format: "label == %@", "New tab")', press)
        self.assertIn('guard pressConfirmedButton(newTab, in: app, "New tab", current: { forum.isSelected })', press)
        self.assertNotRegex(press, r"\.isHittable|tap\(|\.press\(")
        self.assertIn(r"music.wait(for: \.isSelected, toEqual: true", result)
        self.assertIn('XCTAssertEqual(app.buttons.matching(identifier: "vapor.panel.tab.music").count, 1)', result)

    def test_links_reads_the_settled_sheet_offer_once_then_checks_the_first_page(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        case = source.split("func testNewTabFindsAppsAndTheExactSharedItemAfterClosingEveryTab", 1)[1].split("\n    }", 1)[0]
        open_link = case.split('tap("app.links")', 1)[1]
        self.assertNotIn('tap("open.links")', open_link)
        self.assertEqual(open_link.count(".tap()"), 1)
        self.assertIn("read.coordinate(withNormalizedOffset:", open_link)
        ready, result = open_link.split(".tap()", 1)
        for condition in ("assertSheetTarget(read,", "read.isEnabled", "runningForeground",
                          '"Test flight"', '"Read shared link"', "XCTAssertFalse(pages.exists)"):
            self.assertIn(condition, ready)
        self.assertIn("pages.waitForExistence(timeout: 8)", result)
        self.assertIn('XCTAssertEqual(pages.label, "Page 1 of 2")', result)
        self.assertIn('capture("ios-panel-missing-page")', result)
        self.assertIn('capture("ios-panel-reading")', result)
        self.assertNotRegex(open_link, r"\b(?:while|repeat)\b|sleep\(")

    def test_schedule_draft_requires_one_live_edit_press_before_inspecting_the_draft(self):
        source = (ROOT / "ios/UITests/MissionScheduleTests.swift").read_text()
        start = source.split("func openSchedule() -> Bool {", 1)[1].split("guard openSchedule()", 1)[0]
        self.assertEqual(start.count("pressConfirmedButton("), 1)
        self.assertNotRegex(start, r"\.(?:tap|press)\(|tapSheetTarget\(|\b(?:while|repeat)\b")
        position = 0
        for step in ("waitForToolbarButton(start, in: app, timeout: 12)",
                     'pressConfirmedButton(start, in: app, "Edit schedule", current:',
                     'start.label == "Edit schedule" && !draft.exists',
                     'attachScreen("schedule-edit-unavailable")', "return false"):
            position = start.index(step, position) + len(step)
        self.assertEqual(source.count("guard openSchedule() else { return }"), 2)
        self.assertIn("guard draft.waitForExistence(timeout: 8)", source)
        self.assertIn('attachScreen("schedule-draft-missing")', source)
        self.assertIn('XCTAssertEqual(draft.value as? String, "Check every two hours.")', source)

    def test_checked_schedule_closes_once_before_testing_the_visible_edit_button(self):
        source = (ROOT / "ios/UITests/MissionScheduleTests.swift").read_text()
        closed = source.split('capture("ios-interval-checked")', 1)[1].split("\n    }", 1)[0]
        self.assertEqual(closed.count("tapSheetTarget("), 1)
        self.assertNotRegex(closed, r"start\.isHittable|start\.wait\(|\.(tap|press)\(|openSchedule\(")
        position = 0
        for step in ('tapSheetTarget(target("vapor.schedule.close", "Close"), in: app, "Close")',
                     "XCTAssertTrue(waitForToolbarButton(start, in: app, timeout: 8))", "XCTAssertFalse(check.exists)"):
            position = closed.index(step, position) + len(step)

    def test_schedule_scans_the_current_draft_once_after_capture(self):
        source = (ROOT / "ios/UITests/MissionScheduleTests.swift").read_text()
        preview = source.split("func preview(_ code: String)", 1)[1].split("func closedPreview", 1)[0]
        self.assertNotRegex(preview, r"\.(?:tap|press)\(|\b(?:while|repeat)\b|sleep\(")
        self.assertEqual(preview.count("pressConfirmedButton("), 1)
        self.assertEqual(preview.count("tapSheetTarget("), 1)
        position = 0
        for step in ('let simulated = app.buttons["vapor.schedule.fixture"]',
                     r"scan.wait(for: \.isHittable, toEqual: true, timeout: 10)",
                     'guard pressConfirmedButton(scan, in: app, "Scan Mac code", duration: 0.25, current:',
                     'draft.value as? String == "Check every two hours."', "!request.exists", "!simulated.exists",
                     r"simulated.wait(for: \.isHittable, toEqual: true, timeout: 10)", "simulated.isEnabled",
                     'attachScreen("schedule-scanner-missing")', "return XCTFail(", "tapSheetTarget(simulated,",
                     'XCTAssertEqual(match.label, "Match " + code)'):
            position = preview.index(step, position) + len(step)

    def test_tab_name_survives_one_press_on_the_live_keyboard_control(self):
        source = (ROOT / "ios/UITests/PhonePanelTests.swift").read_text()
        edit = source.split('let name = "Scores"', 1)[1].split('tap(button("earlier")', 1)[0]
        self.assertNotRegex(edit, r"\btap\(|\.press\(|tapSheetTarget\(|\b(?:while|repeat)\b|sleep\(")
        self.assertEqual(edit.count("pressConfirmedButton("), 1)
        position = 0
        for step in ("field.typeText(name)", 'button("save").wait(',
                     'let hide = app.buttons["vapor.form.hide-keyboard"]',
                     r"hide.wait(for: \.isHittable, toEqual: true, timeout: 10)",
                     'guard pressConfirmedButton(hide, in: app, "Hide keyboard", current:',
                     "keyboard.exists", "field.value as? String == name",
                     "keyboard.waitForNonExistence(timeout: 8)", 'capture("ios-panel-keyboard-open")',
                     "return XCTFail(", "XCTAssertFalse(hide.exists)", "XCTAssertEqual(field.value as? String, name)"):
            position = edit.index(step, position) + len(step)

    def test_compact_editor_keeps_native_burst_and_single_key_receipts_separate(self):
        flow = (ROOT / "ios/UITests/ComposerHistoryTests.swift").read_text()
        self.assertIn("leavePrompt(compact: true, nativeBurst: true)", flow)
        self.assertIn("leavePrompt(compact: true)", flow)
        self.assertIn('let text = compact ? "Plan\\nNext"', flow)
        self.assertIn("leavePrompt(compact: false, nativeBurst: true)", flow)
        self.assertIn("leavePrompt(compact: false)", flow)
        self.assertIn('app.launchEnvironment["VAPOR_IOS_COMPACT_BURST"] = compact ? "1" : "regular"', flow)
        self.assertIn('for text in ["Plan\\nNext", "Review the meeting\\nKeep the draft", "sample"]', flow)
        prompt = flow.split("private func leavePrompt(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(prompt.count("prompt.typeText("), 1)
        self.assertNotIn("enterText(", prompt)
        self.assertIn('if !compact && !nativeBurst { capture("ios-prompt-unfocused"', prompt)
        self.assertIn('if !nativeBurst { capture("ios-prompt-large-text"', prompt)
        self.assertIn('capture(compact ? "failed-compact-input" : "failed-escape-input"', prompt)
        self.assertIn("let complete = nativeBurst ? waitForPromptValue(text, in: prompt)", prompt)
        self.assertIn(": enterPromptKeys(text, type: { prompt.typeText($0) }, received: { waitForPromptValue($0, in: prompt) })", prompt)
        self.assertIn('capture("failed-escape-text"', prompt)
        checked = prompt.index('guard prompt.value as? String == text')
        self.assertLess(prompt.index("prompt.typeText("), checked)
        self.assertLess(checked, prompt.index('app.buttons["Move up one line"]'))
        self.assertLess(prompt.index("hide.tap()"), prompt.index("XCTAssertEqual(prompt.value as? String, text)"))
        self.assertLess(prompt.index('tapSheetTarget(app.buttons["Cancel"]'), prompt.rindex("XCTAssertEqual(prompt.value as? String, text)"))
        self.assertIn("enterPromptKeys(text", prompt)
        shared = (ROOT / "ios/UITests/TapTarget.swift").read_text()
        helper = shared.split("func enterPromptKeys(", 1)[1].split("\n}", 1)[0]
        self.assertEqual(helper.count("type("), 1)
        self.assertIn("guard received(prefix) else { return false }", helper)
        app = (ROOT / "Sources/VaporIOS/IOSPromptEditor.swift").read_text()
        self.assertIn('#if DEBUG && targetEnvironment(simulator)\n        private static var promptBurstStarted', app)
        insert = app.split("private func promptBurst(", 1)[1].split("\n        #endif", 1)[0]
        fixture = (ROOT / "Sources/VaporIOS/IOSPreview.swift").read_text()
        flag = fixture.split("#if targetEnvironment(simulator)\n    static var promptBurst: String? {", 1)[1].split("#endif", 1)[0]
        self.assertIn('guard draftTestID != nil else { return nil }', flag)
        self.assertIn('let mode = ProcessInfo.processInfo.environment["VAPOR_IOS_COMPACT_BURST"]', flag)
        self.assertIn('if current == .compactPrompt, mode == "1" { return "Plan\\nNext" }', flag)
        self.assertIn('if current == .sessionRowActions, mode == "regular" { return "Review the meeting\\nKeep the draft" }', flag)
        self.assertTrue(flag.rstrip().endswith("return nil\n    }"))
        for gate in ("let text = IOSPreviewScenario.promptBurst", "!Self.promptBurstStarted",
                     "textView.isFirstResponder", "textView.text.isEmpty", "parent.text.isEmpty",
                     'for key in text', "textView.text == prefix", "parent.text == prefix"):
            self.assertIn(gate, insert)
        self.assertLess(insert.index("Self.promptBurstStarted = true"), insert.index("textView.insertText("))
        self.assertEqual(insert.count("textView.insertText("), 1)
        self.assertNotRegex(insert, r"\.text\s*=(?!=)|\.edit\(|\.tap\(|\.sleep\(|\bawait\b")

    def test_escape_needs_the_focused_accessory_before_and_after_one_edit(self):
        source = (ROOT / "ios/UITests/ComposerHistoryTests.swift").read_text()
        flow = source.split("private func leavePrompt(compact: Bool,", 1)[1].split("private func enterText(", 1)[0]
        self.assertEqual(flow.count("enterPromptKeys(text,"), 1)
        self.assertNotIn("enterText(", flow)
        self.assertNotRegex(flow, r"prompt\.(?:press|tap)\(")
        before, after = flow.split("enterPromptKeys(text,")
        self.assertEqual(flow.count("tapSheetTarget(prompt,"), 1)
        focus = 'tapSheetTarget(prompt, in: app, "Prompt", briefPress: true)'
        self.assertLess(before.index("waitForToolbarButton(prompt, in: app, timeout: 8)"), before.index(focus))
        self.assertLess(before.index(focus), before.index("keyboard.waitForExistence("))
        self.assertIn('capture("failed-escape-target"', before)
        self.assertIn("keyboard.waitForExistence(timeout: 5)", before)
        for section in (before, after):
            self.assertIn("waitForToolbarButton(hide, in: app, timeout: 5)", section)
            self.assertIn('capture("failed-escape-', section)
        self.assertEqual(after.count("hide.tap()"), 1)
        self.assertIn('app.buttons["Move up one line"].tap()', after)
        self.assertIn("hide.waitForNonExistence", after)
        self.assertIn("keyboard.waitForNonExistence", after)
        self.assertIn("XCTAssertEqual(prompt.value as? String, text)", after)

    def test_shared_tab_switch_requires_one_press_on_a_settled_off_row(self):
        source = (ROOT / "ios/UITests/IOSTabTests.swift").read_text()
        local = source.split('let local = app.switches["ios.browser.local"]', 1)[1]
        flow = local.split('tapSheetTarget(open, in: app, "Open shared tab")', 1)[0]
        self.assertEqual(flow.count("pressSheetSwitchOn(local,"), 1)
        self.assertIn("guard pressSheetSwitchOn(local,", flow)
        self.assertIn('capture("Shared tab switch unavailable", diagnostic: true)', flow)
        self.assertNotRegex(flow, r"\.(?:tap|press)\(")
        self.assertIn('XCTAssertEqual(local.value as? String, "0")', flow)
        self.assertIn("guard confirmSheetSwitchOn(", flow.split("pressSheetSwitchOn(local,", 1)[1])
        self.assertIn('checkpoint: { capture("Shared tab local setup") }', flow)
        self.assertIn("read: { local.value as? String }", flow)
        self.assertIn("return XCTFail(", flow)
        helpers = (ROOT / "ios/UITests/TapTarget.swift").read_text()
        control = helpers.split("func pressSheetSwitchOn(", 1)[1].split("\n}", 1)[0]
        self.assertNotRegex(control, r"\.(?:tap|press)\(|\.isHittable")
        self.assertEqual(control.count("pressSheetCenter("), 1)
        self.assertIn("duration: 0.25", control)
        for guard in ("try? control.snapshot()", "row.elementType == .switch",
                      "row.isEnabled", 'row.value as? String == "0"'):
            self.assertIn(guard, control)

    def test_live_control_center_fails_closed_before_the_single_press(self):
        helpers = (ROOT / "ios/UITests/TapTarget.swift").read_text()
        button = helpers.split("func pressConfirmedButton(", 1)[1].split("\n}", 1)[0]
        self.assertIn("duration: TimeInterval = 0.15", button)
        self.assertEqual(button.count("pressSheetCenter("), 1)
        self.assertIn("duration: duration, current: current", button)
        control = helpers.split("func pressSheetCenter(", 1)[1].split("\n}", 1)[0]
        self.assertNotRegex(control, r"\.tap\(|\.isHittable|window\.coordinate\(")
        self.assertEqual(control.count(".press("), 1)
        self.assertIn("duration: TimeInterval,", control)
        step = 0
        for guard in ("app.state == .runningForeground", "measureSheetTarget(", "read: readyFrame",
                      "result.stable", "current()", "sheetControlCenter(frame, in: window.frame, confirming: readyFrame())",
                      "return false", "control.coordinate(withNormalizedOffset: point).press(forDuration: duration)",
                      "return true"):
            step = control.index(guard, step) + len(guard)
        point = helpers.split("func sheetControlCenter(", 1)[1].split("\n}", 1)[0]
        for check in ("current == frame", "bounds.contains(frame)", "min(frame.width, frame.height)",
                      "CGVector(dx: 0.5, dy: 0.5)"):
            self.assertIn(check, point)

    def test_a_cold_toolbar_snapshot_precedes_every_live_hit_query(self):
        source = (ROOT / "ios/UITests/TapTarget.swift").read_text()
        self.assertIn("func waitForToolbarButton(", source)
        check = source.split("func waitForToolbarButton(", 1)[1].split("\n}", 1)[0]
        self.assertEqual(check.count("isHittable"), 1)
        before, after = check.split("button.isHittable")
        for guard in ("SheetTransitionPoll(", "app.state == .runningForeground",
                      "try? button.snapshot()", "snapshot.isEnabled", "let frame =",
                      "!frame.isEmpty", "!frame.isInfinite", "app.frame.contains(frame)",
                      "min(frame.width, frame.height)"):
            self.assertIn(guard, before)
        self.assertIn("poll.nextDelay(", after)
        self.assertNotIn(".tap()", check)

    def test_composer_after_launch_requires_a_single_settled_new_session_tap(self):
        source = (ROOT / "ios/UITests/ComposerHistoryTests.swift").read_text()
        self.assertIn("private func tapNewSession(", source)
        helper = source.split("private func tapNewSession(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("waitForToolbarButton(button, in: app, timeout: timeout)", helper)
        steps = ["waitForToolbarButton(button,", "let bounds = window.frame", "assertSheetTarget(button,",
                 "app.state == .runningForeground", "window.frame == bounds", "bounds.contains(frame)",
                 "button.isEnabled", "button.isHittable", "button.frame == frame", "button.tap()"]
        positions = [helper.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(helper.count(".tap()"), 1)
        self.assertNotRegex(helper, r"coordinate\(|tapSheetTarget\(|\b(?:while|repeat)\b")
        history = source.split("func testSearchingPastPrompts", 1)[1].split("\n    }", 1)[0]
        self.assertLess(history.index("guard editor.wait("), history.index("editor.tap()"))
        self.assertIn('capture("failed-new-session-editor"', history)
        self.assertEqual(history.count("tapNewSession("), 1)
        for method in ("leavePrompt(", "testSearchingPastPrompts", "testHistoryRecoversBothDrafts", "testAttachmentHelp"):
            case = source.split("func " + method, 1)[1].split("\n    }", 1)[0]
            launches = case.split("app.launch()")[1:]
            self.assertTrue(launches)
            for launched in launches:
                self.assertTrue(launched.lstrip().startswith("tapNewSession(in: app"))
                self.assertRegex(launched, r"(?:prompt|editor)\.wait(?:ForExistence)?\(")

    def test_attachment_context_switch_checks_both_destinations_after_one_settled_tap(self):
        source = (ROOT / "ios/UITests/ComposerHistoryTests.swift").read_text()
        test = source.split("func testAttachmentHelpOpensNoPickerAndSwitchingMacDropsPhoneContext()", 1)[1].split("\n    }", 1)[0]
        self.assertIn('("laptop", "MacBook"), ("studio", "Mac Studio")', test)
        self.assertEqual(test.count("tapSheetTarget(chooser,"), 1)
        self.assertEqual(test.count("tapSheetTarget(host,"), 1)
        self.assertNotRegex(test, r"\b(?:chooser|mac|host)\.tap\(")
        self.assertIn("XCUIScreen.main.screenshot()", test)
        after = test.split("tapSheetTarget(host,", 1)[1]
        self.assertLess(after.index("host.waitForNonExistence(timeout: 5), !menu.exists"), after.index("waitForSheetValue(name,"))
        self.assertIn("read: { chooser.value as? String }", after)
        helper = (ROOT / "ios/UITests/TapTarget.swift").read_text().split("func waitForSheetValue(", 1)[1].split("\n}", 1)[0]
        self.assertLess(helper.index("if read() == expected { return true }"), helper.index("poll.nextDelay("))
        self.assertNotIn(".tap(", helper)
        self.assertIn("remove.waitForNonExistence", after)
        self.assertIn('XCTAssertFalse(app.staticTexts["Time zone UTC"].exists)', after)
        self.assertIn('XCTAssertEqual(editor.value as? String, "Keep my draft")', after)

    def test_draft_history_checks_one_delete_before_replacing_the_prompt(self):
        source = (ROOT / "ios/UITests/ComposerHistoryTests.swift").read_text()
        case = source.split("func testHistoryRecoversBothDrafts", 1)[1].split("\n    }", 1)[0]
        press = 'pressKeyboardKey("delete", on: app.keyboards.firstMatch, in: app)'
        self.assertEqual(case.count(press), 1)
        edit = case.split(press, 1)[1].split("editor.typeText(later)", 1)[0]
        self.assertNotRegex(edit, r"\.(?:tap|press|typeText|typeKey)\(|pressKeyboardKey\(")
        self.assertIn("exists == YES AND (value == nil OR value == '')", edit)
        self.assertLess(edit.index("guard empty.evaluate(with: editor)"),
                        edit.index(r"send.wait(for: \.isEnabled, toEqual: false"))
        self.assertIn("XCTAssertTrue(send.exists", edit)
        self.assertIn("for expected in [original, later]", case)

    def test_prompt_history_types_once_after_the_search_keyboard_replaces_the_editor(self):
        source = (ROOT / "ios/UITests/ComposerHistoryTests.swift").read_text()
        test = source.split("func testSearchingPastPromptsPreservesTheNewDraft()", 1)[1].split("\n    }", 1)[0]
        steps = [
            'app.textViews["vapor.compose.prompt"]', 'enterText("Unsent rehearsal note", in: editor)',
            "hideKeyboard.tap()", "hideKeyboard.waitForNonExistence(", "keyboard.waitForNonExistence(",
            'app.textFields["vapor.composer.history.search"]', "openHistory(in: app)",
            "assertVisible(search, in: app)", "tapHistorySearch(search,", "guard keyboard.waitForExistence(",
            "!hideKeyboard.exists", r"search.wait(for: \.isHittable", "search.isEnabled",
            'capture("failed-history-search-focus"',
            'return XCTFail("Search prompts did not take keyboard focus.")',
            "assertVisible(search, in: app, typing: true)",
            'enterText("realy", in: search)', "assertVisible(match, in: app, typing: true)",
            'capture("ios-recent-search"', "match.tap()",
        ]
        positions = [test.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(test.count("tapHistorySearch(search,"), 1)
        focus = source.split("private func tapHistorySearch(", 1)[1].split("\n    }", 1)[0]
        for check in ("measureSheetTarget(", "field.isEnabled", "field.isHittable", "result.stable",
                      "app.state == .runningForeground", "bounds.contains(frame)", "frame.midX", "frame.midY"):
            self.assertIn(check, focus)
        self.assertEqual(focus.count(".tap()"), 1)
        self.assertNotRegex(focus, r"assertTapSize|assertSheetTarget|tapSheetTarget")
        self.assertEqual(test.count("enterText("), 2)
        self.assertNotRegex(test, r"search\.tap\(|\.typeText\(|\.swipe|\b(?:while|repeat)\b")
        self.assertEqual(test.count('XCTAssertEqual(editor.value as? String, "Unsent rehearsal note")'), 2)
        helper = source.split("private func enterText(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(helper.count(".typeText("), 1)
        self.assertIn("XCTAssertEqual(editor.value as? String, text,", helper)

    def test_meeting_recovery_stops_at_a_lost_prompt_key_without_refocusing(self):
        draft = (ROOT / "ios/UITests/PromptDraftRecoveryTests.swift").read_text()
        start = draft.split("private func newSession(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(start.count("prompt.tap()"), 1)
        self.assertEqual(start.count("prompt.typeText(writing)"), 1)
        self.assertEqual(start.count("enterPromptKeys("), 1)
        self.assertNotRegex(start, r"(?m)^\s*(while\s|repeat\s*\{|for\s+\w+\s+in\b)")
        steps = ("prompt.tap()", "keyboardIntroduction.waitForExistence", "if meeting {",
                 "keyboard.waitForExistence(timeout: 5)", "waitForToolbarButton(hide, in: app, timeout: 5)",
                 "enterPromptKeys(writing, type: { tapLetter($0, on: keyboard) }) { prefix in",
                 "waitForPromptValue(prefix, in: prompt)", "app.state == .runningForeground",
                 "prefix == writing || (keyboard.exists && hide.exists && hide.isHittable)", "guard complete else",
                 'capture("ios-meeting-key", in: app)', "XCTFail(", "return app",
                 "} else {", "prompt.typeText(writing)", "checkTyping(writing, in: prompt")
        cursor = 0
        for step in steps:
            cursor = start.index(step, cursor) + len(step)
        # Shift-S opened the accent picker in job 161687898587. Use the
        # settled on-screen key for the initial capital and each later letter.
        self.assertNotIn("typeLetter(", start)
        self.assertEqual(start.count("tapLetter("), 1)
        self.assertNotIn(".typeKey(", start)
        self.assertEqual(start.count(".typeText("), 1)
        self.assertNotRegex(start, r"\.insertText\(|\.paste\(|\.press\(")
        self.assertIn('let draft = "Sample"', draft)
        self.assertIn("let app = newSession(meeting: true, writing: draft)", draft)
        helper = (ROOT / "ios/UITests/TapTarget.swift").read_text()
        self.assertNotIn("func typeLetter(", helper)
        value = helper.split("func waitForPromptValue(", 1)[1].split("\n}", 1)[0]
        self.assertIn("waitForSheetValue(expected, timeout: 5", value)
        self.assertIn("prompt.value as? String", value)
        self.assertNotRegex(value, r"\.(tap|typeText|press)\(")

    def test_meeting_and_mission_resume_the_same_draft_after_keyboard_dismissal(self):
        source = (ROOT / "ios/UITests/PromptDraftRecoveryTests.swift").read_text()
        self.assertNotIn('app.buttons["Hide keyboard"].tap()', source)
        helper = source.split("private func dismissDraftKeyboard(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(helper.count("pressConfirmedButton("), 1)
        self.assertNotRegex(helper, r"\btap\(|\.press\(|tapSheetTarget\(|\b(?:while|repeat)\b|sleep\(|typeText")
        steps = ['app.buttons["Hide keyboard"]', "app.keyboards.firstMatch", "hide.exists || keyboard.exists",
                 "waitForToolbarButton(hide,", 'guard pressConfirmedButton(hide, in: app, "Hide keyboard", current:',
                 "prompt.exists", "prompt.value as? String == draft",
                 "keyboard.waitForNonExistence(timeout: 8)", "hide.waitForNonExistence(timeout: 5)",
                 "app.state == .runningForeground", "prompt.exists", "prompt.value as? String == draft",
                 "!keyboard.exists, !hide.exists", 'capture("ios-draft-keyboard', "XCTFail("]
        pos = -1
        for step in steps:
            pos = helper.index(step, pos + 1)
        self.assertIn('retaining draft: String = "sample"', helper)
        self.assertEqual(source.count("dismissDraftKeyboard(in: app)"), 1)
        meeting = source.split("func testInterruptedMeetingSave", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(meeting.count("dismissDraftKeyboard(in: app, retaining: draft)"), 3)
        self.assertEqual(meeting.count("XCTAssertEqual(prompt.value as? String, draft)"), 5)
        for part, action in zip(meeting.split("openDraftAfterLaunch(in: app)"),
                                ('tap("vapor.meeting.review")', 'tap("Review unsaved meeting")',
                                 'let library = app.buttons["vapor.notes.library"]'), strict=True):
            self.assertLess(part.index("dismissDraftKeyboard(in: app, retaining: draft)"), part.index(action))

    def test_draft_launch_checks_the_toolbar_before_one_new_session_tap(self):
        source = (ROOT / "ios/UITests/PromptDraftRecoveryTests.swift").read_text()
        launch = source.split("private func openDraftAfterLaunch(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(launch.count("tapSheetTarget("), 1)
        self.assertNotRegex(launch, r"\.isHittable|\.(tap|press)\(|\b(?:while|repeat)\b|sleep\(")
        position = 0
        for step in ('let button = app.buttons["New session"]', "guard waitForToolbarButton(button, in: app, timeout: 10)",
                     'capture("ios-draft-missing-button"', "XCTFail(", "return prompt",
                     'tapSheetTarget(button, in: app, "New session")', "if !prompt.waitForExistence(timeout: 10)",
                     'capture("ios-draft-missing-prompt"', "XCTFail("):
            position = launch.index(step, position) + len(step)
        for method in ("newSession(", "testEditingUndoRedoRefusedSendAndOrdinaryRelaunch("):
            body = source.split("func " + method, 1)[1].split("\n    }", 1)[0]
            self.assertRegex(body, r"app\.launch\(\)\s+(?:let prompt = )?openDraftAfterLaunch\(in: app\)")

    def test_draft_recovery_sends_once_to_a_settled_enabled_button(self):
        source = (ROOT / "ios/UITests/PromptDraftRecoveryTests.swift").read_text()
        self.assertNotIn('app.buttons["ios.prompt.send"].tap()', source)
        self.assertNotRegex(source, r"\bsend\.tap\(")
        start = source.index("private func tapSend(")
        helper = source[start:source.index("private func send(", start)]
        self.assertIn('app.buttons["ios.prompt.send"]', helper)
        self.assertIn(r"send.wait(for: \.isEnabled", helper)
        self.assertEqual(helper.count("tapSheetTarget(send,"), 1)
        self.assertNotRegex(helper, r"\b(while|repeat|for \w+ in)\b")
        result = source.split("private func send(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(result.count("tapSend(in: app)"), 1)
        self.assertIn("let failure = app.staticTexts[error]", result)
        self.assertIn("guard failure.waitForExistence(timeout: 20)", result)
        self.assertIn('capture("ios-send-missing", in: app)', result)
        self.assertIn("XCTFail(", result)
        self.assertNotRegex(result, r"\.tap\(|\b(while|repeat \{|for \w+ in)\b")
        refused = source.split("func testEditingUndoRedoRefusedSendAndOrdinaryRelaunch()", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(refused.count("tapSend(in: app)"), 1)
        self.assertIn("XCTAssertTrue(failure.waitForExistence(timeout: 20))", refused)
        self.assertEqual(refused.count("XCTAssertFalse(failure.exists)"), 2)
        trial = source[source.index("func testUnreadableResponseRequiresConfirmationOnlyAfterDispatch"):]
        trial = trial[:trial.index("func testOnlyAnExplicitChoice")]
        self.assertEqual(trial.count("send(in: app,"), 2)
        self.assertEqual(trial.count("tapSend(in: app)"), 2)
        self.assertEqual(trial.count("again.tap()"), 1)
        fixture = (ROOT / "Sources/VaporIOS/IOSPreview.swift").read_text()
        self.assertIn("guard !malformed || Self.counter.checks == Int(count) + 1 else", fixture)

    def test_phone_journey_probes_follow_all_standard_cases_and_reject_a_missing_failure(self):
        import json
        import runpy
        from unittest.mock import patch
        command = "python3 scripts/check-cumulus.py"
        self.assertIn(command + "\n          cumulus check --require-reviews --summary", self.workflow_text)
        self.assertIn(command, (ROOT / "AGENTS.md").read_text())
        script = runpy.run_path(str(ROOT / "scripts/check-cumulus.py"))
        cases = json.loads(script["CASES"].read_bytes())
        # Run image replacements separately to leave room for new journeys in
        # the shared JSON scan. Wording edits must reopen the review only.
        images = {name for name, edit in cases.items() if edit["pointer"].endswith("/image")}
        self.assertEqual(len(images), 86)
        self.assertTrue({"replay.nearby-preview", "replay.nearby-edit", "replay.ios-apps-layout",
                         "replay.ios-forum-return", "replay.ios-apps-return"} <= images)
        self.assertEqual(cases["replay.nearby-run"]["pointer"], "/journeys/ios-reply-practice/run")
        self.assertTrue({"replay.ios-text-reading", "replay.ios-text-code"} <= images)
        self.assertIn("replay.ios-harness-settings-image", images)
        for width in (320, 560):
            self.assertTrue({f"replay.scene-steer-{width}", f"replay.scene-steered-{width}"} <= images)
        self.assertIn("replay.session-behind", images)
        self.assertTrue({"replay.scene-turns", "replay.scene-turns-retry"} <= images)
        self.assertTrue({"replay.scene-original", "replay.scene-original-retry"} <= images)
        self.assertTrue({"replay.scene-summary-gap", "replay.session-summary-cutoff"} <= images)
        self.assertEqual(cases.keys() - images, {
            "replay.ios-large-prompt", "replay.ios-summary-gap",
            "replay.ios-session-filter", "replay.ios-session-waiting",
            "replay.session-summary-cutoff-expect", "replay.scene-summary-gap-action",
            "replay.session-confirm-action", "replay.nearby-run",
        })
        for edit in cases.values():
            self.assertEqual(edit["expect"], ["journeys.replay"])
            self.assertEqual(edit["expectBroken"], edit["expect"] if edit["pointer"].endswith(("/image", "/run")) else [])
        documents = json.loads(script["DOCUMENT_CASES"].read_bytes())
        self.assertEqual(len(documents), 30)
        for step in ("manual", "local", "paid", "folder", "charge", "requested", "uncertain", "check", "upgrade"):
            self.assertEqual(documents[f"opencode.setup.{step}"]["expect"], ["opencode.setup"])
        # Keep edits to the on-screen wording out of the shared quote scan.
        # The neighboring text must leave every claim unchanged.
        for claim, names in {
            "browser.shortcut": ("browser.empty", "browser.installer", "docs.browser.tabs", "docs.browser.stopped"),
            "reset.recovery": ("docs.reset.recovery-copy",),
            "session.archive": ("docs.archive.page", "docs.archive.menu"),
            "journeys.replay": ("docs.access-refused", "docs.access-allowed"),
        }.items():
            for name in names:
                self.assertEqual(documents[name]["expect"], [claim])
        self.assertEqual({name for name, edit in documents.items() if not edit["expect"]}, {
            "replay.windows-caption", "replay.nearby-ios-title", "browser.other-outcome",
            "docs.host.neighbor", "docs.fuel.neighbor", "docs.reset.unrelated-menu", "docs.access-title",
        })
        standard = json.loads((ROOT / "cumulus.tests.json").read_bytes())["cases"]
        self.assertTrue(cases.keys().isdisjoint(standard))
        self.assertTrue(documents.keys().isdisjoint(cases.keys() | standard.keys()))
        calls = []

        def probe(args, **options):
            calls.append(args)
            self.assertGreater(options["timeout"], 0)
            if len(calls) == 1:
                self.assertTrue(options["check"])
                self.assertEqual(args, ["cumulus", "test"])
                return
            if args[3] == "--before":
                self.assertEqual(args[:3], ["cumulus", "probe", "vlint.journeys.json"])
                self.assertEqual(args[5::2], ["--after", "--json"])
                case = next(edit for edit in documents.values() if edit["before"] == args[4])
                expected = case["expect"]
                status = 0 if expected else quiet_status
                return subprocess.CompletedProcess(args, status, json.dumps({
                    "path": args[2], "source": case.get("expectSource", []), "affected": expected,
                    "document": [] if omit_document else expected, "broken": [],
                }))
            self.assertTrue(options["check"])
            self.assertEqual(args[:4], ["cumulus", "probe", "vlint.journeys.json", "--pointer"])
            exact = args[4].endswith(("/image", "/run"))
            expected = ["journeys.replay"]
            return subprocess.CompletedProcess(args, 0, json.dumps({
                "path": args[2], "source": expected, "affected": expected,
                "broken": expected if exact and not omit_failure else [],
            }))

        with patch("subprocess.run", side_effect=probe):
            quiet_status = 1
            omit_failure = omit_document = False
            script["main"]()
            pointers = calls[1:1 + len(cases)]
            self.assertEqual([call[4] for call in pointers], [case["pointer"] for case in cases.values()])
            self.assertEqual([json.loads(call[6]) for call in pointers], [case["value"] for case in cases.values()])
            self.assertEqual([call[4:7:2] for call in calls[1 + len(cases):]],
                             [[edit["before"], edit["after"]] for edit in documents.values()])
            calls.clear()
            omit_failure = True
            with self.assertRaisesRegex(ValueError, "changed the wrong claims"):
                script["main"]()
            calls.clear()
            omit_failure, omit_document = False, True
            with self.assertRaisesRegex(ValueError, "changed the wrong claims"):
                script["main"]()
            calls.clear()
            omit_document, quiet_status = False, 2
            with self.assertRaisesRegex(ValueError, "unexpected probe status"):
                script["main"]()

    def test_history_append_keeps_all_prior_journey_checks(self):
        import json
        # Editing the exact array avoids a full-file selector replay. Make
        # sure the changed array still differs only by the extra checkpoint.
        path = "vlint.journeys.json"
        origin = json.loads((ROOT / path).read_bytes())["journeys"]["compose-above-sessions"]["steps"]
        case = json.loads((ROOT / "cumulus.tests.json").read_bytes())["cases"]["replay.writing-append"]
        self.assertEqual(case["path"], path)
        self.assertEqual(case["pointer"], "/journeys/compose-above-sessions/steps")
        self.assertEqual(case["value"], origin + [{
            "action": "Close the history.",
            "expect": "The draft keeps its text.",
            "image": "compact-prompt-restored.png",
        }])
        self.assertEqual(case["expect"], ["journeys.replay"])
        self.assertEqual(case["expectBroken"], ["journeys.replay"])

    def test_share_link_and_text_use_disjoint_fresh_simulators_with_all_cases_and_images(self):
        from unittest.mock import patch

        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        script = ROOT / "scripts/replay-ios-share.py"
        replay = script.read_text()
        plan = compile(replay[:replay.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        matrix = next(line for line in self.jobs["ios-journey"].splitlines() if "journey: [" in line)
        self.assertEqual([g for g in matrix.split("[")[1].split("]")[0].split(", ") if g.startswith("share")],
                         ["share", "share-text"])
        launch = (ROOT / "scripts/replay-ios.sh").read_text()
        dispatch = launch.split('run_ios_tests "$1"', 1)[0].splitlines()[-2]
        for group in ("share", "share-text"):
            self.assertIn('"${1:-}" == "' + group + '"', dispatch)
        with tempfile.TemporaryDirectory() as folder:
            def selected(group, prebuilt="1"):
                context = {"__file__": str(script)}
                with patch("sys.argv", [str(script), "phone", folder, group]), patch.dict(
                        os.environ, {"VAPOR_IOS_PREBUILT": prebuilt}):
                    exec(plan, context)
                return context["suites"], context["checkpoints"]

            links, frames = selected("share")
            notes, saved = selected("share-text")
            suite = "-only-testing:VaporIOSUITests/PromptShareTests"
            cases = [suite + "/" + name for name in re.findall(r"func (test\w+)\(", source)]
            self.assertEqual(len(cases), 3)
            self.assertEqual(links + notes, cases)
            self.assertEqual(notes, [suite + "/testTextShareCanBeCancelledAndThenAddedUsingTheNormalSessionsEntry"])
            self.assertEqual(frames, ["ios-share-extension", "ios-share-review", "ios-share-restored"])
            self.assertEqual(saved, ["ios-share-note"])
            self.assertEqual(re.findall(r'capture\("(ios-share-[a-z]+)"\)', source), frames + saved)
            self.assertEqual(selected("share", "0"), ([suite], frames))

    def test_share_failures_describe_the_phase_before_a_screenshot_can_time_out(self):
        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        helper = source.split("private func diagnoseShare(", 1)[-1].split("\n    }", 1)[0]
        self.assertIn("FileHandle.standardError.write", helper)
        self.assertEqual(helper.count("app.debugDescription"), 1)
        self.assertIn("hierarchy.prefix(8192)", helper)
        self.assertIn("hierarchy.suffix(8192)", helper)
        for marker in ("failed-share-source-", "failed-share-sheet-", "failed-share-extension"):
            before = source.split('capture("' + marker, 1)[0].split("\n        }")[-1]
            self.assertIn("diagnoseShare(", before)
        self.assertLess(source.index("XCTAssertEqual(prompt.value as? String, text)"),
                        source.index('capture("ios-share-note")'))

    def test_link_share_waits_for_a_live_composer_button_after_each_relaunch(self):
        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        replay = source.split("func testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce()", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(replay.count("app.launch()"), 2)
        self.assertEqual(replay.count("app.launch()\n        openComposer(in: app, after:"), 2)
        self.assertNotIn("compose.tap()", replay)
        helper = source.split("private func newSession(in app:", 1)[1].split("\n    }", 1)[0]
        self.assertIn('app.buttons["New session"]', helper)
        self.assertIn("waitForToolbarButton(button, in: app, timeout: 12)", helper)
        self.assertNotIn("isHittable", helper)
        self.assertNotIn(".tap()", helper)

    def test_each_share_composer_taps_the_settled_new_session_button_exactly_once(self):
        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        self.assertNotIn("compose.tap()", source)
        self.assertNotRegex(source, r'newSession\(in: app, after: .*\)\.tap\(')
        entry = source.split("private func openComposer(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(entry.count("newSession(in: app, after: phase)"), 1)
        self.assertIn('app.buttons["Review shared item"].exists', entry)
        self.assertIn("app.state, .runningForeground", entry)
        self.assertEqual(entry.count("pressConfirmedButton("), 1)
        press = entry.split('pressConfirmedButton(button, in: app, "New session", duration: 0.25, current: {', 1)[1]
        self.assertIn('!app.textViews["vapor.compose.prompt"].exists', press.split("}", 1)[0])
        self.assertNotRegex(entry, r"tapSheetTarget\(|\.coordinate\(|\.press\(")
        replay = source.split("func testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce()", 1)[1]
        before = replay.split("prompt.tap()", 1)[0]
        self.assertIn("guard prompt.waitForExistence(timeout: 10)", before)
        self.assertIn('capture("failed-share-first-editor")', before)
        self.assertIn("return XCTFail(", before)
        self.assertNotRegex(entry, r"\.tap\(|\b(?:while|repeat)\b")
        self.assertEqual(source.count("openComposer(in: app, after:"), 4)
        for phase in ("first-launch", "save-link", "add-link", "cancel-note"):
            self.assertIn('openComposer(in: app, after: "' + phase + '"', source)
        self.assertIn('_ = newSession(in: app, after: "add-note")', source)

    def test_return_after_adding_the_link_checks_the_same_prompt_before_capturing(self):
        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        case = source.split("func testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce()", 1)[1].split("\n    }", 1)[0]
        restored = case.split('openComposer(in: app, after: "add-link"', 1)[1]
        position = 0
        for step in ("guard prompt.waitForExistence(timeout: 8) else {", "diagnoseShare(failure, in: app)",
                     "app.state == .runningForeground", 'capture("failed-share-add-link-editor")', "return XCTFail(failure)",
                     "XCTAssertEqual(prompt.value as? String, combined)", "XCTAssertFalse(add.exists)",
                     "XCTAssertTrue(disclosure.exists)", "XCTAssertEqual(reviewHeight, disclosure.frame.height",
                     'capture("ios-share-restored")'):
            position = restored.index(step, position) + len(step)
        self.assertEqual(restored.count("waitForExistence("), 1)
        self.assertNotRegex(restored, r"\.(?:tap|press|launch)\(|\b(?:while|repeat|openComposer|pressConfirmedButton)\b")

    def test_blank_share_extension_uses_only_time_left_after_the_sheet_and_no_further_input(self):
        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        helper = source.split("private func waitForColdShare(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("guard now() < deadline, sameSheet()", helper)
        self.assertLess(helper.index("sameSheet()"), helper.index("let remaining = deadline - now()"))
        self.assertIn("remaining > 0 && waitForSave(remaining) && now() <= deadline", helper)
        launch = source.split("private func chooseVapor(", 1)[1].split("\n    }", 1)[0]
        steps = ["let launchTimeout: TimeInterval = 40", "sourcePoint.tap()",
                 "let deadline = ProcessInfo.processInfo.systemUptime + 100 + launchTimeout",
                 "waitForActivityChoices(", "let found = waitForExtension(", "|| waitForColdShare(",
                 "until: deadline", "guard found else", "XCTFail(failure)", "save.wait(for:"]
        positions = [launch.index(step, launch.index("guard found else") if step == "XCTFail(failure)" else 0)
                     for step in steps]
        self.assertEqual(positions, sorted(positions))
        tail = launch.split("|| waitForColdShare(", 1)[1].split("guard found else", 1)[0]
        for check in ("app.state == .runningForeground", "window.exists", "window.frame == bounds",
                      "!app.alerts.firstMatch.exists", "remote.exists || save.exists",
                      "save.waitForExistence(timeout: $0)"):
            self.assertIn(check, tail)
        self.assertNotRegex(helper + tail, r"\.(?:tap|press|launch)\(|\b(?:while|repeat|select|resolveRow)\b")
        self.assertIn("checkColdShare()", source.split("func testOnlyAnUnchangedActivityRowGetsOneMoreSelection()", 1)[1].split("\n    }", 1)[0])

    def test_share_cold_source_and_acknowledged_save_are_read_only(self):
        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        production = (ROOT / "ios/Share/ShareViewController.swift").read_text()
        self.assertLess(production.index("try inbox.stage("), production.index("saved = true"))
        self.assertIn(".disabled(model.excerpt == nil || model.saved)", production)
        self.assertIn("private func settledActivity(", source)
        stable = source.split("private func settledActivity(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("source && first && ready != nil", stable)
        self.assertIn("window == previous.window", stable)
        self.assertIn("let limit = start + 90", stable)
        self.assertIn("source: minimumSide != nil", source)
        self.assertIn("private func waitForShareReturn(", source)
        wait = source.split("private func waitForShareReturn(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("let limit = start + 100", wait)
        self.assertIn("action == .save ? 40 : 20", wait)
        self.assertIn("guard action == .save, now() < limit, staged()", wait)
        self.assertIn("guard bothGone()", wait)
        self.assertIn("waitForEditor(remaining)", wait)
        self.assertNotRegex(stable + wait, r"\.tap\(|tapSheetTarget\(")
        self.assertNotRegex(wait, r"\b(?:for|while|repeat)\b")
        self.assertIn("guard pressConfirmedButton(button, in: app, phase", source)
        confirmed = source.split("private func shareSelection(", 1)[1].split("\n    }", 1)[0]
        for gate in ("app.state == .runningForeground", "try? app.snapshot()", "element.label == excerpt",
                     "element.elementType == .alert", "element.isEnabled == (state == .ready)",
                     "vapor.share.cancel", "vapor.share.save", "matches == 1 && saved == 1 && cancel == 1"):
            self.assertIn(gate, confirmed)
        finish = source.split("private func finishShare(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(finish.count("pressConfirmedButton(button, in: app, phase"), 1)
        self.assertNotRegex(finish, r"\.(?:tap|press)\(|tapSheetTarget\(|\b(?:while|repeat)\b")
        self.assertNotIn("excerpt: String?", finish)
        checks = ["guard button.wait(", "prompt.wait(", "guard pressConfirmedButton(",
                  "shareSelection(excerpt, in: app, state: .ready)", "else { return false }",
                  "waitForShareReturn(", "shareSelection(excerpt, in: app, state: .staged)"]
        positions = [finish.index(check) for check in checks]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(source.count("guard finishShare("), 4)
        self.assertIn("bothGone: { !save.exists && !cancel.exists }", finish)
        self.assertIn('phase: "Save link", excerpt: address', source)
        self.assertIn('phase: "Save note", excerpt: text', source)
        self.assertIn('phase: "Cancel note", excerpt: text', source)
        self.assertIn('phase: "Cancel link", excerpt: address', source)
        self.assertIn("checkShareTiming()", source.split("func testOnlyAnUnchangedActivityRowGetsOneMoreSelection()", 1)[1].split("\n    }", 1)[0])

    def test_late_share_dismissal_requires_a_confirmed_save_and_an_immediate_live_editor(self):
        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        wait = source.split("private func waitForShareReturn(", 1)[1].split("\n    }", 1)[0]
        checks = ["guard action == .save, now() < limit, staged()", "let remaining = limit - now()",
                  "guard remaining > 0, waitForDismissal(remaining)", "deadline = limit",
                  "let cutoff = deadline == limit ? limit + 8 : deadline", "guard now() <= cutoff",
                  "guard bothGone()", "guard observed <= cutoff", "guard action == .save else",
                  "if deadline == limit, observed >= limit", "guard editorReady(), now() <= cutoff",
                  "waitForEditor(remaining), now() <= deadline"]
        positions = [wait.index(check) for check in checks]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(wait.count("waitForDismissal("), 2)
        self.assertEqual(wait.count("editorReady()"), 1)
        self.assertEqual(wait.count("waitForEditor("), 1)
        finish = source.split("private func finishShare(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("editorReady: { app.state == .runningForeground && prompt.exists && prompt.isHittable }", finish)
        self.assertEqual(finish.count(".waitForNonExistence("), 1)
        self.assertIn(r"waitForEditor: { prompt.wait(for: \.isHittable, toEqual: true, timeout: $0) }", finish)

    def test_share_link_supplies_one_url_and_separate_local_metadata(self):
        fixture = (ROOT / "Sources/VaporIOS/IOSSessionsView.swift").read_text()
        link = fixture.split('private struct SampleLinkSheet:', 1)[-1].split('#endif', 1)[0]
        self.assertIn('URL(string: "https://example.test/" + id.uuidString + ".")!', link)
        self.assertIn('UIActivityViewController(activityItems: [Source(address)], applicationActivities: nil)', link)
        self.assertEqual(link.count('address as NSURL'), 2)
        self.assertIn('func activityViewControllerLinkMetadata(', link)
        self.assertIn('metadata.originalURL = address', link)
        self.assertIn('metadata.url = address', link)
        activity = '.sheet(isPresented: $sharingLink) { SampleLinkSheet(id: id) }'
        self.assertEqual(fixture.count(activity), 1)
        for marker in ("private struct SampleLinkSheet:", activity):
            before = fixture[:fixture.index(marker)]
            self.assertGreater(before.rfind("#if DEBUG && targetEnvironment(simulator)"), before.rfind("#endif"))
        self.assertIn('"' + activity + '"', (ROOT / "scripts/verify-repo.sh").read_text())
        self.assertNotIn('SharePreview(', link)

    def test_each_sample_share_resolves_one_settled_source_after_reopening_the_composer(self):
        source = (ROOT / "ios/UITests/PromptShareTests.swift").read_text()
        fixture = (ROOT / "Sources/VaporIOS/IOSSessionsView.swift").read_text()
        phases = re.findall(r'chooseVapor\(\.(link|text), in: app, phase: "([^"]+)"\)', source)
        self.assertEqual(phases, [("link", "Save link"), ("text", "Cancel note"),
                                  ("text", "Save note"), ("link", "Cancel link")])
        for item in ("link", "text"):
            self.assertIn(f'case {item} = "vapor.fixture.share-{item}"', source)
            self.assertIn('.buttonStyle(IOSButtonStyle(variant: .ghost, minimumTouch: IOSMetric.sheetTouch))\n'
                          f'                .accessibilityIdentifier("vapor.fixture.share-{item}")', fixture)
        launch = source.split("private func chooseVapor(", 1)[1].split("let vapor = choices.", 1)[0]
        self.assertEqual(launch.count("app.buttons.matching(identifier: sample.rawValue)"), 1)
        self.assertEqual(launch.count("activityPoint(source, in: window, window: window, timeout: 15, minimumSide: 44)"), 1)
        self.assertEqual(launch.count(".tap()"), 1)
        self.assertNotRegex(launch, r"\b(for|while|repeat)\b")
        self.assertLess(launch.index("sourcePoint.tap()"), launch.index("waitForActivityChoices("))
        self.assertIn('app.collectionViews["activityCollectionView"]', launch)
        self.assertIn('window.otherElements["ShareSheet.RemoteContainerView"]', launch)
        self.assertIn('choices.cells.matching(NSPredicate(format: "label IN %@", ["Vapor", "More"]))', launch)
        self.assertIn("waitForChoices: { destinations.firstMatch.waitForExistence(timeout: $0) }", launch)
        self.assertNotIn("more.firstMatch.waitForExistence", source)
        self.assertLess(launch.index("let destinations ="), launch.index("sourcePoint.tap()"))
        self.assertIn("guard loaded, app.state == .runningForeground, choices.exists", launch)
        sheet = launch.split("sameRemoteSheet: {", 1)[1].split("\n            }", 1)[0]
        for check in ("app.state == .runningForeground", "window.exists", "window.frame == bounds",
                      "remote.exists", "!app.alerts.firstMatch.exists", "!save.exists", "!cancel.exists"):
            self.assertIn(check, sheet)
        helper = source.split("private func waitForActivityChoices(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("let deadline = now() + 100", helper)
        self.assertIn("if waitForChoices(40)", helper)
        self.assertLess(helper.index("guard now() < deadline, sameRemoteSheet()"),
                        helper.index("let remaining = deadline - now()"))
        self.assertIn("remaining > 0, waitForChoices(remaining)", helper)
        self.assertIn("return sameRemoteSheet() && now() <= deadline", helper)
        self.assertNotRegex(helper, r"\.tap\(|\b(?:for|while|repeat)\b")
        self.assertIn('capture("failed-share-sheet-" + phase)', launch)
        self.assertNotRegex(source, r'\b(?:share|link)\.tap\(\)|app\.buttons\["vapor\.fixture\.share-')

    def test_mission_history_checks_both_row_sizes_and_dismisses_without_opening_a_chat(self):
        grid = (ROOT / "ios/UITests/MissionGridTests.swift").read_text()
        self.assertIn("XCTAssertEqual(notes.frame.height, 120,", grid)
        self.assertIn("XCTAssertEqual(publish.frame.height, 72,", grid)
        self.assertIn("for row in [notes, publish]", grid)
        chat = (ROOT / "ios/UITests/MissionQuestionTests.swift").read_text()
        opened = chat.split('capture("ios-mission-open")', 1)[1].split('tapSheetTarget(app.buttons["Edit brief"]', 1)[0]
        for part in ["if cancel.exists", "here.frame.union(both.frame)", "bounds.contains(point)",
                     "here.waitForNonExistence", "XCTAssertFalse(both.exists)",
                     "XCTAssertTrue(previous.isHittable)", "XCTAssertFalse(send.isEnabled)",
                     "XCTAssertEqual(prompt.value as? String, draft)"]:
            self.assertIn(part, opened)
        self.assertNotRegex(opened, r"tapSheetTarget\((here|both),")

    def test_mission_replays_share_one_input_policy_with_the_simulator_window(self):
        app = (ROOT / "Sources/VaporIOS/VaporIOSApp.swift").read_text()
        gate = app.split("private var acceptsInput: Bool {", 1)[1].split("\n    }", 1)[0]
        self.assertIn("#if DEBUG && targetEnvironment(simulator)", gate)
        self.assertIn("if let mission = scenario.missionScene { return mission.acceptsInput }", gate)
        self.assertNotIn(".missionPassFuel", gate)
        self.assertNotIn(".missionChatUnconfirmed", gate)
        journey = (ROOT / "Sources/VaporUI/MissionJourneyView.swift").read_text()
        self.assertIn("self == .passFuel || self == .phoneUnconfirmed", journey)
        self.assertIn(".allowsHitTesting(scene.acceptsInput)", journey)

    def test_closed_pdf_checks_every_window_in_one_session_snapshot(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        case = source.split("func testReadOneSharedPDFAndClearItOnDisconnect()", 1)[1].split("\n    }", 1)[0]
        closed = case.split("func checkClosed(", 1)[1].split("\n        }", 1)[0]
        self.assertEqual(case.count("checkClosed()"), 5)
        self.assertNotIn("app.descendants", closed)
        self.assertEqual(closed.count("app.snapshot()"), 1)
        for check in ("snapshot.children", "element.children", "ios.activity.heading", "XCTAssertTrue(foundActivity",
                      'first, second, revised, summary, replacement, "Search links"', "hidden.contains(element.label)",
                      'element.identifier == "vapor.links.back"'):
            self.assertIn(check, closed)

    def test_link_edit_waits_for_the_new_invitation_before_checking_hittability(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        case = source.split("func testReadOneSharedPDFAndClearItOnDisconnect()", 1)[1].split("\n    }", 1)[0]
        # The same identifier switches labels and changes frame as the guide opens.
        help_step = case.split('let editHelp =', 1)[1].split('tap("next")', 1)[0]
        self.assertIn('matching(identifier: "ios.links.editHelp")', help_step)
        self.assertIn('NSPredicate(format: "label == %@", title)', help_step)
        self.assertLess(help_step.index("waitForToolbarButton("), help_step.index("tapSheetTarget("))
        self.assertEqual(help_step.count("tapSheetTarget("), 1)
        self.assertEqual(re.findall(r'tapEditHelp\("([^"]+)"\)', help_step), ["How to edit", "Hide steps"])
        self.assertNotIn('tap("editHelp")', case)
        scan = case.split("tapSheetTarget(scan,", 1)[1]
        self.assertNotIn('tap("insert")', scan)
        self.assertEqual(scan.count("tapSheetTarget(insert,"), 1)
        ready, inserted = scan.split("tapSheetTarget(insert,", 1)
        for check in ("measureSheetTarget(", "prompt.exists", "insert.exists", "insert.isEnabled",
                      'insert.label == "Insert edit request"', "bounds.contains(frame)", "target.stable"):
            self.assertIn(check, ready)
        self.assertNotIn("isHittable", ready)
        self.assertIn("XCTAssertEqual(prompt.value as? String, draft)", inserted)
        self.assertIn('XCTAssertFalse(app.staticTexts["ios.input.receipt.queue.queued"].exists)', inserted)

    def test_build_row_opens_once_by_name_after_settling_and_checks_the_destination(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        helper = source.split("private func openBuildSession(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(helper.count(".tap()"), 1)
        self.assertNotIn(".press(", helper)
        tap = "row.coordinate(withNormalizedOffset: target.titleOffset).tap()"
        before, after = helper.split(tap, 1)
        self.assertIn('let rowID = "vapor.sessions.row.studio:studio-build"', before)
        self.assertIn('let actionsID = "ios.sessions.actions.studio:studio-build"', before)
        self.assertIn("let row = app.buttons[rowID]", before)
        self.assertIn("let actions = app.buttons[actionsID]", before)
        ready = before.split("guard let target = SettledSessionRow.measure(", 1)[1]
        for check in ("app.state == .runningForeground", "row.isHittable", "actions.isHittable",
                      "SettledSessionRow.sample(in: window, rowID: rowID, actionsID: actionsID)",
                      "app.frame.contains(sample.row)", "return sample"):
            self.assertIn(check, ready)
        self.assertNotRegex(ready.split(") else {", 1)[0], r"(?:window|row|actions)\.(?:exists|isEnabled|frame)\b")
        self.assertIn("window.frame == target.window", ready)
        self.assertNotIn("tapSheetTarget(", helper)
        self.assertEqual(helper.count(".coordinate("), 1)
        self.assertNotRegex(helper, r"(?m)^\s*(?:repeat\s*\{|while\b|for\s+\w+\s+in\b)")
        targets = (ROOT / "ios/UITests/TapTarget.swift").read_text()
        settle = targets.split("struct SettledSessionRow:", 1)[1].split("\n}", 1)[0]
        sample = settle.split("static func sample(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(sample.count("window.snapshot()"), 1)
        for check in ("snapshot.elementType == .window", "snapshot.children", "element.children",
                      "element.elementType == .button", "id == rowID || id == actionsID",
                      "element.isEnabled", "frames[id] == nil", "frames[id] = element.frame",
                      "let row = frames[rowID], let actions = frames[actionsID]", "return (snapshot.frame, row, actions)"):
            self.assertIn(check, sample)
        self.assertIn("SheetTransitionPoll(deadline: now() + 60)", settle)
        self.assertIn("let limit = poll.deadline + 30", settle)
        self.assertIn("guard first, let current, observed < limit", settle)
        self.assertIn("confirmed == current && now() < limit", settle)
        self.assertEqual(settle.count("read().flatMap(Self.init)"), 2)
        self.assertIn("current == previous", settle)
        self.assertNotIn(".tap()", settle)
        sheet = targets.split("func tapSheetTarget(", 1)[1].split("\n}", 1)[0]
        self.assertIn("bounds.contains(frame)", sheet)
        self.assertIn("frame.divided(atDistance: 44, from: .minYEdge).slice", sheet)
        self.assertEqual(sheet.count(".tap()"), 1)
        self.assertIn("app.frame.contains(sample.row)", before)
        self.assertIn("heading.waitForExistence(timeout: 8)", after)
        self.assertLess(helper.index("heading.waitForExistence("), helper.index("heading.wait(for:"))
        self.assertIn('toEqual: "Current turn"', helper)
        self.assertIn('app.buttons["ios.preview.next"]', helper)

    def test_tab_change_uses_the_reviewed_button_once_and_waits_for_actual_revocation(self):
        preview = (ROOT / "Sources/VaporIOS/IOSSessionTabs.swift").read_text()
        self.assertIn('Button("Change tabs on Mac") { withdrawn = true }', preview)
        self.assertIn('accessibilityValue(Text(withdrawn ? "Changed on Mac" : "Under review"))', preview)
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        test = source.split("func testReviewSessionTabsAfterAChangeAndKeepPersonalEdits()", 1)[1].split("\n    }", 1)[0]
        steps = test.split("        review()\n", 1)[1].split('tap("ios.layout.retry")', 1)[0]
        self.assertEqual(steps.count(".tap()"), 1)
        self.assertNotRegex(steps, r"\b(?:while|repeat|tapSheetTarget)\b|(?<!\.)\btap\(")
        before, after = steps.split("change.tap()", 1)
        for check in ('app.buttons["ios.layout.change"]', 'checkpoint("ios-layout-review"', "scope.exists",
                      "use.isEnabled", "change.isEnabled", 'change.value as? String == "Under review"',
                      "!issue.exists", "app.state == .runningForeground", "assertSheetTarget(change,",
                      "frame.contains(reviewFrame)", 'change.label == "Change tabs on Mac"'):
            self.assertIn(check, before)
        for check in ('"Your tabs are unchanged"', "issue.exists", "!use.exists", "!change.exists",
                      "!scope.exists", "preview.allSatisfy", "retry.isHittable", "retry.isEnabled",
                      'waitForSheetValue(', '"Scan a new code"', "return retry.label",
                      'checkpoint("ios-layout-did-not-change"', 'checkpoint("ios-layout-changed"', "XCTFail("):
            self.assertIn(check, after)
        self.assertLess(after.index("guard changed else"), after.index('checkpoint("ios-layout-changed"'))
        self.assertNotIn("return acknowledged", after)
        self.assertNotIn("|| acknowledged", after)

    def test_layout_expands_once_and_confirms_the_restricted_guide_before_editing(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        test = source.split("func testReviewSessionTabsAfterAChangeAndKeepPersonalEdits()", 1)[1].split("\n    }", 1)[0]
        steps = test.split('checkpoint("ios-layout-pins"', 1)[1].split('tap("vapor.panel.edit")', 1)[0]
        self.assertEqual(steps.count(".tap()"), 1)
        self.assertNotIn('tap("vapor.field.toggle")', test)
        before, after = steps.split("toggle.tap()", 1)
        for check in ('"Expand Examples"', '"Collapsed"', "assertSheetTarget(toggle,", "frame.contains(frame)",
                      "toggle.isEnabled", "app.state == .runningForeground"):
            self.assertIn(check, before)
        for check in ('"Collapse Examples"', '"Expanded"', "examples.isSelected", "notice.exists",
                      '"vapor.layout.local"', "local.isHittable", "waitForSheetValue(",
                      'checkpoint("ios-layout-did-not-expand"', 'checkpoint("ios-layout-guide"', "XCTFail("):
            self.assertIn(check, after)
        self.assertNotIn("tap(", after)

    def test_music_confirms_the_requested_take_started_before_tapping_stop(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        test = source.split("func testMusicRestoresTwoTakesAndLinksOnlyTheChosenScore()", 1)[1].split("\n    }", 1)[0]
        steps = test.split('tap("ios.music.sample.wav")', 1)[1].split('tap("ios.music.export")', 1)[0]
        self.assertNotIn('tap("ios.music.play")', steps)
        self.assertEqual(steps.count(".tap()"), 1)
        self.assertNotRegex(steps, r"\b(?:while|repeat)\b")
        self.assertIn("action.tap()", steps)
        before, after = steps.split("action.tap()", 1)
        for check in ('let action = app.buttons.matching(identifier: "ios.music.play")',
                      '.matching(NSPredicate(format: "label == %@", title)).element',
                      "waitForToolbarButton(action,", "measureSheetTarget(", "action.snapshot()",
                      "sample.isEnabled", "sample.label == title", "target.stable", "min(frame.width, frame.height)",
                      "app.frame.contains(frame)", "app.state == .runningForeground", "action.isHittable"):
            self.assertIn(check, before)
        self.assertNotIn("playback.tap()", steps)
        self.assertEqual(after.count("tapPlayback("), 2)
        actions = ["!playing.exists", 'tapPlayback("Play WAV")', 'playback.wait(for: \\.label, toEqual: "Stop"',
                   'capture("play-not-requested")', 'playing.wait(for: \\.label, toEqual: "Playing audio", timeout: 10)',
                   'capture("play-not-started")', 'capture("playing")', 'tapPlayback("Stop")',
                   "playing.waitForNonExistence(", 'playback.wait(for: \\.label, toEqual: "Play WAV"',
                   'capture("play-not-stopped")']
        positions = [after.index(action) for action in actions]
        self.assertEqual(positions, sorted(positions))

    def test_nearby_reviews_read_the_entire_edit_before_saving_or_sending(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        for test, edit, next_action in (
            ("KeepRunningSessionAndReviewANewPromptAfterRefusal", 'enterReviewText(text, in: prompt, app: app)', 'tap("done")'),
            ("ReviewSessionTabsAfterAChangeAndKeepPersonalEdits",
             'enterReviewText("Pocket", in: name, app: app, firstEditEnables: save)', 'save.wait('),
        ):
            case = source.split("func test" + test + "()", 1)[1].split("\n    }", 1)[0]
            self.assertNotIn(".typeText(", case, test)
            self.assertEqual(case.count(edit), 1, test)
            self.assertLess(case.index(edit), case.index(next_action), test)
        self.assertIn('let save = app.buttons["vapor.panel.save"]', case)
        self.assertLess(case.index(next_action), case.index('tap("vapor.panel.earlier")'))
        self.assertLess(case.index('tap("vapor.panel.earlier")'), case.index('tap("vapor.panel.save")'))
        helper = source.split("private func enterReviewText(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(helper.count(".typeText("), 1)
        self.assertNotIn("while ", helper)
        self.assertNotIn("typeLetter(", helper)
        self.assertNotIn(".typeKey(", helper)
        self.assertNotIn("tapLetter(", helper)
        self.assertEqual(helper.count("pressKeyboardKey("), 2)
        self.assertEqual(helper.count("enterPromptKeys("), 1)
        self.assertEqual(helper.count("received("), 4)
        actions = ["UIContinuousPathIntroductionView", "keyboard.waitForExistence",
                   'NSPredicate(format: "value == %@", expected)', "XCTWaiter.wait(",
                   "let observed = field.value as? String", "if observed == expected { return true }",
                   "toEqual: false", "pressKeyboardKey(first, on: keyboard, in: app)",
                   "guard received(first)", "toEqual: true", "keyboard.exists", "hide.isHittable",
                   "field.value as? String == first", "enterPromptKeys(String(text.dropFirst())",
                   "pressKeyboardKey($0, on: keyboard, in: app)",
                   "guard received(first + tail), keyboard.exists, hide.exists, hide.isHittable, field.isHittable",
                   "field.typeText(text)", "complete = received(text)", "guard complete else",
                   "XCTAssertEqual(field.value as? String, text"]
        position = 0
        for action in actions:
            position = helper.index(action, position) + len(action)

    def test_only_an_unchanged_tab_prefix_can_get_one_fresh_read(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        edit = source.split("private func enterReviewText(", 1)[1].split("\n    }", 1)[0]
        steps = ["var used = false", "var confirmed: String?", "XCTWaiter.wait(for: [typed], timeout: 6)",
                 "let observed = field.value as? String", "if observed == expected { return true }",
                 "guard result == .timedOut, let save", "confirmLateTabLetter(expected, previous: confirmed",
                 "used: &used", "XCUIScreen.main.screenshot()", 'app.textFields["vapor.panel.name"].value',
                 "guard received(first)", "confirmed = first", "enterPromptKeys(String(text.dropFirst())",
                 "guard received(first + tail)", "confirmed = first + tail"]
        self.assertEqual([edit.index(step) for step in steps], sorted(edit.index(step) for step in steps))
        self.assertEqual(edit.count("var used = false"), 1)
        self.assertEqual(edit.count("XCUIScreen.main.screenshot()"), 1)
        current = edit.split("func editing() -> Bool {", 1)[1].split("}", 1)[0]
        for token in ("app.state == .runningForeground", "keyboard.exists", "hide.isHittable",
                      "field.isEnabled", "field.isHittable", "guidance.exists", "save.isEnabled",
                      'position.label == "Tab 3 of 4"'):
            self.assertIn(token, current)
        helper = (ROOT / "ios/UITests/TapTarget.swift").read_text().split("func confirmLateTabLetter(", 1)[1].split("\n}", 1)[0]
        for token in ("!used", "!previous.isEmpty", "observed == previous", "expected.dropLast() == previous",
                      "editing()", "used = true", "capture()", "editing()", "read() == expected"):
            helper = helper[helper.index(token) + len(token):]

    def test_the_first_tab_letter_keeps_the_keyboard_and_guidance_in_place(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        edit = source.split("private func enterReviewText(", 1)[1].split("\n    }", 1)[0]
        first, remaining = edit.split("guard received(first)")
        self.assertIn('app.staticTexts["vapor.panel.name-guidance"]', first)
        self.assertIn('app.buttons["vapor.form.hide-keyboard"]', first)
        self.assertIn("let height = guidance.frame.height", first)
        checks = remaining.split("String(text.dropFirst())")[0]
        self.assertIn("keyboard.exists", checks)
        self.assertIn("hide.isHittable", checks)
        self.assertIn("guidance.frame.height - height", checks)
        self.assertIn('checkpoint("ios-layout-name-focus"', checks)
        self.assertNotIn(".tap()", first.split("let keyboard =")[1] + remaining)

    def test_keyboard_presses_only_the_settled_software_key_once(self):
        source = (ROOT / "ios/UITests/TapTarget.swift").read_text()
        self.assertIn("func settledKey(", source)
        settled = source.split("func settledKey(", 1)[1].split("\n}", 1)[0]
        steps = ["let key = keyboard.keys[name]", "measureSheetTarget(", "try? key.snapshot()",
                 "snapshot.isEnabled", "!snapshot.frame.isEmpty", "!snapshot.frame.isInfinite",
                 "key.isHittable", "return snapshot.frame", "guard target.stable, let frame = target.frame",
                 "XCTFail(", "return nil", "return (key, frame)"]
        position = 0
        for step in steps:
            position = settled.index(step, position) + len(step)
        tap = source.split("func tapLetter(", 1)[1].split("\n}", 1)[0]
        self.assertIn("settledKey(letter, on: keyboard)", tap)
        self.assertIn("key.press(forDuration: 0.2)", tap)
        press = source.split("func pressKeyboardKey(", 1)[1].split("\n}", 1)[0]
        steps = ["settledKey(name, on: keyboard)", "app.state == .runningForeground", "app.frame.contains(frame)",
                 "try? key.snapshot()", "snapshot.isEnabled", "key.isHittable",
                 "keyboardKeyCenter(frame, in: keyboard.frame, confirming: snapshot.frame)", "return XCTFail(",
                 "keyboard.coordinate(withNormalizedOffset: center).press(forDuration: 0.2)"]
        positions = [press.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(press.count(".coordinate("), 1)
        center = source.split("func keyboardKeyCenter(", 1)[1].split("\n}", 1)[0]
        for check in ("current == frame", "keyboard.contains(frame)", "(frame.midX - keyboard.minX) / keyboard.width",
                      "(frame.midY - keyboard.minY) / keyboard.height"):
            self.assertIn(check, center)
        self.assertNotIn("tapLetter(", press)
        self.assertNotIn(".press(", settled)
        self.assertNotIn("coordinate(", tap + settled)
        for action in (tap, press):
            self.assertEqual(action.count(".press("), 1)
        for fallback in (".tap(", ".typeKey(", ".typeText(", "while ", "for "):
            self.assertNotIn(fallback, settled + tap + press)

    def test_debug_device_preview_does_not_use_simulator_only_helpers(self):
        # The simulator job compiles both the fixture and its caller. On a
        # physical Debug phone only the unguarded code and #else remain.
        source = (ROOT / "Sources/VaporIOS/IOSPreview.swift").read_text()
        stack, simulator, device = [], [], []
        for line in source.splitlines():
            directive = line.strip()
            if directive.startswith("#if "):
                stack.append(directive == "#if targetEnvironment(simulator)")
            elif directive.startswith("#else"):
                stack[-1] = False
            elif directive == "#endif":
                stack.pop()
            else:
                (simulator if any(stack) else device).append(line)
        self.assertFalse(stack)
        declarations = re.compile(r"\bstatic (?:let|var|func) (\w+)")
        guarded = "\n".join(simulator)
        shared = "\n".join(device)
        only = set(declarations.findall(guarded)) - set(declarations.findall(shared))
        self.assertIn("sessionMission", only)
        self.assertEqual(only.intersection(re.findall(r"\w+", shared)), set())
        self.assertIn("sessionBound && sessionMission ? 517 : nil", guarded)

    def test_studio_build_checks_a_control_the_selected_preview_renders(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        preview = (ROOT / "Sources/VaporIOS/IOSPreview.swift").read_text()
        modes = preview.split("static func activityControl(", 1)[1].split(".contains(mode)", 1)[0]
        for case in source.split("\n    func test")[1:]:
            case = case.split("\n    }", 1)[0]
            if "openBuildSession(in: app)" not in case:
                continue
            mode = case.split('launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"] = "', 1)[1].split('"', 1)[0]
            if mode in ("session-apps", "kept-session"):
                binding = preview.partition("let sessionBound =")[2].partition("return TaskRecord(")[0]
                self.assertIn(f'"{mode}"', binding, case.splitlines()[0])
                self.assertIn('tap("open")' if mode == "kept-session" else 'openAppsFromFoldedHeader(in: app)', case)
            else:
                self.assertIn(f'"{mode}"', modes, case.splitlines()[0])
        helper = source.split("private func openBuildSession(", 1)[1].split("\n    }", 1)[0]
        self.assertIn('let mode = app.launchEnvironment["VAPOR_IOS_ACTIVITY_UPDATES"]', helper)
        self.assertIn('let destination = ["session-apps", "kept-session"].contains(mode)', helper)
        self.assertIn('? app.buttons["vapor.panel.new"] : app.buttons["ios.preview.next"]', helper)
        self.assertIn("waitForToolbarButton(destination, in: app,", helper)
        self.assertNotIn(".isHittable", helper.split("let destination =", 1)[1])

    def test_new_tab_in_a_folded_session_targets_the_button_once_and_confirms_apps(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        helper = source.split("private func openAppsFromFoldedHeader(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(helper.count(".press("), 1)
        self.assertNotIn(".tap()", helper)
        self.assertNotIn(".coordinate(", helper)
        self.assertNotIn("tapSheetTarget(", helper)
        before, after = helper.split("button.press(forDuration: 0.15)")
        self.assertNotIn(".isHittable", before)
        self.assertLess(before.index("waitForToolbarButton(button, in: app,"), before.index("assertSheetTarget(button,"))
        for check in ('identifier: "vapor.panel.new"', '"New tab"', '"Collapsed"', '!expand.exists',
                      'assertSheetTarget(button,', 'frame.contains(frame)'):
            self.assertIn(check, before)
        for check in ("waitForSheetValue(", '"Collapse Apps"', '"Expanded"', "expand.isHittable",
                      'checkpoint("ios-picker-did-not-open"', 'XCTFail('):
            self.assertIn(check, after)
        for name in ("testReviewSessionTabsAfterAChangeAndKeepPersonalEdits",
                     "testOpenAnInstalledAppAndReopenThePrivateItem"):
            case = source.split("func " + name + "()", 1)[1].split("\n    }", 1)[0]
            self.assertEqual(case.count("openAppsFromFoldedHeader(in: app)"), 1)
            first, later = case.split("openAppsFromFoldedHeader(in: app)")
            self.assertNotIn('tap("vapor.panel.new")', first)
            self.assertEqual(later.count('tap("vapor.panel.new")'), 1)

    def test_recovery_captures_the_foreground_simulator_without_an_app_element_snapshot(self):
        source = (ROOT / "ios/UITests/CompanionRecoveryTests.swift").read_text()
        capture = source.split("private func capture(_ name: String", 1)[1].split("\n    }", 1)[0]
        self.assertNotIn("app.screenshot()", capture)
        self.assertLess(capture.index(".runningForeground"), capture.index("XCUIScreen.main.screenshot()"))
        self.assertIn(".pngRepresentation", capture)
        self.assertIn("attachment.name = name", capture)
        self.assertIn(".keepAlways", capture)

    def test_access_recovery_holds_each_screen_through_model_selection(self):
        import json
        import re
        source = (ROOT / "ios/UITests/CompanionRecoveryTests.swift").read_text()
        capture = source.split("private func capture(_ name: String", 1)[1].split("\n    }", 1)[0]
        request = capture.index("try QuestionFrame.request(name)")
        self.assertIn("if let check", capture[:request])
        self.assertIn("check()", capture[:request])
        self.assertIn("check()", capture[request:])
        self.assertIn(".runningForeground", capture[request:])
        self.assertIn("return XCTFail", capture.split("catch {", 1)[1])
        test = source.split("func testAccessRetryThenSwitchMacAndChooseADifferentDestinationForTheDraft()", 1)[1]
        names = re.findall(r'capture\("([^"]+)"\) \{', test.split("\n    }", 1)[0])
        self.assertEqual(len(names), 10)
        self.assertEqual(names[-4:], ["ios-model-closed", "ios-model-tiers", "ios-model-frontier", "ios-model-selected"])
        steps = json.loads((ROOT / "vlint.journeys.json").read_bytes())["journeys"]["ios-access-and-hosts"]["steps"]
        self.assertEqual([name + ".png" for name in names], [step["image"] for step in steps[:len(names)]])
        helper = (ROOT / "ios/UITests/QuestionFrame.swift").read_text()
        self.assertIn('name == "ios-access-retry"', helper)

    def test_cold_access_primes_the_selected_tab_before_one_refresh(self):
        source = (ROOT / "ios/UITests/CompanionRecoveryTests.swift").read_text()
        case = source.split("func testAccessRetryThenSwitchMacAndChooseADifferentDestinationForTheDraft()", 1)[1]
        start = case.split('capture("ios-access-retry")', 1)[0]
        self.assertEqual(start.count("tapSheetTarget("), 2)
        self.assertNotIn(".tap()", start)
        self.assertNotIn("sleep(", start)
        position = 0
        for step in ('launch("access-retry")', "app.wait(for: .runningForeground", 'button("vapor.compact.tab.sessions")',
                     '["ios.accessBanner"]', '["ios.access.unavailable"]', "sessions.isSelected", "sessions.isEnabled",
                     "blocked.exists", "!unavailable.exists", "tapSheetTarget(sessions,", 'button("ios.access.refresh")',
                     "app.state == .runningForeground", "sessions.isSelected", "blocked.exists", "!unavailable.exists",
                     "refresh.isEnabled", "tapSheetTarget(refresh,", "waitForAccessFailure(",
                     "ProcessInfo.processInfo.systemUptime", "unavailable.waitForExistence(timeout: $0)",
                     "app.state == .runningForeground", "sessions.isSelected", "blocked.exists", "refresh.exists",
                     "!refresh.isEnabled", "unavailable.exists", "guard failed", "app.state == .runningForeground",
                     "sessions.isSelected", "unavailable.exists", "refresh.isEnabled",
                     'capture("ios-access-refresh-failed")', "return XCTFail",
                     'XCTAssertFalse(app.buttons["vapor.sessions.row.studio:studio-review"].exists)'):
            position = start.index(step, position) + len(step)

    def test_one_access_reply_budget_requires_visible_progress(self):
        source = (ROOT / "ios/UITests/CompanionRecoveryTests.swift").read_text()
        self.assertIn("func testOnlyCheckingCanUseTheRemainingAccessBudget()", source)
        helper = source.split("private func waitForAccessFailure(", 1)[1].split("\n    }", 1)[0]
        self.assertNotRegex(helper, r"\b(?:repeat|while|sleep)\b|\.(?:tap|press)\(|tapSheetTarget\(")
        self.assertEqual(helper.count("waitForFailure("), 2)
        position = 0
        for step in ("let deadline = now() + 15", "!waitForFailure(5)", "now() < deadline",
                     "checking()", "let remaining = deadline - now()", "remaining > 0",
                     "waitForFailure(remaining)", "unavailable()", "now() <= deadline"):
            position = helper.index(step, position) + len(step)

    def test_access_settings_opens_from_the_unavailable_card_in_one_touch(self):
        source = (ROOT / "ios/UITests/CompanionRecoveryTests.swift").read_text()
        flow = source.split('capture("ios-access-retry")', 1)[1].split('capture("ios-settings-retry")', 1)[0]
        self.assertEqual(flow.count("pressConfirmedButton("), 1)
        self.assertNotRegex(flow, r"\.(?:tap|press)\(|tapSheetTarget\(|sleep\(")
        helper = (ROOT / "ios/UITests/TapTarget.swift").read_text()
        touch = helper.split("func pressConfirmedButton(", 1)[1].split("\n}", 1)[0]
        self.assertNotRegex(touch, r"\.(?:tap|press)\(|window\.coordinate\(")
        self.assertEqual(touch.count("pressSheetCenter("), 1)
        step = 0
        for check in ("current: current", "try? control.snapshot()", "row.elementType == .button",
                      "row.isEnabled", "row.frame", "app.frame.contains(frame)", "control.isHittable"):
            step = touch.index(check, step) + len(check)
        position = 0
        for step in ('button("ios.access.settings")', 'app.state == .runningForeground', "sessions.isSelected",
                     "unavailable.exists", "settings.isEnabled", 'guard pressConfirmedButton(settings,',
                     "sessions.isSelected && unavailable.exists", 'capture("ios-access-settings-unavailable")', 'return',
                     '["ios.settings.relayAccess"]',
                     "guard relayAccess.waitForExistence(timeout: 5)", 'capture("ios-access-settings-failed")',
                     "return XCTFail", 'XCTAssertTrue(app.buttons["vapor.compact.tab.settings"].isSelected)',
                     'XCTAssertFalse(sessions.isSelected)', 'XCTAssertEqual(relayAccess.value as? String, "Unavailable")'):
            position = flow.index(step, position) + len(step)

    def test_queue_cancellation_refocuses_before_typing_each_message_once(self):
        source = (ROOT / "ios/UITests/CompanionRecoveryTests.swift").read_text()
        case = source.split("func testQueueThenCancelASharedSessionMessage()", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(case.count("typeMessage("), 3)
        self.assertEqual(case.count('tap("ios.input.steer")'), 2)
        steps = ['typeMessage("Check the app"', 'tap("ios.input.queue")', 'capture("ios-input-queued")',
                 'typeMessage("Use the local mirror"', 'tap("ios.input.steer")', 'capture("ios-input-steered")',
                 'tap("ios.input.cancel")', 'capture("ios-input-cancelled")', 'typeMessage("Check the tests"',
                 'tap("ios.input.steer")', 'tap("ios.input.edit")', 'capture("ios-input-restored")']
        position = 0
        for step in steps:
            position = case.index(step, position) + len(step)
        self.assertNotIn(".typeText(", case)
        helper = source.split("private func typeMessage(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(helper.count(".typeText("), 1)
        self.assertLess(helper.index("tapSheetTarget("), helper.index("keyboard.waitForExistence"))
        self.assertLess(helper.index("keyboard.waitForExistence"), helper.index(".typeText("))
        self.assertLess(helper.index(".typeText("), helper.index("value == %@"))
        self.assertLess(helper.index("typeOnce(text)"), helper.index(".typeText("))
        self.assertLess(helper.index("keyboard.exists"), helper.index(".typeText("))
        self.assertEqual(helper.count("tapLetter("), 1)
        self.assertLess(helper.index("keyboard.exists"), helper.index("tapLetter("))
        self.assertIn("if expected.count == 1 { tapLetter(piece, on: keyboard) } else { prompt.typeText(piece) }",
                      " ".join(helper.split()))
        self.assertIn("prompt.value as? String == expected", helper)
        self.assertIn("guard entered, prompt.value as? String == text", helper)
        parts = source.split("private func typeOnce(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("String(text.prefix(1))", parts)
        self.assertIn("guard send(first, first) else { return false }", parts)
        self.assertIn("String(text.dropFirst())", parts)
        self.assertIn("return rest.isEmpty || send(rest, text)", parts)
        self.assertNotRegex(parts, r"\b(?:for|while|repeat)\b")

    def test_cleanup_bounds_every_action_and_verifies_its_own_device_is_gone(self):
        import io
        import json
        from unittest.mock import patch
        replay = (ROOT / "scripts/replay-ios.sh").read_text()
        trap = replay.split("cleanup() {", 1)[1].split("trap cleanup EXIT", 1)[0]
        device = "12345678-90AB-4CDE-8123-0123456789AB"
        other = device.lower().replace("1", "9")
        plan = compile(trap.split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0], "cleanup", "exec")
        for case in ("gone", "terminate", "shutdown", "delete", "list", "refused", "remains",
                     "malformed", "mismatch", "invalid"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                path = Path(folder, "runner.json")
                target = "booted" if case == "invalid" else device
                path.write_text(json.dumps({"ownedSimulator": other if case == "mismatch" else target}))
                calls = []

                def control(args, *, timeout, **kwargs):
                    action = args[2]
                    self.assertTrue(0 < timeout <= 60)
                    expected = {"terminate": [device, "town.vapor.ios"], "shutdown": [device],
                                "delete": [device], "list": ["devices", "-j"]}
                    self.assertEqual(args, ["xcrun", "simctl", action, *expected[action]])
                    calls.append((action, timeout))
                    if case == action:
                        raise subprocess.TimeoutExpired(args, timeout)
                    rows = [{"udid": device.lower() if case == "remains" else other}]
                    inventory = {"devices": {"iOS": [{}] if case == "malformed" else rows}}
                    code = 1 if case == "refused" and action == "delete" else 0
                    return subprocess.CompletedProcess(args, code, json.dumps(inventory).encode(), b"")

                success = case in ("gone", "terminate", "shutdown")
                with patch("sys.argv", ["-", str(path), target, "town.vapor.ios"]), \
                        patch("subprocess.run", control), patch("sys.stderr", new=io.StringIO()) as log:
                    if success:
                        exec(plan, {})
                    else:
                        with self.assertRaises(SystemExit):
                            exec(plan, {})
                if case in ("mismatch", "invalid"):
                    self.assertEqual(calls, [])
                    continue
                self.assertEqual([name for name, _ in calls], ["terminate", "shutdown", "delete", "list"])
                self.assertLessEqual(sum(limit for _, limit in calls), 120)
                self.assertEqual(json.loads(path.read_text())["cleanup"]["ownedSimulatorRemoved"], success)
                if case in ("terminate", "shutdown", "delete", "list"):
                    self.assertIn(case + " timed out", log.getvalue())
        self.assertNotIn("xcrun simctl", trap)

    def test_cleanup_failure_never_hides_the_prior_replay_result(self):
        replay = (ROOT / "scripts/replay-ios.sh").read_text()
        trap = replay[replay.index("cleanup() {"):replay.index("# A cold compiler")]
        for replay_exit, cleanup_exit, expected in ((0, 0, 0), (0, 1, 1), (65, 0, 65), (65, 1, 65)):
            with self.subTest(replay_exit=replay_exit, cleanup_exit=cleanup_exit), tempfile.TemporaryDirectory() as folder:
                tools = Path(folder, "tools")
                tools.mkdir()
                env = dict(os.environ, TASK_DEVICE="owned", BUNDLE_ID="bundle", OUT_DIR=folder, FRAME_TOOLS=str(tools))
                script = ("xcrun() { exit 99; }\n"
                          f"python3() {{ echo cleanup; return {cleanup_exit}; }}\n" + trap + f"exit {replay_exit}")
                result = subprocess.run(["bash", "-euc", script], capture_output=True, text=True, env=env, timeout=5)
                self.assertEqual(result.stdout, "cleanup\n")
                self.assertEqual(result.returncode, expected)

    def test_iphone_build_replay_and_upload_select_the_same_xcode(self):
        upload = job_blocks(WORKFLOW.with_name("ios-testflight.yml").read_text())["upload"]
        build, replay = self.jobs["ios-compile"], self.jobs["ios-journey"]
        self.assertIn("env: &ios-toolchain", build)
        self.assertIn("env: *ios-toolchain", replay)
        self.assertNotIn("DEVELOPER_DIR:", replay)
        tools = re.findall(r"^      DEVELOPER_DIR: (.+)$", build, re.M)
        self.assertEqual(len(tools), 1)
        self.assertRegex(tools[0], r"^/Applications/Xcode_[0-9]+\.[0-9]+\.app/Contents/Developer$")
        self.assertEqual(re.findall(r"^      DEVELOPER_DIR: (.+)$", upload, re.M), tools)
        self.assertNotIn("ios-toolchain", self.jobs["macos-compile"])
        self.assertIn('sdk="$(xcrun --sdk iphonesimulator --show-sdk-version)"', build)
        self.assertIn('echo "simulator_sdk=$sdk" >> "$GITHUB_OUTPUT"', build)
        self.assertIn("simulator_sdk: ${{ steps.xcode.outputs.simulator_sdk }}", build)
        self.assertIn("VAPOR_IOS_SIMULATOR_SDK: ${{ needs.ios-compile.outputs.simulator_sdk }}", replay)

    def test_every_iphone_journey_runs_on_a_standard_runner(self):
        # GitHub bills larger runners in public repositories too. Every job names a standard runner directly.
        standard = {"ubuntu-latest", "ubuntu-24.04", "macos-26", "macos-26-intel", "xcode-27"}
        for workflow in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            text = workflow.read_text()
            runners = re.findall(r"^    runs-on: ([^#\n]+?) *(?:#.*)?$", text, re.M)
            self.assertEqual(len(runners), text.count("runs-on"), workflow.name)
            self.assertLessEqual(set(runners), standard, workflow.name)
        replay = self.jobs["ios-journey"]
        self.assertEqual(re.findall(r"^    runs-on: ([^#\n]+?) *(?:#.*)?$", replay, re.M), ["xcode-27"])
        self.assertIn("runs-on: xcode-27 ", self.jobs["ios-compile"])
        self.assertIn("timeout-minutes: 30", replay)
        setup = (ROOT / "scripts/replay-ios.sh").read_text().split("TASK_DEVICE=\"$(python3", 1)[1].split("\nPY\n", 1)[0]
        self.assertNotIn("host-access", setup)

    def test_new_simulators_boot_without_the_services_no_journey_uses(self):
        import importlib.util
        import io
        import plistlib
        import runpy
        import stat
        import sys
        from unittest.mock import mock_open, patch
        path = ROOT / "scripts/quiet-ios-simulator.py"
        replay = (ROOT / "scripts/replay-ios.sh").read_text()
        call = 'python3 "$ROOT_DIR/scripts/quiet-ios-simulator.py" "$TASK_DEVICE"'
        self.assertEqual(replay.count(call), 2)
        order = [replay.index(step) for step in (
            "device = capture('create'", "\n" + call + "\n", "\ncontrol('boot')\n", "\ncontrol('spawn', 'defaults'",
            "\n" + call + " --check\n", '\nif [[ "${1:-}" == "writing"')]
        self.assertEqual(order, sorted(order))

        spec = importlib.util.spec_from_file_location("quiet", path)
        quiet = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(quiet)
        device = "12345678-90AB-4CDE-8123-0123456789AB"
        with tempfile.TemporaryDirectory() as folder:
            for _ in range(2):
                quiet.write(device, Path(folder))
            own = Path(folder, "com.apple.CoreSimulator.SimDevice." + device)
            self.assertEqual([entry.name for entry in Path(folder).iterdir()], [own.name])
            self.assertEqual(stat.S_IMODE(own.stat().st_mode), 0o700)
            listed = plistlib.loads((own / "disabled.plist").read_bytes())
        self.assertEqual(set(listed.values()), {True})
        self.assertEqual(set(listed), {"com.apple." + label for label in quiet.OFF})
        self.assertEqual(quiet.ROOT, Path("/private/var/tmp"))
        for arguments, writes in (([], True), (["--check"], False)):
            with patch.object(sys, "argv", [str(path), device, *arguments]), patch.object(Path, "mkdir"), \
                    patch("builtins.open", mock_open()) as opened, patch("sys.stdout", new=io.StringIO()), \
                    patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, stdout="")) as ps:
                runpy.run_path(str(path), run_name="__main__")
            self.assertEqual((opened.called, ps.called), (writes, not writes))
        kept = {"SpringBoard", "backboardd", "runningboardd", "notifyd", "usernotificationsd", "tccd", "contactsd",
                "calaccessd", "assetsd", "locationd", "mediaremoted", "sharingd", "lsd", "mobile.installd",
                "pasteboard.pasted", "TextInput.kbd", "pluginkit.pkd", "sharinguiservice"}
        self.assertFalse(kept & set(quiet.OFF))
        # Sources/VaporApp is the Mac app.
        widgets = [str(source.relative_to(ROOT)) for folder in ("ios", "Sources") for source in (ROOT / folder).rglob("*.swift")
                   if "VaporApp" not in source.parts
                   and re.search(r"(?m)^[^/\n]*\bimport\b[^/\n]*\b(?:WidgetKit|ActivityKit)\b", source.read_text())]
        self.assertEqual("chronod" in quiet.OFF, not widgets, f"Widgets, Live Activities, and controls need chronod. "
                         f"Keep it on the list only while no iPhone code uses them: {widgets}")

        # The check reads the Mac's process list and never asks the simulator itself.
        root = "/private/var/run/mnt/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot"
        booted = [f"  700     1 launchd_sim /Users/runner/Library/Developer/CoreSimulator/Devices/{device}/data/bootstrap.plist",
                  "  701     1 launchd_sim /Devices/00000000-0000-4000-8000-000000000000/data/bootstrap.plist",
                  f"  710   700 {root}/System/Library/CoreServices/SpringBoard.app/SpringBoard",
                  f"  711   700 {root}/usr/libexec/lsd runAsRoot"]
        one, two = sorted(label for label in quiet.OFF if "." not in label)[:2]
        listed_here = f"  712   700 {root}/usr/libexec/{two}"
        inside = f"  713   700 {root}/System/Library/PrivateFrameworks/Example.framework/{one} -v"
        elsewhere = [f"  714   701 {root}/usr/libexec/{two}", f"  715     1 /usr/libexec/{one}"]
        for listing, message in ((booted, f"The simulator runs none of the {len(listed)} services on the list."),
                                 (booted + elsewhere, f"The simulator runs none of the {len(listed)} services on the list."),
                                 (booted + [listed_here, inside], "::warning::The simulator runs 2 services that the list switches off: " + f"{one} {two}"),
                                 (elsewhere, "::warning::Couldn't find the simulator's services in the process list."),
                                 ([], "::warning::Couldn't find the simulator's services in the process list."),
                                 (subprocess.TimeoutExpired("ps", 30), "::warning::Couldn't read which services the simulator runs: "),
                                 (subprocess.CalledProcessError(1, "ps"), "::warning::Couldn't read which services the simulator runs: ")):
            with self.subTest(listing=listing), patch("subprocess.run") as run, \
                    patch("sys.stdout", new=io.StringIO()) as output:
                failed = isinstance(listing, Exception)
                run.side_effect = listing if failed else None
                run.return_value = subprocess.CompletedProcess([], 0, stdout="" if failed else "\n".join(listing) + "\n")
                quiet.check(device)
                self.assertTrue(output.getvalue().startswith(message), output.getvalue())
                self.assertEqual(output.getvalue().count("\n"), 1)
                self.assertEqual([call.args[0] for call in run.call_args_list], [["ps", "-axwwo", "pid=,ppid=,command="]])
                self.assertTrue(run.call_args.kwargs["check"])
                self.assertEqual(run.call_args.kwargs["errors"], "replace")
                self.assertLessEqual(run.call_args.kwargs["timeout"], 30)
        for arguments in (["booted"], ["../" + device], [""], [], [device, "--chekc"], [device, "--check", device]):
            result = subprocess.run(["python3", str(path), *arguments], capture_output=True, text=True, timeout=10)
            self.assertEqual((result.returncode, result.stderr),
                             (1, "Expected the UUID of a simulator, and --check or nothing after it.\n"))

    def test_nearby_folder_waits_for_the_named_row_before_testing_its_hit_point(self):
        text = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        case = text.split("func testNearbyFolderReturnsToTheSameListAndClosesOnDisconnect()", 1)[1].split("\n    }", 1)[0]
        control = case.split("func control(", 1)[1].split("\n        }", 1)[0]
        self.assertNotIn(".isHittable", control)
        checks = ('matching(identifier: "ios." + id)', 'NSPredicate(format: "label CONTAINS %@", $0)',
                  "let button = matches.firstMatch", "waitForToolbarButton(button, in: app, timeout: 8)",
                  "XCTAssertEqual(matches.count, 1, id)", "return button")
        positions = [control.index(step) for step in checks]
        self.assertEqual(positions, sorted(positions))
        self.assertIn('tap("folder.next")\n        tap("folder.child", named: "Archives")', case)
        self.assertIn('app.staticTexts["ios.folder.empty"].waitForExistence', case)

    def test_simulator_create_pairs_each_runtime_with_a_supported_phone(self):
        import io
        import json
        from unittest.mock import patch
        replay = (ROOT / "scripts/replay-ios.sh").read_text()
        subprocess.run(["bash", "-n"], input=replay, text=True, check=True)
        setup = replay.split('python3 - "$OUT_DIR/runner.json" <<\'PY\'\n', 1)[1].split("\nPY\n", 1)[0]
        create = compile(setup, "setup", "exec")
        phone = {"identifier": "phone", "name": "iPhone 16"}
        special = {"identifier": "special", "name": "iPhone 18 Pro"}
        tablet = {"identifier": "tablet", "name": "iPad Pro"}
        # Run 52157494248 exposed two images with the same iOS version.
        general = dict(identifier="runtime.iOS-27-2", version="27.2", isAvailable=True,
                       supportedDeviceTypes=[phone, tablet])
        limited = dict(general, identifier="runtime.iOS-27-2-iPhone19-4", supportedDeviceTypes=[special])
        older = dict(general, identifier="runtime.iOS-27-1", version="27.1")
        newer = dict(general, identifier="runtime.iOS-27-3", version="27.3")
        original = dict(general, identifier="runtime.iOS-27-0", version="27.0")
        self.assertIn('if [[ "${1:-}" == "ipad-home" ]]; then\n    export VAPOR_IOS_REPLAY_FAMILY=iPad', replay)
        for runtimes, sdk, expected, *form in (
            ([limited, general], "27.2", (tablet, general), "iPad"),
            ([limited], "27.2", None, "iPad"),
            ([newer, limited, general], "27.2", (tablet, general), "iPad"),
            ([original, general, newer], "27.2", (phone, general)),
            ([original, dict(general, isAvailable=False)], "27.2", None),
            ([original, dict(general, supportedDeviceTypes=[tablet])], "27.2", None),
            ([original], "27.2", None),
            ([limited, general], None, (phone, general)),
            ([general, limited], None, (phone, general)),
            ([older, limited], None, (special, limited)),
            ([dict(general, supportedDeviceTypes=[tablet]), older], None, (phone, older)),
            ([dict(general, supportedDeviceTypes=[]), dict(limited, isAvailable=False)], None, None),
            ([newer, limited, general], "27.2", (phone, general)),
            ([general, newer], "27.2.1", (phone, general)),
            ([general, newer], None, (phone, newer)),
            ([older, newer], "27.2", None),
            ([general], "", None),
            ([general], "27.bad", None),
        ):
            family = form[0] if form else "iPhone"
            env = {"VAPOR_IOS_REPLAY_FAMILY": family}
            if sdk is not None:
                env["VAPOR_IOS_SIMULATOR_SDK"] = sdk
            with self.subTest(runtimes=runtimes, sdk=sdk, family=family), tempfile.TemporaryDirectory() as folder:
                path = Path(folder, "runner.json")
                inventory = {"runtimes": runtimes, "devicetypes": [special, phone, tablet]}

                def capture(args, *, timeout):
                    self.assertEqual(args[:2], ["xcrun", "simctl"])
                    if args[2] == "list":
                        return json.dumps(inventory).encode()
                    self.assertEqual(args[2], "create")
                    self.assertIsNotNone(expected)
                    self.assertEqual(args[-2:], [item["identifier"] for item in expected])
                    return b"12345678-90AB-4CDE-8123-0123456789AB"

                with patch.dict(os.environ, env, clear=True), \
                        patch("sys.argv", ["-", str(path)]), patch("sys.stdout", new=io.StringIO()), \
                        patch("subprocess.check_output", capture):
                    if expected is None:
                        reason = "Expected an iOS simulator SDK" if sdk in ("", "27.bad") else f"No supported {family}"
                        with self.assertRaisesRegex(SystemExit, reason):
                            exec(create, {})
                        self.assertFalse(path.exists())
                    else:
                        exec(create, {})
                        record = json.loads(path.read_text())
                        self.assertEqual((record["deviceType"], record["runtime"]),
                                         tuple(item["identifier"] for item in expected))

    def test_slow_boot_leaves_one_bounded_window_for_status_and_keyboard_on_the_owned_device(self):
        import io
        import json
        from unittest.mock import patch
        replay = (ROOT / "scripts/replay-ios.sh").read_text()
        setup = replay.split('python3 - "$OUT_DIR/runner.json" <<', 1)[1].split('run_ios_tests "$1"', 1)[0]
        create, boot = [compile(block.split("\nPY\n", 1)[0], "setup", "exec")
                        for block in setup.split("'PY'\n")[1:]]
        device = "12345678-90AB-4CDE-8123-0123456789AB"
        inventory = {"runtimes": [{"identifier": "runtime.iOS-26", "isAvailable": True, "version": "26.2"}],
                     "devicetypes": [{"identifier": "phone", "name": "iPhone 16"}]}
        # Remaining seconds before each action on two #563 runners. The Share
        # keyboard command ran out at 33.6s. Model a 45s write and keep both
        # actions within the original 360 + 120 second ceiling.
        recorded = {
            "host-access": ([360, 300.4, 299.7, 298.9, 295.1, 28.7], 90.3, 9.2, 58.4),
            "share": ([360, 287.6, 287.1, 286.6, 283.5, 144.4], 110.8, 45, 120),
        }
        for case in ("warm", "cold", *recorded, "missing", "stall", "overrun", "error",
                     "status-timeout", "post-overrun", "keyboard-timeout"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                path = Path(folder, "runner.json")
                clock = [100.0]
                actions = []

                def control(args, *, timeout, **kwargs):
                    self.assertEqual(args[:2], ["xcrun", "simctl"])
                    action = args[2]
                    actions.append(action)
                    self.assertLessEqual(clock[0] + timeout, 580)
                    if case in recorded:
                        trace, status, keyboard, remaining = recorded[case]
                        if len(actions) < len(trace):
                            self.assertAlmostEqual(timeout, trace[len(actions) - 1])
                            clock[0] = 460 - trace[len(actions)]
                        else:
                            duration = status if action == "status_bar" else keyboard
                            if timeout < duration:
                                raise subprocess.TimeoutExpired(args, timeout)
                            self.assertAlmostEqual(timeout, max(120, trace[-1]) if action == "status_bar" else remaining)
                            clock[0] += duration
                    else:
                        # Default boot completes at 375. A faster one keeps the original deadline.
                        end = 460 if case == "warm" else {"status_bar": 495, "spawn": 507}.get(action, 460)
                        self.assertAlmostEqual(timeout, end - clock[0])
                        clock[0] += {"boot": 111, "bootstatus": 50 if case == "warm" else 128}.get(action, 12)
                    if action == "list":
                        return json.dumps(inventory).encode()
                    if action == "create":
                        self.assertEqual(args[-2:], ["phone", "runtime.iOS-26"])
                        return ("booted" if case == "missing" else device).encode()
                    self.assertEqual(args[3], device)
                    self.assertTrue(kwargs["check"])
                    if action == "bootstatus":
                        self.assertEqual(args[-1], "-b")
                        if case == "stall":
                            raise subprocess.TimeoutExpired(args, timeout)
                        if case == "overrun":
                            clock[0] += 100
                    if action == "status_bar":
                        self.assertEqual(args[4:], ["override", "--time", "9:41", "--batteryState", "charged",
                                                    "--batteryLevel", "100"])
                        if case == "error":
                            raise subprocess.CalledProcessError(1, args)
                        if case == "status-timeout":
                            raise subprocess.TimeoutExpired(args, timeout)
                        if case == "post-overrun":
                            clock[0] += 110
                    if action == "spawn":
                        self.assertEqual(args[4:], ["defaults", "write", "com.apple.keyboard.preferences",
                                                    "DidShowContinuousPathIntroduction", "-bool", "true"])
                        if case == "keyboard-timeout":
                            raise subprocess.TimeoutExpired(args, timeout)

                with patch("sys.argv", ["-", str(path)]), patch("sys.stdout", new=io.StringIO()) as received, \
                        patch("subprocess.check_output", control), patch("subprocess.run", control), \
                        patch("time.monotonic", lambda: clock[0]):
                    if case == "missing":
                        with self.assertRaises(SystemExit):
                            exec(create, {})
                        self.assertEqual(received.getvalue(), "")
                        continue
                    exec(create, {})
                    self.assertEqual(received.getvalue().strip(), device)
                    self.assertEqual(json.loads(path.read_text())["ownedSimulator"], device)
                    with patch("sys.argv", ["-", str(path), device]):
                        if case in ("warm", "cold", *recorded):
                            exec(boot, {})
                        else:
                            expected = {"overrun": SystemExit, "stall": subprocess.TimeoutExpired,
                                        "status-timeout": subprocess.TimeoutExpired, "post-overrun": SystemExit,
                                        "keyboard-timeout": subprocess.TimeoutExpired, "error": subprocess.CalledProcessError}
                            with self.assertRaises(expected[case]):
                                exec(boot, {})
                expected = ["list", "list", "create", "boot", "bootstatus"]
                if case not in ("stall", "overrun"):
                    expected.append("status_bar")
                if case in ("warm", "cold", *recorded, "keyboard-timeout"):
                    expected.append("spawn")
                self.assertEqual(actions, expected)

    def test_reattach_only_to_the_owned_booted_simulator_after_a_full_bootstatus_timeout(self):
        import io
        import json
        from unittest.mock import patch
        replay = (ROOT / "scripts/replay-ios.sh").read_text()
        setup = replay.split('python3 - "$OUT_DIR/runner.json" "$TASK_DEVICE" <<\'PY\'\n', 1)[1].split("\nPY\n", 1)[0]
        # The session-actions runner had 327.8s left at boot and waited 325.1s
        # for bootstatus. Recheck once, leaving at least a minute for setup.
        device = "12345678-90AB-4CDE-8123-0123456789AB"
        runtime = "runtime.iOS-26"
        for case in ("ready", "unavailable", "absent", "stopped", "wrong-runtime", "other-device",
                     "ambiguous", "inventory-timeout", "inventory-error", "second-timeout",
                     "expired", "late-inventory", "boot-error"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                path = Path(folder, "runner.json")
                path.write_text(json.dumps(dict(ownedSimulator=device, runtime=runtime, setupDeadline=360)))
                clock = [32.2]
                actions = []

                def control(args, *, timeout, **kwargs):
                    self.assertEqual(args[:2], ["xcrun", "simctl"])
                    action = args[2]
                    actions.append(action)
                    self.assertGreater(timeout, 0)
                    self.assertLessEqual(clock[0] + timeout, 480)
                    if action == "list":
                        self.assertEqual(args[3:], ["devices", "-j"])
                        self.assertLessEqual(timeout, 15)
                        if case == "inventory-timeout":
                            raise subprocess.TimeoutExpired(args, timeout)
                        if case == "inventory-error":
                            raise subprocess.CalledProcessError(1, args)
                        clock[0] += 18 if case == "late-inventory" else 2
                        entry = dict(udid="other" if case == "other-device" else device,
                                     state="Shutdown" if case == "stopped" else "Booted",
                                     isAvailable=case != "unavailable")
                        group = "other" if case == "wrong-runtime" else runtime
                        entries = [] if case == "absent" else [entry] * (2 if case == "ambiguous" else 1)
                        return json.dumps({"devices": {group: entries}}).encode()
                    self.assertEqual(args[3], device)
                    self.assertTrue(kwargs["check"])
                    if action == "boot":
                        self.assertAlmostEqual(timeout, 327.8)
                        clock[0] += 2.7
                    if action == "bootstatus":
                        if len(actions) == 2:
                            self.assertAlmostEqual(timeout, 325.1)
                            self.assertEqual(args[4:], ["-b"])
                            if case == "boot-error":
                                raise subprocess.CalledProcessError(1, args)
                            clock[0] += timeout + {"expired": 61, "late-inventory": 50}.get(case, 1)
                            raise subprocess.TimeoutExpired(args, timeout)
                        self.assertEqual(args[4:], [])
                        self.assertAlmostEqual(clock[0] + timeout, 420)
                        if case == "second-timeout":
                            raise subprocess.TimeoutExpired(args, timeout)
                        clock[0] = 419
                    if action == "status_bar":
                        self.assertAlmostEqual(timeout, 61)
                        clock[0] += 50
                    if action == "spawn":
                        self.assertAlmostEqual(timeout, 11)

                with patch("sys.argv", ["-", str(path), device]), patch("sys.stdout", new=io.StringIO()), \
                        patch("subprocess.check_output", control), patch("subprocess.run", control), \
                        patch("time.monotonic", lambda: clock[0]):
                    if case == "ready":
                        exec(setup, {})
                    else:
                        failure = (subprocess.CalledProcessError if case in ("inventory-error", "boot-error")
                                   else subprocess.TimeoutExpired)
                        with self.assertRaises(failure):
                            exec(setup, {})
                expected = ["boot", "bootstatus"]
                if case not in ("expired", "boot-error"):
                    expected.append("list")
                if case in ("ready", "second-timeout"):
                    expected.append("bootstatus")
                if case == "ready":
                    expected.extend(["status_bar", "spawn"])
                self.assertEqual(actions, expected)
                self.assertEqual(json.loads(path.read_text()), dict(ownedSimulator=device, runtime=runtime))

    def test_prebuilt_journeys_require_the_archived_frame_checker_without_compiling(self):
        build = step_run_script(self.jobs["ios-compile"], "Build iOS companion and UI test runner once")
        self.assertIn("ios/Journeys/CheckFrame.swift -o dist/ios-Debug/Build/check-frame", build)
        self.assertIn('ios-simulator-products.tar" Products check-frame', build)
        replay = (ROOT / "scripts/replay-ios.sh").read_text(encoding="utf-8")
        start = replay.index('if [[ "${VAPOR_IOS_PREBUILT:-0}" == "1" ]]')
        setup = replay[start:replay.index('TASK_DEVICE="$(python3 - "$OUT_DIR/runner.json" <<', start)]
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            checker = root / "dist/ios-Debug/Build/check-frame"
            checker.parent.mkdir(parents=True)
            (root / "scripts").mkdir()
            (root / "scripts/apple-toolchain.sh").write_text("exit 7")
            (root / "scripts/replay-ios-share.py").write_text(
                "import os, subprocess\nsubprocess.run([os.environ['VAPOR_IOS_FRAME_CHECK']], check=True)\n")
            command = ["bash", "-euc", "xcrun() { exit 8; }\n" + setup + "run_ios_tests draft-recovery"]
            env = dict(os.environ, ROOT_DIR=folder, VAPOR_IOS_PREBUILT="1", TASK_DEVICE="phone", OUT_DIR=folder)
            rejected = subprocess.run(command, env=env, capture_output=True, text=True, timeout=10)
            self.assertIn("Missing prebuilt iOS frame checker", rejected.stderr)
            self.assertNotEqual(rejected.returncode, 0)
            checker.write_text("#!/bin/sh\necho checked\n")
            checker.chmod(0o700)
            result = subprocess.run(command, env=env, capture_output=True, text=True, check=True, timeout=10)
            self.assertEqual(result.stdout, "checked\n")

    def test_xctest_validation_only_retries_a_decoder_timeout_on_the_same_attachment(self):
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        source = script.read_text(encoding="utf-8")
        plan = compile(source[:source.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, VAPOR_IOS_FRAME_CHECK="check-frame"):
            scope = {"__file__": str(script)}
            with patch("sys.argv", [str(script), "phone", folder, "share"]):
                exec(plan, scope)
            path = Path(folder, "exported.png")
            path.write_bytes(b"attachment")
            for results, error in [([0], None), ([1], "Blank"), ([None, 0], None),
                                   ([None, 1], "Blank"), ([None, 75], "Blank"), ([None, None], "timed out")]:
                calls = []

                def run(command, stdin, timeout):
                    self.assertEqual(command, ["check-frame"])
                    self.assertEqual(stdin.read(), b"attachment")
                    calls.append(timeout)
                    code = results[len(calls) - 1]
                    if code is None or (len(calls) == 2 and timeout < 45):
                        raise subprocess.TimeoutExpired(command, timeout)
                    return subprocess.CompletedProcess(command, code)

                with self.subTest(results=results), patch("subprocess.run", run), tempfile.TemporaryDirectory() as output:
                    scope["output"] = Path(output)
                    if error:
                        with self.assertRaisesRegex(SystemExit, error):
                            scope["save_attachment"](path, "checked")
                    else:
                        scope["save_attachment"](path, "checked")
                    expected = Path(output, "failed-checked.png" if error else "checked.png")
                    self.assertEqual(list(Path(output).iterdir()), [expected])
                    self.assertEqual(expected.read_bytes(), b"attachment")
                    self.assertEqual(calls, [10, 90][:len(results)])

    def test_failed_replay_exports_only_diagnostic_images_and_still_fails(self):
        import io
        import runpy
        import sys
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        def command(args, **kwargs):
            if args[0] == "xcodebuild":
                Path(args[args.index("-resultBundlePath") + 1]).mkdir()
                return subprocess.CompletedProcess(args, 65)
            if "summary" in args:
                return subprocess.CompletedProcess(args, 0, stdout=(
                    '{"testFailures":[{"testName":"testSharedTab","failureText":"Sharing timed out."}]}'
                ))
            print("Skipped export for tests without attachments", file=sys.stderr)
            self.assertNotIn("--only-failures", args)
            images = Path(args[args.index("--output-path") + 1])
            images.mkdir()
            for name in ("failure.jpg", "screen.png", "recording.mov", "data.txt"):
                (images / name).write_bytes(b"synthetic")
            return subprocess.CompletedProcess(args, 0)

        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, VAPOR_IOS_PREBUILT="0"), \
                patch("sys.argv", [str(script), "phone", folder, "writing"]), \
                patch("subprocess.run", side_effect=command), patch("sys.stderr", new_callable=io.StringIO) as log:
            with self.assertRaises(SystemExit) as failed:
                runpy.run_path(str(script))
            self.assertEqual(failed.exception.code, 65)
            self.assertEqual(log.getvalue().splitlines()[-1], "testSharedTab Sharing timed out.")
            self.assertEqual({p.name for p in Path(folder).iterdir()},
                             {"failed-failure.jpg", "failed-screen.png", "failed-writing.xcresult"})

    def test_question_keeps_failure_images_and_checks_the_receipt_before_and_after_each_frame(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        body = source.split("func testCheckQuestionReceiptAfterLostDeliveryResponse()", 1)[1].split("\n    }", 1)[0]
        first = body.split('let scan = app.buttons["ios.question.scan"]', 1)[1].split('tap("notification-form-option-0")', 1)[0]
        self.assertNotIn('tap("ios.question.scan")', body)
        self.assertEqual(first.count(".tap()"), 1)
        self.assertNotIn("tapSheetTarget(", first)
        position = 0
        for check in ("waitForToolbarButton(scan, in: app, timeout: 60)", "assertSheetTarget(scan", "app.state == .runningForeground",
                      "scan.isEnabled", "scan.isHittable", "scan.tap()", "choose.waitForExistence(timeout: 12)",
                      'checkpoint("ios-question-missing-form", in: app)', "XCTFail("):
            position = first.index(check, position) + len(check)
        self.assertEqual(body.count("app.launch()"), 2)
        self.assertNotIn('tap("notification-form-confirm")', body)
        self.assertEqual(body.count('app.buttons["notification-form-confirm"]'), 1)
        self.assertNotIn("confirm.tap(", body)
        self.assertNotIn("confirm.press(", body)
        self.assertEqual(body.count('pressConfirmedButton('), 1)
        review = body.split('checkpoint("ios-question-review", in: app)', 1)[1]
        position = 0
        for token in ('guard pressConfirmedButton(confirm, in: app, "Send answer", duration: 0.25, current:',
                      "app.state == .runningForeground", 'confirm.label == "Send answer"',
                      'app.staticTexts["Now"].exists',
                      '"Answer to session studio-build"', '!app.buttons["ios.question.receipt"].exists',
                      'if !current { checkpoint("ios-question-changed-answer", in: app) }',
                      "return current", "}) else { return }"):
            position = review.index(token, position) + len(token)
        sent = review.split("app.terminate()", 1)[0]
        self.assertNotIn("tapSheetTarget(", sent)
        self.assertIn(r'guard app.buttons["ios.question.receipt"].wait(for: \.isHittable, toEqual: true, timeout: 6)', sent)
        self.assertIn('checkpoint("ios-question-no-receipt", in: app)', sent)
        self.assertIn("return XCTFail(", sent)
        self.assertNotIn("tap(", sent)
        self.assertNotIn("press(", sent)
        self.assertIn("XCTAssertFalse(confirm.exists)", sent)
        self.assertIn("XCTAssertFalse(option.exists)", sent)
        self.assertNotIn('tap("ios.question.resume")', body)
        resumed = body.split('checkpoint("ios-question-reopened", in: app)', 1)[1]
        self.assertEqual(resumed.count(".tap()"), 1)
        position = 0
        for check in ("app.state == .runningForeground", "assertSheetTarget(resume,", "app.frame.contains(",
                      "resume.isEnabled", 'resume.label == "Check last answer"', "resume.tap()",
                      "guard result.wait(", 'checkpoint("ios-question-did-not-resolve", in: app)', "return XCTFail("):
            position = resumed.index(check, position) + len(check)
        self.assertIn("addTeardownBlock { try QuestionFrame.endGroup(startingAt: name) }", source)
        for step in ("review", "check", "reopened", "received"):
            self.assertEqual(body.count('checkpoint("ios-question-' + step + '", in: app) {'), 1)
        forum = source.split("func testForumOpensOnlyTheReferencedShareAndReturnsAfterWithdrawal()", 1)[1].split("\n    }", 1)[0]
        self.assertNotIn("screenshot()", forum)
        for step in ("copy", "ready", "open", "withdrawn"):
            self.assertEqual(forum.count('checkpoint("ios-forum-image-' + step + '", in: app) {'), 1)
        capture = source.split("private func checkpoint(", 1)[1].split("\n    }", 1)[0]
        self.assertIn("XCTAttachment(screenshot: XCUIScreen.main.screenshot())", capture)
        self.assertLess(capture.index("app.state == .runningForeground"), capture.index("QuestionFrame.request(name)"))
        self.assertLess(capture.index("add(image)"), capture.rindex("app.state == .runningForeground"))

    def test_pending_phone_history_shows_the_last_summary_without_claiming_work(self):
        source = (ROOT / "Sources/VaporIOS/IOSChapterHistory.swift").read_text()
        card = source.split("struct IOSChapterHistoryCard: View", 1)[1]
        self.assertIn(r'page.pending ? "Turn \(current.last)" : "Latest turn \(current.last)"', card)
        self.assertIn(r'page.pending ? "\(title) and turn \(item.last)" : "\(title) and latest turn \(item.last)"', card)
        self.assertIn(r'page.firstMissingTurn.map { "No summary yet for turn \($0)." }', card)
        self.assertIn('?? "No newer summary yet."', card)
        self.assertIn("SummaryShimmer(active: true, repeats: false)", card)
        detail = (ROOT / "Sources/VaporIOS/IOSSessionsView.swift").read_text()
        self.assertIn(".onPreferenceChange(SummaryHighlightActive.self)", detail)
        self.assertIn("!highlightingSummary && display.activity == task.headline", detail)
        self.assertIn(r".environment(\.vaporSessionMotionVisible, parentVisible && conversationVisible && !showingBrowser", detail)
        field = (ROOT / "Sources/VaporUI/VaporFieldDetail.swift").read_text()
        self.assertIn(r".transformEnvironment(\.vaporSessionMotionVisible) { $0 = $0 && !sheet }", field)
        scroll = (ROOT / "Sources/VaporUI/VaporSmoothScrollView.swift").read_text()
        self.assertIn(r".environment(\.vaporSessionMotionVisible, environment.vaporSessionMotionVisible)", scroll)
        self.assertIn("motion?.stopSweep()", scroll)
        self.assertNotIn("Summarizing", card)
        shimmer = (ROOT / "Sources/VaporUI/SummaryShimmer.swift").read_text()
        self.assertIn("repeats: Bool = true", shimmer)
        self.assertIn("private var motion = VaporMotion.Activity()", shimmer)
        self.assertIn("if active, let pass = motion.pass", shimmer)
        self.assertIn("Highlight(pass: pass, repeats: repeats)", shimmer)
        motion = (ROOT / "Sources/VaporUI/VaporMotion.swift").read_text()
        activity = motion.split("struct Activity: DynamicProperty", 1)[1].split("\n    }", 1)[0]
        for guard in ("accessibilityReduceMotion", "reduceMotion: reduceMotion",
                      "contrast != .increased", "activationPolicy() != .prohibited", "acceptsActivity(in: key",
                      "guard visible, scene == .active", "!VaporHaptics.isRecording"):
            self.assertIn(guard, activity)
        self.assertIn("reduceMotion ? nil : animation", motion)
        self.assertIn("if repeats {", shimmer)
        self.assertIn("withAnimation(pass.repeatForever(autoreverses: false))", shimmer)
        self.assertIn("withAnimation(pass, completionCriteria: .removed)", shimmer)
        self.assertIn("completion: { finished = true }", shimmer)
        self.assertIn(".preference(key: SummaryHighlightActive.self, value: !finished)", shimmer)
        text = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        body = text.split("func testLiveChangesKeepTheSelectedChapterReadableAndRetireItOnDisconnect()", 1)[1].split("\n    }", 1)[0]
        position = 0
        for check in ('latest.label, "Latest turn 4 summary"', "reveal(pending)",
                      'pending.label, "No summary yet for turn 5."', 'latest.label, "Turn 4 summary"',
                      "XCTAssertTrue(signature.exists)", "XCTAssertLessThan(latest.frame.midY, pending.frame.midY)",
                      'capture("ios-history-pending")',
                      "XCTAssertFalse(pending.exists)", 'latest.label, "Latest turn 5 summary"',
                      'capture("ios-history-rollover")', "XCTAssertFalse(latest.exists)",
                      'capture("ios-history-reconnect")'):
            position = body.index(check, position) + len(check)

    def test_replacing_the_session_pane_closes_its_reader_before_the_next_frame(self):
        folder = ROOT / "Sources/VaporIOS"
        store = (folder / "IOSPoolStore.swift").read_text()
        selection = store.split("var sessionSelection = CompanionSessionSelection()", 1)[1].split("var inspectedTaskIdentity", 1)[0]
        self.assertIn("sessionSelection.detail != oldValue.detail || sessionSelection.reader != nil", selection)
        self.assertIn("chapterAccess?.revoke()", selection)
        mission = store.split("func beginMission()", 1)[1].split("\n    }", 1)[0]
        self.assertLess(mission.index("chapterAccess?.revoke()"), mission.index("navigation.beginMission()"))
        sessions = (folder / "IOSSessionsView.swift").read_text()
        composer = sessions.split("case .newSession(let focus):", 1)[1].split("\n        }", 1)[0]
        self.assertLess(composer.index("store.chapterAccess?.revoke()"), composer.index("showNewTaskSheet = true"))
        self.assertIn("!showNewTaskSheet && mission == nil && store.sessionSelection.reader == nil", sessions)
        self.assertIn("files: files, detailVisible: readingVisible", sessions)
        history = (folder / "IOSChapterHistory.swift").read_text()
        self.assertIn("store.selectedTab == .tasks, detailVisible()", history)
        for kind in ["reply", "png"]:
            self.assertIn(f"kind: .{kind}, detailVisible: detailVisible", history)
        turn = (folder / "IOSSharedTurn.swift").read_text()
        self.assertIn("store.isPreview ? fixture : detailVisible?() == true", turn)
        # Navigation can cover and restore a pane between a scan and .task.
        for reader, worker in [(history, "read"), (turn, "run")]:
            scan = reader.split("private func scanned(", 1)[1].split("private func ", 1)[0]
            self.assertIn("store.chapterAccess = grant", scan)
            self.assertLess(scan.index("store.chapterAccess = grant"), scan.index("attempt = id"))
            body = reader.split(f"private func {worker}(", 1)[1].split("let binding = try await", 1)[0]
            self.assertIn("let grant = access, store.chapterAccess === grant", body)
            self.assertNotIn("store.chapterAccess?.revoke()", body)

    def test_changing_expansion_still_applies_live_summary_and_offer_withdrawals(self):
        source = (ROOT / "Sources/VaporIOS/IOSChapterHistory.swift").read_text()
        response = source.split("let data = try await link.update(expand: first)", 1)[1].split("let idle =", 1)[0]
        self.assertNotIn("continue", response)
        read = response.index("SharedChapterHistory.read(data, requested: first, displaying: expand)")
        self.assertLess(response.index("guard live()"), read)
        for update in ("reading.update(next.reading)", "files.update(next.preview, folder: next.folder)",
                       "page = next", "if input?.match != next.input", "reading.discardEdit()", "input = nil"):
            self.assertLess(read, response.index(update))

    def test_history_stops_at_the_first_visible_hit_and_keeps_the_tab_bar_boundary(self):
        text = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        live = text.split("func testLiveChangesKeepTheSelectedChapterReadableAndRetireItOnDisconnect()", 1)[1].split("\n    }", 1)[0]
        paused = text.split("func testSummaryHistoryClosesWhenUpdatesPause()", 1)[1].split("\n    }", 1)[0]
        for case in (live, paused):
            reveal = case.split("func reveal(", 1)[1].split("\n        }", 1)[0]
            self.assertNotIn(".isHittable", reveal)
            self.assertEqual(reveal.count("revealHistoryItem("), 1)
            self.assertIn("reveal(control", case)
            self.assertIn("assertTapTarget(control)", case)
            self.assertEqual(case.count("control.tap()"), 1)
        self.assertIn("above: bottom, timeout: 6", live)
        self.assertIn("reveal(signature, above: tabs.frame.minY)", live)
        self.assertIn('tap("turns.3")', live)
        self.assertIn("XCTAssertTrue(first.waitForExistence(timeout: 5))", live)
        helper = text.split("private func revealHistoryItem(", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(helper.count(".isHittable"), 1)
        steps = ("app.state == .runningForeground", "element.snapshot()", "!frame.isEmpty", "!frame.isInfinite",
                 "screen.intersects(frame)", "frame.maxY <= bottom", "element.isHittable { return true }",
                 "if swipes < 3", "viewport.swipeDown()", "viewport.swipeUp()", "swipes += 1",
                 "if poll == nil", "SheetTransitionPoll(", "poll?.nextDelay(")
        positions = [helper.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))

    def test_reconnected_history_advances_once_before_checking_idle(self):
        text = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        body = text.split("func testLiveChangesKeepTheSelectedChapterReadableAndRetireItOnDisconnect()", 1)[1].split("\n    }", 1)[0]
        finish = body.split('capture("ios-history-reconnect")', 1)[1]
        self.assertEqual(finish.count("next.press("), 1)
        self.assertNotIn("next.tap()", finish)
        press = finish.index("next.press(forDuration: 0.15)")
        for check in ('tap("read")', 'XCTAssertTrue(app.staticTexts["Published the build."].exists)',
                      "app.state == .runningForeground", "next.isEnabled", 'assertSheetTarget(next, "Next")',
                      "app.windows.firstMatch.frame.contains(frame)"):
            self.assertLess(finish.index(check), press)
        after = finish[press:]
        self.assertIn(r'let idle = status.wait(for: \.label, toEqual: "Idle", timeout: 6)', after)
        self.assertLess(after.index('if !idle { capture("ios-history-missed-next") }'), after.index("XCTAssertTrue(idle"))
        self.assertIn(r'latest.wait(for: \.label, toEqual: "Current chapter and latest turn 5 summary", timeout: 6)', after)
        self.assertIn("XCTAssertEqual(result.count, 1)", after)
        self.assertIn('capture("ios-history-restored")', after)

    def test_turn_image_stops_before_accessibility_after_a_failed_launch(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        body = source.split("func testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage()", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(body.count("app.launch()"), 1)
        launch, actions = body.split("app.launch()", 1)
        self.assertNotIn("addTeardownBlock", launch)
        before, after = actions.split("openBuildSession(in: app)", 1)
        self.assertEqual(before.strip(), "guard run.totalFailureCount == 0 else { return }")
        self.assertTrue(after.strip().startswith("guard run.totalFailureCount == 0 else { return }"))
        self.assertLess(after.index("addTeardownBlock"), after.index("try await rotate(wide:"))

    def test_turn_image_stops_at_the_first_missing_screen_after_one_scoped_tap(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        body = source.split("func testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage()", 1)[1].split("\n    }", 1)[0]
        tap = body.split("func tap(", 1)[1].split("\n        }", 1)[0]
        self.assertNotIn("app.swipe", body)
        self.assertNotIn(".tap()", tap)
        self.assertNotIn("tapSheetTarget(", tap)
        self.assertNotIn(".coordinate(", tap)
        self.assertEqual(tap.count(".press("), 1)
        for step in ("let button = app.buttons[identifier]", "app.scrollViews.containing(.button",
                     "revealTurnContent(", "button.isEnabled", "assertSheetTarget(button, identifier)",
                     "window.frame.contains(frame)", "app.state == .runningForeground"):
            self.assertLess(tap.index(step), tap.index("button.press(forDuration: 0.15)"))
        self.assertIn('checkpoint("ios-turn-image-failed-', body)
        self.assertEqual(body.count('try tap("scan")'), 1)
        after = body.split('try tap("scan")', 1)[1].split('try review("sample")', 1)[0]
        self.assertIn('guard app.staticTexts["ios.turnImage.instructions"].waitForExistence', after)
        self.assertIn("throw failed(", after)
        for screen in ("confirm", "image", "problem"):
            self.assertIn("guard " + screen + ".wait(", body)

    def test_activity_relaunch_uses_xctest_once_to_switch_to_the_long_prompt(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        activity = source.split("func testOpenSessionTracksActivityAndRetiresOldRequests()", 1)[1].split("\n    }", 1)[0]
        prompt = source.split("func checkQuestionWhileReadingALongPrompt(in app: XCUIApplication)", 1)[1].split("\n    }", 1)[0]
        self.assertNotIn("app.terminate()", activity + prompt)
        self.assertEqual(activity.count("checkQuestionWhileReadingALongPrompt(in: app)"), 1)
        self.assertLess(activity.index('capture("ios-activity-ready")'), activity.index("checkQuestionWhileReadingALongPrompt("))
        self.assertEqual(prompt.count("app.launch()"), 1)
        self.assertLess(prompt.index('["VAPOR_IOS_ACTIVITY_UPDATES"] = "scrolled"'), prompt.index("app.launch()"))
        self.assertLess(prompt.index("app.launch()"), prompt.index("conversation.swipeUp()"))
        self.assertIn('XCTAssertEqual(text.label, "Run the tests again?")', prompt)

    def test_session_alert_starts_in_the_foreground_and_waits_for_its_delivery(self):
        preview = (ROOT / "Sources/VaporIOS/IOSPreview.swift").read_text()
        setup = preview.split("static func configure(", 1)[1].split("static func workspace(", 1)[0]
        self.assertNotIn(".sessionAlert", setup)
        control = preview.split("struct SessionAlertControl: View {", 1)[1].split("\n    }", 1)[0]
        self.assertLess(control.index("guard phase == .ready"), control.index("phase = .scheduling"))
        self.assertLess(control.index("phase = .scheduling"), control.index("Task {"))
        self.assertIn(".disabled(phase != .ready)", control)
        self.assertEqual(control.count("requestAuthorization("), 1)
        self.assertIn("[.alert, .provisional]", control)
        self.assertLess(control.index("guard phase == .starting"), control.index("phase = .authorizing"))
        self.assertLess(control.index("phase = .authorizing"), control.index("requestAuthorization("))
        for reply in ["requestAuthorization(", "IOSNotificationAccess.read()"]:
            after = control.split(reply, 1)[1]
            self.assertLess(after.index("phase == .authorizing"), after.index(".ready"))
        self.assertIn("case .provisional, .authorized: phase = .ready", control)
        post = control.split("func postSessionNotification() async throws {", 1)[1]
        self.assertNotIn("requestAuthorization(", post)
        self.assertEqual(post.count("center.add(request)"), 1)
        self.assertIn("UNNotificationRequest(identifier: id,", post)
        self.assertEqual(control.count("phase = .delivered"), 1)
        receipt = "center.deliveredNotifications().contains(where: { $0.request.identifier == id })"
        self.assertLess(post.index("center.add(request)"), post.index(receipt))
        self.assertLess(post.index(receipt), post.index("phase = .delivered"))
        source = (ROOT / "ios/UITests/CompanionRecoveryTests.swift").read_text()
        case = source.split("func testOpeningNotificationReturnsToAskingSession()", 1)[1].split("\n    }", 1)[0]
        before_home = case.split("guard pressHomeToBackground(app)", 1)[0]
        self.assertIn('QuestionFrame.request("ios-alert-launch")', before_home)
        self.assertIn('launch("session-alert")', before_home)
        self.assertIn('VAPOR_IOS_ALERT_LAUNCH', control)
        self.assertLess(before_home.index("send.value as? String"), before_home.index("send.tap()"))
        self.assertEqual(before_home.count("send.tap()"), 1)
        access = before_home.index(r"send.wait(for: \.isEnabled, toEqual: true, timeout: 20)")
        self.assertLess(before_home.index("row.waitForExistence"), access)
        self.assertLess(access, before_home.index("send.tap()"))
        self.assertIn('toEqual: "Session notification delivered", timeout: 8', before_home)
        self.assertLess(before_home.index("send.tap()"), before_home.index('toEqual: "Session notification delivered"'))
        self.assertIn("guard let alert = sessionNotification(in: home)", case)

    def test_notification_card_requires_a_visible_snapshot_before_a_live_hit_query(self):
        source = (ROOT / "ios/UITests/CompanionRecoveryTests.swift").read_text()
        find = source.split("private func sessionNotification(", 1)[1].split("    // spec[", 1)[0]
        activate = source.split("func testOpeningNotificationReturnsToAskingSession()", 1)[1].split('let open = home.buttons', 1)[0]
        self.assertIn("for visit in 0..<2", find)
        self.assertIn("let y: CGFloat = visit == 0 ? 0 : 0.01", find)
        self.assertIn("let edge = home.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))", find)
        self.assertEqual(find.count("edge.press(forDuration: 0.1, thenDragTo: bottom)"), 1)
        self.assertNotIn(".tap()", find)
        self.assertIn("notificationFrame(item,", find)
        self.assertIn("notificationFrame(alert,", activate)
        self.assertNotIn("isHittable", activate)
        self.assertNotIn("item.isHittable", find)
        self.assertNotIn("item.wait(for:", find)
        self.assertEqual(activate.count("alert.coordinate(withNormalizedOffset: settled.offset).tap()"), 1)
        helper = source.split("private func notificationFrame(", 1)[1].split("    private func", 1)[0]
        self.assertLess(helper.index("try? item.snapshot()"), helper.index("item.isHittable"))
        self.assertIn("func testNotificationHitRequiresTwoVisibleFrames()", source)

    def test_rotation_keeps_one_request_and_bounded_post_delivery_checks(self):
        source = (ROOT / "ios/UITests/Rotation.swift").read_text()
        self.assertEqual(source.count("XCUIDevice.shared.orientation ="), 1)
        self.assertEqual(source.count("    change()"), 1)
        self.assertLess(source.index("    change()"), source.index("min(limit, now() + seconds)"))
        self.assertIn("let limit = now() + 60", source)
        self.assertIn("previous == bounds, content() { return now() < end }", source)
        self.assertIn("func testRotationSeparatesSystemDeliveryFromAppResponse()",
                      (ROOT / "ios/UITests/IOSTabTests.swift").read_text())

    def test_turn_image_holds_the_screen_for_every_capture_and_keeps_the_rotation_diagnostic(self):
        source = (ROOT / "ios/UITests/SessionRowActionTests.swift").read_text()
        body = source.split("func testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage()", 1)[1].split("\n    }", 1)[0]
        self.assertEqual(body.count("XCUIScreen.main.screenshot()"), 1)
        self.assertIn('failure.name = "Turn image rotation failed"', body)
        rotation = body.split("func rotate(wide: Bool)", 1)[1].split("struct ImageStepFailure:", 1)[0]
        self.assertIn("!wide || (image.exists && image.frame.minX > title.frame.maxX)", rotation)
        failed = rotation.split("if settled { return }", 1)[1]
        self.assertNotRegex(failed, r"\b(?:window|image|problem)\.")
        self.assertIn('throw RotationFailure(requested: wide ? "landscape left" : "portrait")', failed)
        for step in ("confirm", "open", "wide", "withdrawn", "unavailable", "recovered", "page-review", "page"):
            rotation = ", landscapeLeft: true" if step in ("wide", "withdrawn") else ""
            self.assertEqual(body.count('checkpoint("ios-turn-image-' + step + '", in: app' + rotation + ') {'), 1)
        self.assertIn('landscapeLeft ? try QuestionFrame.landscapeLeft(', source)
        helper = (ROOT / "ios/UITests/QuestionFrame.swift").read_text()
        self.assertIn('name == "ios-turn-image-confirm"', helper)

    def test_question_frames_require_a_fresh_owned_capture_for_each_unchanged_checkpoint(self):
        import json
        import time
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        source = script.read_text()
        plan = compile(source[:source.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "12345678-90AB-4CDE-8123-0123456789AB"
        case = "SessionRowActionTests/testCheckQuestionReceiptAfterLostDeliveryResponse"
        forum = "SessionRowActionTests/testForumOpensOnlyTheReferencedShareAndReturnsAfterWithdrawal"
        errors = ("", "owner", "device", "unexpected", "stale", "stale-receipt", "timeout", "empty", "missing", "assertion")
        checks = [((case,), failure) for failure in errors]
        checks += [((forum,), failure) for failure in errors]
        image = "SessionRowActionTests/testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage"
        checks += [((image,), failure) for failure in errors]
        recovery = "CompanionRecoveryTests"
        resumed = recovery + "/testAccessRetryThenSwitchMacAndChooseADifferentDestinationForTheDraft"
        checks += [((recovery,), failure) for failure in errors]
        alert_errors = ("wrong-bundle", "launch-timeout", "replaced", "lost-owner")
        checks += [((recovery,), failure) for failure in ("alert-first", *alert_errors)]
        checks += [((resumed,), ""), ((resumed,), "missing")]
        checks += [((case, forum), ""), ((forum, case), ""), ((case, forum), "interleave")]
        # The method failed after reopening. XCTest still runs the independent
        # forum case. Its images must survive while the missing receipt stays red.
        checks += [((case, forum), "ended"), ((case, forum), "ended-error")]
        draft = "PromptDraftRecoveryTests"
        meeting = draft + "/testInterruptedMeetingSaveOpensTheReviewedTranscriptAndPreservesPrompt"
        checks += [((test,), failure) for test in (draft, meeting) for failure in errors]
        schedule = "MissionScheduleTests"
        review = schedule + "/testReviewOnePausedIntervalAndCheckALostReceiptWithoutSendingAgain"
        checks += [((schedule,), failure) for failure in errors]
        checks += [((review,), ""), ((review,), "missing"), ((schedule, draft), ""), ((draft, schedule), ""),
                   ((draft, schedule), "interleave")]
        # An interrupted schedule left four outstanding frames and poisoned
        # an independent meeting replay. Keep both directions under test.
        for order in ((schedule, draft), (draft, schedule)):
            checks += [(order, "ended"), (order, "ended-error")]
        layout = "SessionRowActionTests/testReviewSessionTabsAfterAChangeAndKeepPersonalEdits"
        tabs = "IOSTabScreenTests"
        viewer = tabs + "/testSharedMacTabInPortraitAndLandscape"
        checks += [((test,), failure) for test in (layout, tabs) for failure in errors]
        checks += [((viewer,), ""), ((viewer,), "missing"), ((layout, tabs), ""), ((tabs, layout), ""),
                   ((layout, tabs), "interleave")]
        combined = (recovery, layout, image, tabs, case, forum)
        checks += [(combined, ""), ((draft,) + combined, "")]
        for cases, failure in checks:
            flags = ["-only-testing:VaporIOSUITests/" + name for name in sorted(cases)]
            command = ["xcodebuild", "-destination", "platform=iOS Simulator,id=" + phone, *flags, "test-without-building"]
            with self.subTest(cases=cases, failure=failure), tempfile.TemporaryDirectory() as folder:
                scope = {"__file__": str(script)}
                journey = "session-media" if image in cases else "session-details"
                if recovery in cases or resumed in cases:
                    journey = "host-access"
                if draft in cases or meeting in cases or schedule in cases or review in cases:
                    journey = "draft-recovery"
                if layout in cases:
                    # The combined local plan must still reject interleaved captures.
                    journey = "session-layout"
                    if tabs in cases:
                        journey = "ci" if draft in cases else "access"
                elif tabs in cases or viewer in cases:
                    journey = "session-actions"
                path = Path(folder, "runner.json")
                path.write_text(json.dumps({"ownedSimulator": "other" if failure == "owner" else phone,
                                            "previewBuild": "Debug", "runtimeVersion": "26.0"}))
                with patch("sys.argv", [str(script), phone, folder, journey]):
                    exec(plan, scope)
                expected = dict(scope["selected"])
                names = []
                for test in cases:
                    if test in (recovery, resumed):
                        frames = expected[recovery][:10]
                        self.assertEqual(frames[-1], "ios-model-selected")
                    elif test in (draft, meeting):
                        frames = [name for name in expected[draft] if name.startswith("ios-notes-")]
                        self.assertEqual(len(frames), 6)
                    elif test in (schedule, review):
                        frames = expected[schedule]
                        self.assertEqual(len(frames), 6)
                        self.assertEqual(frames[-2], "ios-interval-pending")
                    else:
                        frames = expected[tabs if test == viewer else test]
                    names.extend(frames)
                if failure == "interleave":
                    names[1] = expected[cases[1]][0]
                alert = "ios-alert-launch"
                if journey == "host-access" and recovery in cases:
                    names.insert(0 if failure == "alert-first" else len(names), alert)
                ended = failure in ("ended", "ended-error")
                if ended:
                    if case in cases:
                        names.remove("ios-question-received")
                    else:
                        del names[2:6]
                actions = []

                def run(args, *, timeout, **options):
                    nonlocal launch_folder
                    actions.append(args[0])
                    if args[0] == "xcrun":
                        if args[2] == "launch":
                            self.assertEqual(args, ["xcrun", "simctl", "launch", "--terminate-running-process",
                                                    phone, "town.vapor.ios"])
                            self.assertTrue(0 < timeout <= 60)
                            env = options["env"]
                            self.assertEqual(env["SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO"], "session-alert")
                            nonce = env["SIMCTL_CHILD_VAPOR_IOS_ALERT_LAUNCH"]
                            receipt = Path(launch_folder, nonce + ".accepted")
                            self.assertEqual(json.loads(receipt.read_bytes()), {"device": phone, "name": alert, "nonce": nonce})
                            if failure == "launch-timeout":
                                raise subprocess.TimeoutExpired(args, timeout)
                            if failure == "replaced":
                                receipt.write_text("other")
                            reply = "other.app: 45" if failure == "wrong-bundle" else "town.vapor.ios: 45"
                            return subprocess.CompletedProcess(args, 0, reply + "\n")
                        self.assertEqual(args[:-1], ["xcrun", "simctl", "io", phone, "screenshot"])
                        self.assertTrue(0 < timeout <= 120)
                        if failure == "timeout":
                            raise subprocess.TimeoutExpired(args, timeout)
                        Path(args[-1]).write_bytes(b"" if failure == "empty" else b"\x89PNG\r\n\x1a\nframe")
                        return subprocess.CompletedProcess(args, 0)
                    self.assertEqual(args, command)
                    self.assertTrue(0 < timeout <= 1200)
                    frames = Path(options["env"]["TEST_RUNNER_VAPOR_QUESTION_FRAMES"])
                    launch_folder = frames
                    self.assertEqual((frames / "alert-launch").is_file(), alert in names)
                    expected = journey == "draft-recovery" and (schedule in cases or review in cases)
                    self.assertEqual((frames / "schedule-switch").is_file(), expected)
                    self.assertEqual(frames.name, phone)
                    for i, name in enumerate(names):
                        if failure == "missing": break
                        nonce = f'12345678-90AB-4CDE-8123-{i:012X}'
                        response = frames / (nonce + (".activated" if name == alert else ".png"))
                        if name == alert and failure == "lost-owner":
                            path.write_text(json.dumps({"ownedSimulator": "other", "previewBuild": "Debug"}))
                        receipt = frames / (nonce + ".accepted")
                        if failure == "stale": response.write_bytes(b"\x89PNG\r\n\x1a\nold")
                        if failure == "stale-receipt": receipt.write_bytes(b"old")
                        if failure == "interleave" and cases[0] == case and i == 1:
                            (frames / "finished").write_text("ios-forum-image-copy")
                        if ended and (name == "ios-forum-image-copy" or (case not in cases and i == 2)):
                            (frames / "finished").write_text(names[0])
                        data = {"device": phone if failure != "device" else "booted",
                                "name": name if failure != "unexpected" else names[1], "nonce": nonce}
                        request = frames / "writing"
                        request.write_text(json.dumps(data))
                        request.rename(frames / "request")
                        # Allow the worker to be scheduled on a busy build host.
                        # The separate clock test enforces the actual capture deadlines.
                        limit = time.monotonic() + 12
                        while not (frames / "failed").exists() and not (response.exists() and failure != "stale"):
                            self.assertLess(time.monotonic(), limit, f"No worker response for {name}")
                            time.sleep(0.01)
                        if name == alert and failure in alert_errors:
                            self.assertTrue((frames / "failed").exists())
                            self.assertFalse(response.exists())
                            break
                        if failure == "stale-receipt":
                            self.assertEqual(receipt.read_bytes(), b"old")
                        elif failure in ("unexpected", "device", "stale") or (failure == "interleave" and i == 1):
                            self.assertFalse(receipt.exists())
                        else:
                            self.assertEqual(receipt.read_text(), json.dumps(data))
                        if failure in ("stale", "stale-receipt", "timeout", "empty", "device", "unexpected") or (
                                failure == "interleave" and i == 1):
                            break
                        expected_reply = receipt.read_bytes() if name == alert else b"\x89PNG\r\n\x1a\nframe"
                        self.assertEqual(response.read_bytes(), expected_reply)
                    return subprocess.CompletedProcess(args, 65 if failure in ("assertion", "ended-error") else 0, "", "")

                launch_folder = None
                with patch("subprocess.run", run):
                    result = scope["run_prebuilt"](command, Path(folder, "result"), phone)
                if failure in ("assertion", "ended-error"):
                    self.assertEqual(result.returncode, 65)
                else:
                    self.assertEqual(result.returncode == 0, not failure or failure == "alert-first")
                calls = 0 if failure in ("owner", "device", "unexpected", "stale", "stale-receipt", "missing") else (
                    1 if failure in ("timeout", "empty", "interleave") else len(names) - (failure == "lost-owner"))
                self.assertEqual(actions, ([] if failure == "owner" else ["xcodebuild"]) + ["xcrun"] * calls)

    def test_phone_reply_checkpoints_are_served_with_or_without_the_tab_viewer(self):
        import json
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        plan = compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "12345678-90AB-4CDE-8123-0123456789AB"
        prefix = "-only-testing:VaporIOSUITests/"
        reply = prefix + "SessionRowActionTests/testReviewAPracticeReplyAndKeepTheDraftOnReturn"
        keep = prefix + "SessionRowActionTests/testKeepRunningSessionAndReviewANewPromptAfterRefusal"
        names = ("ios-reply-preview", "ios-reply-edit")
        with tempfile.TemporaryDirectory() as folder:
            for runtime in ("18.5", "26.0"):
                Path(folder, "runner.json").write_text(json.dumps({"runtimeVersion": runtime}))
                scope = {"__file__": str(script)}
                with patch("sys.argv", [str(script), phone, folder, "session-actions"]):
                    exec(plan, scope)
                groups = scope["capture_groups"]
                self.assertEqual(groups([reply]), [names])
                combined = groups(scope["suites"])
                self.assertEqual(combined.count(names), 1)
                self.assertEqual(len(combined), 2 if runtime == "26.0" else 1)
                self.assertNotIn(names, groups([case for case in scope["suites"] if case != reply]))
            with patch("sys.argv", [str(script), phone, folder, "composer-history"]):
                exec(plan, scope)
            self.assertEqual(scope["capture_groups"]([keep]), [
                ("ios-session-keep", "ios-session-kept", "ios-session-declined",
                 "ios-session-prompt", "ios-session-queued")])

    def test_methods_without_meeting_or_schedule_screens_do_not_request_frames(self):
        import time
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        plan = compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "12345678-90AB-4CDE-8123-0123456789AB"
        with tempfile.TemporaryDirectory() as folder:
            scope = {"__file__": str(script)}
            with patch("sys.argv", [str(script), phone, folder, "draft-recovery"]):
                exec(plan, scope)
            for case in ("PromptDraftRecoveryTests/testEditingUndoRedoRefusedSendAndOrdinaryRelaunch",
                         "MissionScheduleTests/testSwitchAppsOnlyWhenHomeLeavesThePreviewInFront"):
                command = ["xcodebuild", "-only-testing:VaporIOSUITests/" + case, "test-without-building"]
                with self.subTest(case=case), patch("subprocess.run") as runner:
                    result = scope["run_xctest"](command, phone, time.monotonic() + 10, timeout=10)
                    self.assertIs(result, runner.return_value)
                    runner.assert_called_once_with(command, timeout=10)

    def test_each_held_image_respects_its_request_capture_cap_and_shared_deadline(self):
        import json
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        plan = compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "12345678-90AB-4CDE-8123-0123456789AB"
        png = b"\x89PNG\r\n\x1a\n"
        # A slow fourth frame followed the two quick captures on host-access.
        cases = [((54, 29.7), 150, 2, ""), ((121, 0), 150, 0, ""), ((54, 0), 46, 0, ""),
                 ((54, 46), 150, 2, ""), ((54, 91), 150, 2, ""), ((54, 30), 80, 1, ""),
                 ((5.7, 101), 150, 2, ""), ((5.7, 121), 150, 1, ""), ((5.7, 101), 100, 1, ""),
                 ((47.8, 9.4, 0.8, 64), 150, 4, ""), ((47.8, 9.4, 0.8, 91), 150, 4, ""),
                 ((47.8, 9.4, 0.8, 93), 150, 3, "")]
        for fault in ("new", "replaced", "missing", "stale-image", "stop"):
            cases.append(((47.8, 9.4, 0.8, 64), 150, 3, fault))
        cases.extend([((3,), 6, 1, "logging"), ((1,), 2, 0, "logging"), ((1,), 6, 0, "cancel")])
        for times, remaining, count, fault in cases:
            with self.subTest(times=times, fault=fault, remaining=remaining), tempfile.TemporaryDirectory() as folder:
                frames = Path(folder)
                scope = {"__file__": str(script)}
                with patch("sys.argv", [str(script), phone, folder, "host-access"]):
                    exec(plan, scope)
                names = scope["ACCESS_RECOVERY_FRAMES"][:len(times)]
                if len(times) == 4:
                    self.assertEqual(names[-1], "ios-connected-macs")
                limits, saved = [], []
                stop = threading.Event()
                now = 0

                def request(index):
                    item = {"device": phone, "name": names[index], "nonce": phone[:-1] + str(index)}
                    (frames / "request").write_text(json.dumps(item))

                def next_request(_):
                    self.assertEqual(len(saved), len(limits))
                    request(len(saved))
                    return False

                def announce(message, **options):
                    nonlocal now
                    if message.startswith("Capturing "):
                        if fault == "logging":
                            now += 2
                        elif fault == "cancel":
                            stop.set()

                scope["print"] = announce

                def capture(args, *, check, timeout):
                    nonlocal now
                    self.assertEqual(args[:-1], ["xcrun", "simctl", "io", phone, "screenshot"])
                    self.assertTrue(check)
                    self.assertEqual(timeout, min(remaining - now, 120))
                    index = len(limits)
                    nonce = phone[:-1] + str(index)
                    receipt = frames / (nonce + ".accepted")
                    self.assertFalse((frames / "request").exists())
                    self.assertEqual(json.loads(receipt.read_bytes()),
                                     {"device": phone, "name": names[index], "nonce": nonce})
                    limits.append(timeout)
                    now += times[index]
                    Path(args[-1]).write_bytes(png + bytes([index]))
                    if index != len(times) - 1:
                        return
                    if fault == "new":
                        request(0)
                    elif fault == "replaced":
                        receipt.write_bytes(b"other")
                    elif fault == "missing":
                        receipt.unlink()
                    elif fault == "stale-image":
                        (frames / (nonce + ".png")).write_bytes(png + b"stale")
                    elif fault == "stop":
                        stop.set()

                request(0)
                with patch("time.monotonic", lambda: now), patch("subprocess.run", capture), patch.object(
                        stop, "wait", next_request):
                    scope["capture_checkpoints"](frames, phone, (names,), stop, remaining, saved)
                skipped = fault == "cancel" or (fault == "logging" and remaining <= 2)
                self.assertEqual(len(limits), 0 if skipped else min(count + 1, len(times)))
                self.assertEqual(saved, list(names[:count]))
                self.assertEqual((frames / "failed").exists(), count < len(names))
                for index in range(len(names)):
                    reply = frames / (phone[:-1] + str(index) + ".png")
                    if index < count:
                        self.assertEqual(reply.read_bytes(), png + bytes([index]))
                    elif fault == "stale-image":
                        self.assertEqual(reply.read_bytes(), png + b"stale")
                    else:
                        self.assertFalse(reply.exists())

    def test_interval_switch_needs_the_return_checkpoint_and_preserves_every_screen(self):
        import json
        import threading
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        source = script.read_text()
        plan = compile(source[:source.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "12345678-90AB-4CDE-8123-0123456789AB"
        action = "ios-interval-background"
        names = ("ios-interval-draft", "ios-interval-return", "ios-interval-resume")
        denied = ("unconfirmed", "denied-ended", "denied-late", "denied-replaced", "denied-pid", "denied-cancel")
        for fault in (*denied, "stale-denial", "none", "home", "early", "duplicate", "timeout", "stale",
                      "ended", "wrong-device", "no-permit", "wrong-pid", "overrun", "late", "cancel",
                      "replaced", "extra", "next", "replaced-reply"):
            with self.subTest(fault=fault), tempfile.TemporaryDirectory() as folder:
                frames = Path(folder)
                scope = {"__file__": str(script)}
                with patch("sys.argv", [str(script), phone, folder, "draft-recovery"]):
                    exec(plan, scope)
                (frames / "runner.json").write_text(json.dumps({"ownedSimulator": phone, "previewBuild": "Debug"}))
                stop = threading.Event()
                now = 100
                calls, saved = [], []
                steps = list(names)
                if fault != "home":
                    steps.insert(1 if fault == "early" else 2, action)
                if fault == "duplicate":
                    steps.insert(3, action)
                groups = [names]
                if fault == "denied-ended":
                    # Home failed as well. Keep the missing schedule frame
                    # missing, but let the independent meeting test run.
                    groups.append(("ios-notes-recovered",))
                    steps[-1] = "ios-notes-recovered"
                receipt = frames / (phone[:-1] + "2.activated")
                withheld = receipt.with_suffix(".unconfirmed")
                if fault != "no-permit":
                    (frames / "schedule-switch").touch()

                def next_frame(_):
                    if not steps:
                        return True
                    name = steps.pop(0)
                    index = 3 if name == action and calls else len(saved)
                    item = {"device": "other" if name == action and fault == "wrong-device" else phone,
                            "name": name, "nonce": phone[:-1] + str(index + (1 if calls and name != action else 0))}
                    if name == action and fault == "extra":
                        item["app"] = "example"
                    if name == action and fault == "stale":
                        receipt.touch()
                    if name == action and fault == "stale-denial":
                        withheld.touch()
                    if (name == action and fault == "ended") or name == "ios-notes-recovered":
                        (frames / "finished").write_text(names[0])
                    (frames / "request").write_text(json.dumps(item))
                    return False

                def booted(device, timeout):
                    nonlocal now
                    self.assertEqual(device, phone)
                    self.assertEqual(timeout, 30)
                    now += 31 if fault == "late" else 5
                    if fault == "replaced":
                        receipt.with_suffix(".accepted").write_bytes(b"changed")
                    if fault == "next":
                        (frames / "request").write_bytes(b"{}")
                    if fault == "cancel":
                        stop.set()
                    return True

                def perform(args, *, check, timeout, **opts):
                    nonlocal now
                    self.assertTrue(check)
                    if args[2] == "io":
                        self.assertEqual(args[3:5], [phone, "screenshot"])
                        Path(args[-1]).write_bytes(b"\x89PNG\r\n\x1a\n")
                        return
                    self.assertEqual(args, ["xcrun", "simctl", "launch", phone, "com.apple.Preferences"])
                    self.assertEqual(saved, list(names[:2]))
                    self.assertEqual(timeout, 25)
                    calls.append(args)
                    if fault == "timeout":
                        raise subprocess.TimeoutExpired(args, timeout)
                    if fault in denied:
                        if fault == "denied-late":
                            now += 26
                        if fault == "denied-replaced":
                            receipt.with_suffix(".accepted").write_bytes(b"changed")
                        if fault == "denied-cancel":
                            stop.set()
                        output = "com.apple.Preferences: 123" if fault == "denied-pid" else ""
                        raise subprocess.CalledProcessError(3, args, output=output)
                    if fault == "replaced-reply":
                        receipt.with_suffix(".accepted").write_bytes(b"changed")
                    if fault == "overrun":
                        now += 26
                    return subprocess.CompletedProcess(args, 0, stdout="com.apple.Preferences: " +
                                                       ("0" if fault == "wrong-pid" else "123"))

                scope.update(booted=booted, print=lambda *a, **kw: None)
                with patch("time.monotonic", lambda: now), patch.object(stop, "wait", next_frame), \
                        patch("subprocess.run", perform):
                    scope["capture_checkpoints"](frames, phone, groups, stop, 130, saved)
                ok = fault in ("none", "home", "unconfirmed", "denied-ended")
                launched = fault in (*denied, "none", "timeout", "duplicate", "wrong-pid", "overrun", "replaced-reply")
                self.assertEqual(len(calls), int(launched))
                self.assertEqual((frames / "failed").exists(), not ok)
                if fault == "denied-ended":
                    self.assertEqual(saved, [*names[:2], "ios-notes-recovered"])
                else:
                    self.assertEqual(saved, list(names) if ok else list(names[:1 if fault == "early" else 2]))
                if fault != "stale":
                    self.assertEqual(receipt.exists(), fault in ("none", "duplicate"))
                if fault == "none":
                    self.assertEqual(receipt.read_bytes(), receipt.with_suffix(".accepted").read_bytes())
                if fault != "stale-denial":
                    self.assertEqual(withheld.exists(), fault in ("unconfirmed", "denied-ended"))
                if fault in ("unconfirmed", "denied-ended"):
                    self.assertEqual(withheld.read_bytes(), receipt.with_suffix(".accepted").read_bytes())

    def test_only_the_owned_schedule_simulator_can_switch_away_from_a_live_preview(self):
        import json
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        source = script.read_text()
        home = (ROOT / "ios/UITests/HomePress.swift").read_text()
        self.assertNotIn("settings.activate()", home)
        self.assertIn('QuestionFrame.request("ios-interval-background")', home)
        self.assertIn("app.wait(for: .runningBackground, timeout: 6)", home)
        self.assertNotIn("switch_schedule_preview", source[source.index("with tempfile.TemporaryDirectory()"):])
        plan = compile(source[:source.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "12345678-90AB-4CDE-8123-0123456789AB"
        for case in ("draft-recovery", "ci", "share-text", "host-access", "wrong-device", "release",
                     "not-booted", "alias", "timeout", "wrong-app", "bad-pid", "error"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                device = "booted" if case == "alias" else phone
                output = Path(folder)
                scope = {"__file__": str(script)}
                with patch("sys.argv", [str(script), device, folder, "draft-recovery"]):
                    exec(plan, scope)
                (output / "runner.json").write_text(json.dumps({
                    "ownedSimulator": "other" if case == "wrong-device" else device,
                    "previewBuild": "Release" if case == "release" else "Debug",
                }))
                name = case if case in ("ci", "share-text", "host-access") else "draft-recovery"
                def prepare():
                    scope["switch_schedule_preview"](device, output, name, 90, lambda: True)
                with patch.dict(scope, {"booted": lambda d, timeout: d == phone and case != "not-booted"}), \
                        patch("time.monotonic", return_value=0), \
                        patch("subprocess.run") as launch:
                    launch.return_value.stdout = {"bad-pid": "com.apple.Preferences: 0",
                                                  "wrong-app": "example: 2"}.get(case, "com.apple.Preferences: 239\n")
                    if case == "timeout":
                        launch.side_effect = subprocess.TimeoutExpired("simctl", 90)
                    if case == "error":
                        launch.side_effect = subprocess.CalledProcessError(1, "simctl")
                    if case in ("alias", "wrong-device", "release", "not-booted", "wrong-app", "bad-pid",
                                "ci", "share-text", "host-access"):
                        with self.assertRaises(ValueError):
                            prepare()
                    elif case in ("error", "timeout"):
                        with self.assertRaises(subprocess.SubprocessError):
                            prepare()
                    else:
                        prepare()
                    if case in ("draft-recovery", "timeout", "error", "wrong-app", "bad-pid"):
                        launch.assert_called_once_with(
                            ["xcrun", "simctl", "launch", phone, "com.apple.Preferences"],
                            capture_output=True, text=True, timeout=90, check=True)
                    else:
                        launch.assert_not_called()

    def test_schedule_switch_repeats_only_the_timed_out_inventory_within_one_deadline(self):
        import json
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        source = script.read_text()
        plan = compile(source[:source.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "12345678-90AB-4CDE-8123-0123456789AB"
        for case in ("ready", "again", "expired", "cancelled", "changed-owner", "not-booted", "error"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                output = Path(folder)
                record = output / "runner.json"
                record.write_text(json.dumps({"ownedSimulator": phone, "previewBuild": "Debug"}))
                scope = {"__file__": str(script)}
                with patch("sys.argv", [str(script), phone, folder, "draft-recovery"]):
                    exec(plan, scope)
                now = 0
                probes = []

                def inventory(device, timeout):
                    nonlocal now
                    self.assertEqual(device, phone)
                    probes.append(timeout)
                    if case == "error":
                        raise subprocess.CalledProcessError(1, "simctl")
                    if len(probes) == 1:
                        now = 90 if case == "expired" else 49
                        if case == "changed-owner":
                            record.write_text("{}")
                        raise subprocess.TimeoutExpired("simctl", timeout)
                    if case == "again":
                        raise subprocess.TimeoutExpired("simctl", timeout)
                    now += 5
                    return case != "not-booted"

                scope.update(booted=inventory, print=lambda *a, **kw: None)
                with patch("time.monotonic", lambda: now), patch("subprocess.run") as launch:
                    launch.return_value.stdout = "com.apple.Preferences: 239"
                    args = (phone, output, "draft-recovery", 90, lambda: not probes or case != "cancelled")
                    if case == "ready":
                        scope["switch_schedule_preview"](*args)
                        launch.assert_called_once_with(
                            ["xcrun", "simctl", "launch", phone, "com.apple.Preferences"],
                            capture_output=True, text=True, timeout=36, check=True)
                    else:
                        with self.assertRaises((subprocess.SubprocessError, ValueError, TimeoutError)):
                            scope["switch_schedule_preview"](*args)
                        launch.assert_not_called()
                    self.assertEqual(probes, [45, 41] if case in ("ready", "again", "not-booted") else [45])

    def test_first_launch_proves_offline_readiness_before_xctest_without_retrying(self):
        import json
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        plan = compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        for case in ("ready", "cold", "slow-setup", "slow-lookup", "lookup-hang", "cold-launch",
                     "slow-install", "install-hang", "install-exhausted", "launch-timeout", "exhausted",
                     "combined", "wrong-device", "stale", "late", "crash", "wrong-screen", "signed-in",
                     "network", "keychain", "push", "failed", "removal-error", "removal-timeout",
                     "cleanup-complete", "cleanup-link", "cleanup-timeout", "cleanup-stopped",
                     "cleanup-empty", "cleanup-present", "cleanup-alias", "cleanup-malformed", "cleanup-expired",
                     "explicit-error", "timeout-ready", "timeout-early", "timeout-late", "timeout-network",
                     "timeout-missing-pid", "timeout-unbooted", "timeout-device", "timeout-container",
                     "timeout-exited", "timeout-other-app", "timeout-replaced", "timeout-terminate",
                     "timeout-budget", "timeout-uninstall"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                output = Path(folder)
                scope = {"__file__": str(script)}
                with patch("sys.argv", [str(script), "phone", folder, "share"]):
                    exec(plan, scope)
                runner = output / "runner.json"
                runner.write_text(json.dumps({"ownedSimulator": "other" if case == "wrong-device" else "phone",
                                              "previewBuild": "Debug"}))
                checking = case.startswith("cleanup-")
                home = output / "app" if checking else output
                checkpoint = home / "Documents/preview-checkpoint.json"
                checkpoint.parent.mkdir(parents=True)
                if case in ("stale", "combined"):
                    checkpoint.write_text("{}")
                actions = []
                elapsed = 0
                timed_out = case.startswith("timeout-")
                now = 1_800_000_000_000_000_000
                # Simulate a cold install or container lookup without spending wall time.
                durations = {"cold": (32, 78, 2), "slow-setup": (108, 108, 23), "slow-lookup": (30, 150, 59),
                             "slow-install": (175, 42, 22), "install-exhausted": (240, 0, 0),
                             "exhausted": (119, 119, 3), "cold-launch": (25, 12, 155),
                             "launch-timeout": (25, 12, 204)}
                install, lookup, launch_time = (25, 12, 203) if timed_out else durations.get(case, (0, 0, 2))

                def wait(seconds):
                    nonlocal elapsed
                    elapsed += seconds

                def run(args, **options):
                    nonlocal elapsed
                    self.assertTrue(options["check"])
                    self.assertGreater(options["timeout"], 0)
                    if checking and "uninstall" in actions:
                        self.assertLessEqual(options["timeout"], 152 - elapsed)
                        if args[:3] == ["xcrun", "simctl", "list"]:
                            self.assertEqual(args[3:], ["devices", "-j"])
                            actions.append("list")
                            elapsed += 2
                            row = {"udid": "phone", "state": "Booted", "isAvailable": case != "cleanup-stopped"}
                            return subprocess.CompletedProcess(args, 0, stdout=json.dumps({"devices": {"iOS": [row]}}))
                        if args[:3] == ["xcrun", "simctl", "listapps"]:
                            self.assertEqual(args[3:], ["phone"])
                            actions.append("listapps")
                            if case == "cleanup-timeout":
                                raise subprocess.TimeoutExpired(args, options["timeout"])
                            elapsed += 5
                            return subprocess.CompletedProcess(args, 0, stdout=b"inventory")
                        self.assertEqual(args, ["/usr/bin/plutil", "-convert", "json", "-o", "-", "-"])
                        self.assertEqual(options["input"], b"inventory")
                        actions.append("plutil")
                        settings = "com.apple.Preferences"
                        target = "town.vapor.ios"
                        rows = {settings: {"CFBundleIdentifier": settings}}
                        if case == "cleanup-empty":
                            rows.clear()
                        if case in ("cleanup-present", "cleanup-alias"):
                            rows[target if case == "cleanup-present" else "other"] = {"CFBundleIdentifier": target}
                        if case == "cleanup-malformed":
                            rows[settings] = None
                        if case == "cleanup-expired":
                            elapsed += 24
                        return subprocess.CompletedProcess(args, 0, stdout=json.dumps(rows).encode())
                    if timed_out and "launch" in actions:
                        self.assertLessEqual(options["timeout"], 360 - elapsed)
                        if args[0] == "/bin/ps":
                            self.assertEqual(args, ["/bin/ps", "-ww", "-p", "123", "-o", "comm="])
                            self.assertLessEqual(options["timeout"], 5)
                            actions.append("ps")
                            if case == "timeout-exited":
                                raise subprocess.CalledProcessError(1, args)
                            if case == "timeout-replaced":
                                checkpoint.write_text("{}")
                            name = "Other" if case == "timeout-other-app" else "Vapor"
                            return subprocess.CompletedProcess(args, 0, stdout=f"{folder}/Vapor.app/{name}\n")
                        if args[2] == "list":
                            self.assertEqual(args, ["xcrun", "simctl", "list", "devices", "-j"])
                            self.assertLessEqual(options["timeout"], 45)
                            actions.append("list")
                            elapsed += 30
                            row = {"udid": "other" if case == "timeout-device" else "phone",
                                   "state": "Shutdown" if case == "timeout-unbooted" else "Booted",
                                   "isAvailable": True}
                            data = json.dumps({"devices": {"ios": [row]}})
                            return subprocess.CompletedProcess(args, 0, stdout=data)
                        self.assertEqual(args[:2], ["xcrun", "simctl"])
                        self.assertEqual(args[3:5], ["phone", "town.vapor.ios"])
                        if args[2] == "get_app_container":
                            actions.append(args[5])
                            elapsed += 5
                            data = folder + ("/changed" if case == "timeout-container" else "")
                            value = f"{folder}/Vapor.app" if args[5] == "app" else data
                            return subprocess.CompletedProcess(args, 0, stdout=value)
                        if args[2] == "terminate":
                            actions.append("terminate")
                            if case == "timeout-terminate":
                                raise subprocess.CalledProcessError(1, args)
                            elapsed += options["timeout"] if case == "timeout-budget" else 1
                            return subprocess.CompletedProcess(args, 0)
                    self.assertEqual(args[:2], ["xcrun", "simctl"])
                    self.assertEqual(args[3], "phone")
                    if args[2] not in ("install", "launch", "get_app_container"):
                        self.assertLessEqual(options["timeout"], 120)
                    if args[2] != "uninstall":
                        self.assertLessEqual(options["timeout"], 240 - elapsed)
                    if (case, args[2]) in (("lookup-hang", "get_app_container"), ("install-hang", "install")):
                        actions.append(args[2])
                        elapsed += options["timeout"]
                        raise subprocess.TimeoutExpired(args, options["timeout"])
                    if args[2] in ("install", "get_app_container"):
                        duration = install if args[2] == "install" else lookup
                        self.assertGreaterEqual(options["timeout"], duration)
                        elapsed += duration
                    actions.append(args[2])
                    if args[2] == "uninstall":
                        self.assertEqual(args[4:], ["town.vapor.ios"])
                        if case in ("removal-error", "timeout-uninstall"):
                            raise subprocess.CalledProcessError(1, args)
                        if checking:
                            elapsed += options["timeout"]
                            home.rename(output / "removed")
                            if case == "cleanup-link":
                                home.symlink_to(output / "missing")
                        if checking or case == "removal-timeout":
                            raise subprocess.TimeoutExpired(args, options["timeout"])
                    if args[2] == "launch":
                        if case == "launch-timeout":
                            self.assertEqual(options["timeout"], 203)
                            raise subprocess.TimeoutExpired(args, options["timeout"])
                        if case != "exhausted":
                            self.assertGreaterEqual(options["timeout"], launch_time)
                        elapsed += launch_time
                        self.assertEqual(options["env"]["SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO"], "onboarding")
                        if case == "crash":
                            raise subprocess.CalledProcessError(1, args)
                        if case != "late":
                            checkpoint.write_text(json.dumps({
                                "scenario": "tasks" if case == "wrong-screen" else "onboarding",
                                "passed": case != "failed", "signedIn": case == "signed-in",
                                "networkAttempts": int(case in ("network", "timeout-network")),
                                "processIdentifier": None if case == "timeout-missing-pid" else 123,
                                "keychainLoaded": case == "keychain",
                                "pushRegistrationRequested": case == "push",
                            }))
                            if case == "explicit-error":
                                raise subprocess.CalledProcessError(1, args)
                            if timed_out:
                                offset = {"timeout-early": -1, "timeout-late": launch_time + 1}.get(case, 10)
                                stamp = now + offset * 1_000_000_000
                                os.utime(checkpoint, ns=(stamp, stamp))
                                raise subprocess.TimeoutExpired(args, options["timeout"])
                    return subprocess.CompletedProcess(args, 0, stdout=str(home))

                with patch("subprocess.run", run), patch("builtins.print") as log, patch("time.time_ns", return_value=now), \
                        patch("time.sleep", side_effect=wait), \
                        patch("time.monotonic", side_effect=lambda: elapsed):
                    launch = scope["confirm_first_launch"]
                    if case == "combined":
                        launch("phone", output, "Vapor.app", "ci")
                        self.assertEqual(actions, [])
                        self.assertTrue(checkpoint.exists())
                    elif case in ("ready", "cold", "slow-setup", "slow-lookup", "cold-launch", "slow-install"):
                        launch("phone", output, "Vapor.app", "host-access")
                        self.assertEqual(actions, ["install", "get_app_container", "launch", "uninstall"])
                        self.assertEqual(json.loads(runner.read_text())["firstLaunchSeconds"], launch_time)
                    elif case in ("timeout-ready", "timeout-uninstall"):
                        if case == "timeout-ready":
                            launch("phone", output, "Vapor.app", "host-access")
                            self.assertIs(json.loads(runner.read_text())["firstLaunchAcknowledgementTimedOut"], True)
                            self.assertIn("::warning::", str(log.call_args_list))
                        else:
                            with self.assertRaises(subprocess.CalledProcessError):
                                launch("phone", output, "Vapor.app", "host-access")
                            self.assertNotIn("firstLaunchSeconds", json.loads(runner.read_text()))
                        self.assertEqual(actions, ["install", "get_app_container", "launch", "list",
                                                   "data", "app", "ps", "terminate", "uninstall"])
                    elif checking:
                        if case == "cleanup-complete":
                            launch("phone", output, "Vapor.app", "host-access")
                            self.assertIs(json.loads(runner.read_text())["firstUninstallAcknowledgementTimedOut"], True)
                            self.assertIn("::warning::", str(log.call_args_list))
                        else:
                            with self.assertRaises(subprocess.TimeoutExpired):
                                launch("phone", output, "Vapor.app", "host-access")
                            self.assertNotIn("firstLaunchSeconds", json.loads(runner.read_text()))
                        verification = ["list", "listapps", "plutil"]
                        count = {"cleanup-link": 0, "cleanup-stopped": 1, "cleanup-timeout": 2}.get(case, 3)
                        self.assertEqual(actions, ["install", "get_app_container", "launch", "uninstall", *verification[:count]])
                    elif case in ("removal-error", "removal-timeout"):
                        failure = subprocess.TimeoutExpired if case == "removal-timeout" else subprocess.CalledProcessError
                        with self.assertRaises(failure):
                            launch("phone", output, "Vapor.app", "composer-history")
                        self.assertEqual(actions, ["install", "get_app_container", "launch", "uninstall"])
                        self.assertNotIn("firstLaunchSeconds", json.loads(runner.read_text()))
                    else:
                        failure = {name: subprocess.CalledProcessError for name in
                                   ("crash", "explicit-error", "timeout-exited", "timeout-terminate")}
                        failure["launch-timeout"] = failure["lookup-hang"] = failure["install-hang"] = subprocess.TimeoutExpired
                        with self.assertRaises(failure.get(case, SystemExit)):
                            launch("phone", output, "Vapor.app", "host-access")
                        if case == "late":
                            self.assertLessEqual(elapsed - launch_time, 120)
                        self.assertNotIn("uninstall", actions)
                        if case not in ("timeout-terminate", "timeout-budget"):
                            self.assertNotIn("terminate", actions)
                        no_launch = ("wrong-device", "stale", "lookup-hang", "install-hang", "install-exhausted")
                        self.assertEqual(actions.count("launch"), int(case not in no_launch))
                        if case in ("install-hang", "install-exhausted"):
                            self.assertEqual((actions, elapsed), (["install"], 240))
                        if case == "wrong-device":
                            self.assertEqual(actions, [])
                        if case == "lookup-hang":
                            self.assertEqual((actions, elapsed), (["install", "get_app_container"], 240))
                        self.assertNotIn("firstLaunchSeconds", json.loads(runner.read_text()))

    def test_xctest_timing_uses_the_existing_clock_and_never_retries_an_action(self):
        import io
        from contextlib import redirect_stdout
        from unittest.mock import Mock, patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        scope = {"__file__": str(script)}
        with tempfile.TemporaryDirectory() as folder, patch("sys.argv", [str(script), "phone", folder, "share"]):
            exec(compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec"), scope)
        log = """    t =     1.32s     Launch town.vapor.ios
    t =    72.35s App event loop idle notification not received, will attempt to continue.
    t =    73.37s Find the Window (First Match)
    t =   104.40s Find the Window (First Match) (retry 1)
    t =   135.43s Find the Window (First Match) (retry 2)
    t =   153.35s Find the "private title" Button
    t =   154.95s Added attachment named 'private draft'
    t =     1.00s Launch town.vapor.ios
    t =     4.00s Find the Window (First Match)
    t =    19.73s Synthesize event
    t =    80.09s App event loop idle notification not received, will attempt to continue.
    t =    80.12s Checking existence of `Window (First Match)`
    t =   111.24s Checking existence of `Window (First Match)` (retry 1)
    t =   144.79s Checking existence of `Window (First Match)` (retry 2)
    t =   151.23s Find the Window (First Match)
"""
        timing = scope["xctest_timing"]
        self.assertEqual(timing(log), (
            "XCTest timing: first queries 2/2, longest from launch 72.05s. Missing idle signals before/after input 1/1. "
            "Window lookups retried twice 2, next events 2, longest span 79.98s. Longest gap before attachment 1.60s. "
            "First taps or presses after an attachment 0, longest to synthesis 0.00s."))
        self.assertEqual(timing("t = nans\nt = 99999999999.00s Launch town.vapor.ios"), "")
        self.assertIn("retried twice 0", timing(log.replace("(retry 1)", "(retry 3)")))
        self.assertIn("next events 0", timing(log.split("153.35s")[0]))
        self.assertIn("retried twice 0", timing(log.replace("Window (First Match)", "Keyboard (First Match)")))
        capture = "t = 160.00s Added attachment named 'private answer'\n"
        tap = "t = 170.00s Tap Window\nt = 170.39s Synthesize event\n"
        press = ('t = 172.00s Added attachment named \'private draft\'\n'
                 't = 172.14s Find the "private title" Button\n'
                 't = 172.41s Press "private title" Button for 0.1 seconds\nt = 187.66s Synthesize event\n')
        again = "t = 190.00s Tap Window\nt = 240.00s Synthesize event\n"
        result = timing(log + capture + tap + press + again)
        self.assertIn("after an attachment 2, longest to synthesis 15.25s.", result)
        self.assertNotIn("private", result)
        for interruption in ("Start Test new", "Tear Down", "Launch town.vapor.ios", "Activate other.app",
                             "Open other.app", "Terminate town.vapor.ios", "Setting device orientation to Portrait",
                             "Swipe up", "Type text", "Synthesize event", "Tap Window"):
            with self.subTest(interruption=interruption):
                self.assertIn("after an attachment 0,", timing(log + capture + f"t = 161.00s {interruption}\n" + tap))
        self.assertIn("after an attachment 0,", timing(log + capture + "t = 0.00s Find the Window\n" + tap))
        self.assertIn("after an attachment 0,", timing(log + capture + "t = 161.00s Tap Window\n"))

        for code in (0, 65):
            result = subprocess.CompletedProcess([], code, stdout=log, stderr="")
            printed = io.StringIO()
            run = Mock(return_value=result)
            with patch.dict(scope, run_xctest=run), redirect_stdout(printed):
                actual = scope["run_prebuilt"]([], Path(folder, "result"), "phone")
            run.assert_called_once()
            self.assertIs(actual, result)
            self.assertEqual(printed.getvalue(), log + timing(log) + "\n")

    def test_prebuilt_destination_retries_only_a_missing_booted_phone_once(self):
        from unittest.mock import patch
        import json
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        plan = compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "B9F9D65E-B852-47C9-9C0D-14DCFA35C848"
        error = f"xcodebuild: error: Unable to find a device matching the provided destination specifier:\n\t{{ id:{phone} }}\n"
        for code, diagnostic, booted, second in [
            (70, error, phone, 0),
            (70, error.replace("id:", "platform:iOS Simulator, id:"), phone, 0),
            (70, error.replace("id:", "platform:iOS Simulator, id:"), "slow", 0),
            (70, error, "timeout", None),
            (70, error, "unavailable", None),
            (70, error, "invalid-availability", None),
            (70, error, "shutdown", None),
            (70, error, "malformed", None),
            (70, error, phone, 70),
            (70, error, phone, 65),
            (70, error, "different-device", None),
            (70, error.replace(phone, "other") + "Available destinations:\n{ id:" + phone + " }", phone, None),
            (70, "missing toolchain", phone, None),
            (65, error, phone, None),
            (0, "", phone, None),
        ]:
            with self.subTest(code=code, diagnostic=diagnostic, booted=booted, second=second), \
                    tempfile.TemporaryDirectory() as folder:
                scope = {"__file__": str(script)}
                with patch("sys.argv", [str(script), phone, folder, "share"]):
                    exec(plan, scope)
                result = Path(folder) / "share.xcresult"
                cmd = ["xcodebuild", "-destination", "platform=iOS Simulator,id=" + phone,
                       "-resultBundlePath", str(result), "-only-testing:VaporIOSUITests/PromptShareTests",
                       "test-without-building"]
                calls = []

                def run(args, **options):
                    if args[0] == "xcrun":
                        self.assertEqual(args[1:], ["simctl", "list", "devices", "-j"])
                        self.assertGreater(options["timeout"], 0)
                        self.assertLessEqual(options["timeout"], 45)
                        if booted == "timeout" or (booted == "slow" and options["timeout"] < 25):
                            raise subprocess.TimeoutExpired(args, options["timeout"])
                        row = {"udid": "other" if booted == "different-device" else phone,
                               "state": "Shutdown" if booted == "shutdown" else "Booted",
                               "isAvailable": "false" if booted == "invalid-availability" else booted != "unavailable"}
                        data = {} if booted == "malformed" else {"devices": {"ios": [row]}}
                        return subprocess.CompletedProcess(args, 0, stdout=json.dumps(data))
                    calls.append(args)
                    self.assertEqual(args, cmd)
                    result.mkdir()
                    return subprocess.CompletedProcess(args, code if len(calls) == 1 else second, stderr=diagnostic)

                with patch("subprocess.run", side_effect=run), patch("sys.stderr"), patch("sys.stdout") as output:
                    status = scope["run_prebuilt"](cmd, result, phone)
                self.assertEqual(status.returncode, code if second is None else second)
                self.assertEqual(len(calls), 1 if second is None else 2)
                self.assertTrue(result.is_dir())
                if booted in ("timeout", "unavailable", "invalid-availability", "shutdown", "malformed", "different-device"):
                    self.assertIn("Skipping destination recovery", str(output.write.call_args_list))

    def test_pure_activity_row_check_does_not_consume_the_first_app_launch(self):
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        scope = {"__file__": str(script)}
        with tempfile.TemporaryDirectory() as folder, patch("sys.argv", [str(script), "phone", folder, "share"]), \
                patch.dict(os.environ, {"VAPOR_IOS_PREBUILT": "1"}):
            exec(compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec"), scope)
        cmd = scope["suites"]
        pure = "testOnlyAnUnchangedActivityRowGetsOneMoreSelection"
        link = "testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce"
        error = ("Failed to launch <XCUIApplicationImpl: 0x106fda880 town.vapor.ios at "
                 "/tmp/Debug-iphonesimulator/Vapor.app> via Xcode: Timed out while launching application via Xcode.")
        start = " t = 0.00s Start Test at 2026-12-18 16:47:59.494\n t = 1.16s Set Up\n"
        stop = " t = 1.17s Tear Down\n"
        def case(name, body, outcome):
            title = f"-[VaporIOSUITests.PromptShareTests {name}]"
            return (f"Test Case '{title}' started.\n" + start + body + stop
                    + f"Test Case '{title}' {outcome} (11.962 seconds).\n")
        failure = (" t = 0.11s Open town.vapor.ios\n t = 0.11s Launch town.vapor.ios\n"
                   f"<unknown>:0: error: -[VaporIOSUITests.PromptShareTests {link}] : {error}\n")
        end = ("Test Suite 'Selected tests' failed at 2026-12-18 16:50:06.\n"
               " Executed 2 tests, with 1 failure (0 unexpected) in 126.504 (126.529) seconds\n")
        excerpt = case(pure, "", "passed") + case(link, failure, "failed") + end
        parse = scope["prelaunch_cases"]
        timed_out = ("Failed to get background assertion for target app with pid 12609: "
                     "Timed out while acquiring background assertion.")
        cold = excerpt.replace(error, timed_out)
        progress = excerpt.replace(error, (
            "Failed to get launch progress for <XCUIApplicationImpl: 0x106bb64c0 town.vapor.ios at "
            "/tmp/Debug-iphonesimulator/Vapor.app>: Timed out while requesting launch progress."
        ))
        self.assertEqual(parse(progress, cmd), ["PromptShareTests/" + link])
        self.assertEqual(parse(progress, cmd, recovery=True), [])
        self.assertEqual(parse(excerpt, cmd), ["PromptShareTests/" + link])
        self.assertEqual(parse(cold, cmd), ["PromptShareTests/" + link])
        self.assertEqual(parse(cold, cmd, recovery=True), [])
        self.assertEqual(parse(cold, ["-only-testing:VaporIOSUITests/PromptShareTests"]), [])
        self.assertEqual(parse(excerpt, cmd, recovery=True), [])
        for changed in (excerpt.replace("Set Up", "Set Up\n t = 1.10s Open town.vapor.ios", 1),
                        progress.replace("Vapor.app>", "Other.app>"),
                        progress.replace("town.vapor.ios at", "other.app at"),
                        progress.replace("Timed out while requesting launch progress.", "No failure details provided"),
                        progress.replace("Launch town.vapor.ios", "Launch town.vapor.ios\n t = 1.20s Tap Share"),
                        progress.replace("Launch town.vapor.ios", "Launch town.vapor.ios\n t = 2.20s Launch town.vapor.ios"),
                        progress.replace("Set Up", "Set Up\n t = 1.10s Open town.vapor.ios", 1),
                        cold.replace("Tear Down", "Launch town.vapor.ios\n t = 1.17s Tear Down", 1),
                        cold.replace("Launch town.vapor.ios", "Launch town.vapor.ios\n t = 0.8s Tap Save"),
                        cold.replace("Timed out while acquiring background assertion.", "No failure details provided"),
                        cold.replace("1 failure", "2 failures"),
                        excerpt.replace(error, "XCTAssertTrue failed"),
                        excerpt.replace("Launch town.vapor.ios", "Launch town.vapor.ios\n t = 0.8s Tap Save"),
                        excerpt.replace("Vapor.app>", "Other.app>"),
                        excerpt.replace("1 failure", "2 failures"),
                        excerpt.replace("0 unexpected", "1 unexpected"),
                        excerpt.replace(pure, "testOther"), excerpt + "Unexpected crash"):
            self.assertEqual(parse(changed, cmd), [])

    def test_verified_single_layout_test_recovers_only_an_initial_launch_timeout(self):
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        scope = {"__file__": str(script)}
        with tempfile.TemporaryDirectory() as folder, patch("sys.argv", [str(script), "phone", folder, "session-layout"]):
            exec(compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec"), scope)
        cmd = scope["suites"]
        name = "SessionRowActionTests/testReviewSessionTabsAfterAChangeAndKeepPersonalEdits"
        self.assertEqual(cmd, ["-only-testing:VaporIOSUITests/" + name])
        case = "-[VaporIOSUITests." + name.replace("/", " ") + "]"
        log = (f"Test Case '{case}' started.\n"
               " t = 0.00s Start Test at 2026-12-20 09:50:39.223\n t = 0.96s Set Up\n"
               " t = 0.98s Open town.vapor.ios\n t = 0.98s Launch town.vapor.ios\n"
               f"<unknown>:0: error: {case} : Failed to launch <XCUIApplicationImpl: 0x104bd6a40 town.vapor.ios at "
               "/tmp/Debug-iphonesimulator/Vapor.app> via Xcode: Timed out while launching application via Xcode.\n"
               " t = 104.30s Tear Down\n"
               f"Test Case '{case}' failed (108.193 seconds).\n"
               "Test Suite 'Selected tests' failed at 2026-12-20 09:52:27.418.\n"
               " Executed 1 test, with 1 failure (0 unexpected) in 108.193 (108.197) seconds\n")
        parse = scope["prelaunch_cases"]
        self.assertEqual(parse(log, cmd), [])
        self.assertEqual(parse(log, cmd, confirmed_layout=True), [name])
        self.assertEqual(parse(log, cmd, recovery=True, confirmed_layout=True), [])
        self.assertEqual(parse(log, [cmd[0].split("/test")[0]], confirmed_layout=True), [])
        for changed in (log.replace("<unknown>", "Tap Window\n<unknown>"),
                        log.replace("<unknown>", "Launch town.vapor.ios\n<unknown>"),
                        log.replace("Timed out while launching", "Failed while launching"),
                        log.replace("0 unexpected", "1 unexpected"),
                        log.replace("1 test,", "2 tests,"),
                        log + "unexpected crash\n", log + "XCTAssertTrue failed\n", log + log):
            self.assertEqual(parse(changed, cmd, confirmed_layout=True), [])
        other = "SessionRowActionTests/testOther"
        self.assertEqual(parse(log.replace(name.split("/")[1], "testOther"),
                               ["-only-testing:VaporIOSUITests/" + other], confirmed_layout=True), [])

    def test_cold_turn_image_allows_only_xcodes_own_launch_steps_before_teardown(self):
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        scope = {"__file__": str(script)}
        with tempfile.TemporaryDirectory() as folder, patch("sys.argv", [str(script), "phone", folder, "session-media"]):
            exec(compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec"), scope)
        parse = scope["prelaunch_cases"]
        method = "testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage"
        name = "SessionRowActionTests/" + method
        peer = "testLiveChangesKeepTheSelectedChapterReadableAndRetireItOnDisconnect"
        cmd = ["-only-testing:VaporIOSUITests/" + arg for arg in (name, "SessionRowActionTests/" + peer)]
        self.assertTrue(set(cmd).issubset(scope["suites"]))
        case = "-[VaporIOSUITests.SessionRowActionTests " + method + "]"
        other = case.replace(method, peer)
        ready = (" t = 112.41s Setting up automation session\n"
                 " t = 115.80s Wait for town.vapor.ios to idle\n")
        log = (f"Test Case '{case}' started.\n"
               " t = 0.01s Start Test at 2026-12-21 21:08:53.703\n t = 0.80s Set Up\n"
               " t = 0.87s Open town.vapor.ios\n t = 0.87s Launch town.vapor.ios\n"
               f"<unknown>:0: error: {case} : Failed to launch <XCUIApplicationImpl: 0x1053cde00 town.vapor.ios at "
               "/tmp/Debug-iphonesimulator/Vapor.app> via Xcode: Timed out while launching application via Xcode.\n"
               f"{ready} t = 118.51s Tear Down\n"
               f"Test Case '{case}' failed (118.520 seconds).\n"
               f"Test Case '{other}' started.\n t = 1.63s Launch town.vapor.ios\n"
               f"Test Case '{other}' passed (105.134 seconds).\n"
               "Test Suite 'Selected tests' failed at 2026-12-21 21:12:40.123.\n"
               " Executed 2 tests, with 1 failure (0 unexpected) in 223.654 (223.655) seconds\n")
        self.assertEqual(parse(log, cmd), [name])
        self.assertEqual(parse(log, cmd, recovery=True), [])
        for action in ("Wait for town.vapor.ios to become Running Foreground", "Find the Window (First Match)",
                       "Tap Button", "Launch town.vapor.ios", "Setting up automation session", "XCTAssertTrue failed"):
            self.assertEqual(parse(log.replace(ready, ready + " t = 118.51s " + action + "\n"), cmd), [])
        for bad in (log.replace("town.vapor.ios to idle", "other.app to idle"),
                    log.replace("via Xcode: Timed out", "via Xcode: Crashed"),
                    log.replace("0 unexpected", "1 unexpected"),
                    log.replace("Test Suite", "Restarting after unexpected exit, crash, or test timeout\nTest Suite"),
                    log.split(f"Test Case '{other}'")[0]):
            self.assertEqual(parse(bad, cmd), [])

    def test_only_initial_xcode_launch_timeouts_can_reach_missing_cases(self):
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        plan = compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        cold = ("Failed to get background assertion for target app with pid 5905: "
                "Timed out while acquiring background assertion.")
        launch = ("Failed to launch <XCUIApplicationImpl: 0x10745e640 town.vapor.ios at "
                  "/tmp/Debug-iphonesimulator/Vapor.app> via Xcode: Timed out while launching application via Xcode.")
        no_details = "Failed to get background assertion for target app with pid 7085: No failure details provided"

        def case(name, error=None):
            title = f"-[VaporIOSUITests.ComposerHistoryTests {name}]"
            details = f"<unknown>:0: error: {title} : {error}\n" if error else " t = 4.25s Wait for app to idle\n"
            return (f"Test Case '{title}' started.\n"
                    "    t =     8.49s Start Test at 2026-12-18 06:20:40.938\n    t =    10.51s Set Up\n"
                    "    t =    10.69s Open town.vapor.ios\n    t =    10.69s     Launch town.vapor.ios\n"
                    f"{details}    t =    50.92s Tear Down\n"
                    f"Test Case '{title}' {'failed' if error else 'passed'} (61.059 seconds).\n")

        def report(log, failures, count=3):
            return (log + f"Test Suite 'Selected tests' {'failed' if failures else 'passed'} at 2026-12-18 06:27:48.\n"
                    f"\t Executed {count} tests, with {failures} failures (0 unexpected) in 123.456 (123.555) seconds\n")

        early = case("testHelp", cold) + case("testEscape", cold).replace(
            "<unknown>", "    t =     1.07s    Terminate town.vapor.ios:5905\n<unknown>")
        ready = case("testDraft")
        first = report(early + ready, 2)
        pair = report(case("testHelp", launch) + case("testEscape", no_details) + ready, 2)
        second = report(case("testHelp") + case("testEscape"), 0, 2)
        for label, log, again, expected in [
            ("cold", first, second, 0), ("incomplete retry", first, report(case("testHelp"), 0, 1), 65),
            ("cold install", pair, second, 0), ("unknown", pair.replace(launch, no_details), None, 65),
            ("mixed", pair.replace(launch, cold), None, 65),
            ("crash", pair + "\nUnexpected crash of Vapor\n", None, 65),
            ("another binary", pair.replace("Vapor.app>", "Demo.app>"), None, 65),
            ("second failure", first, first, 65),
            ("interaction", first.replace("Set Up", "Set Up\n t = 1.0s Tap button", 1), None, 65),
            ("late", report(ready + early, 2), None, 65),
            ("assertion", first.replace(cold, "XCTAssertTrue failed", 1), None, 65),
            ("other app", first.replace("Launch town.vapor.ios", "Launch other", 1), None, 65),
            ("duplicate", first.replace("testHelp", "testEscape"), None, 65),
            ("missing", first.replace("3 tests", "4 tests"), None, 65),
            ("wrong class", first.replace("ComposerHistoryTests", "Unrequested"), None, 65),
            ("unexpected", first.replace("0 unexpected", "1 unexpected"), None, 65),
            ("never launched", report(early, 2, 2), None, 65),
        ]:
            with self.subTest(label=label), tempfile.TemporaryDirectory() as folder:
                scope = {"__file__": str(script)}
                with patch("sys.argv", [str(script), "phone", folder, "composer-history"]):
                    exec(plan, scope)
                result = Path(folder) / "job.xcresult"
                selector = "-only-testing:VaporIOSUITests/ComposerHistoryTests"
                cmd = ["xcodebuild", "-destination", "id=phone", "-resultBundlePath", str(result),
                       selector, "test-without-building"]
                calls = []
                def run(args, **options):
                    calls.append(args)
                    self.assertLessEqual(options["timeout"], 1200)
                    result.mkdir()
                    if len(calls) == 1:
                        return subprocess.CompletedProcess(args, 65, stdout=log, stderr="")
                    self.assertEqual(args, cmd[:-2] + [selector + "/testHelp", selector + "/testEscape", cmd[-1]])
                    return subprocess.CompletedProcess(args, 65 if again == first else 0, stdout=again, stderr="")
                with patch("subprocess.run", side_effect=run), patch("sys.stderr"), patch("sys.stdout"):
                    status = scope["run_prebuilt"](cmd, result, "phone")
                self.assertEqual(status.returncode, expected)
                self.assertEqual(len(calls), 1 if again is None else 2)
                self.assertTrue(result.is_dir())
                self.assertEqual(result.with_suffix(".before-launch.xcresult").exists(), again is not None)

    def test_launch_recovery_keeps_the_original_checkpoints_and_rejects_duplicate_names(self):
        import json
        from unittest.mock import patch
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        scope = {"__file__": str(script)}
        with tempfile.TemporaryDirectory() as folder, patch("sys.argv", [str(script), "phone", folder, "share"]):
            exec(compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec"), scope)
            result = Path(folder) / "replay.xcresult"
            original = result.with_suffix(".before-launch.xcresult")
            result.mkdir()
            original.mkdir()
            images = Path(folder) / "screens"

            def export(args, **options):
                name = {result: "new", original: "old"}[args[args.index("--path") + 1]]
                target = args[args.index("--output-path") + 1]
                target.mkdir()
                (target / "screen.png").write_bytes(name.encode())
                items = [{"suggestedHumanReadableName": label + "_0.png", "exportedFileName": "screen.png"}
                         for label in [name, "duplicate"]]
                (target / "manifest.json").write_text(json.dumps([{"attachments": items}]))

            with patch("subprocess.run", side_effect=export):
                records = scope["export_checkpoints"](result, images)
            for label in ("new", "old"):
                self.assertEqual((images / scope["checkpoint_attachment"](records, label)).read_bytes(), label.encode())
            for label in ("duplicate", "absent"):
                with self.assertRaises(SystemExit):
                    scope["checkpoint_attachment"](records, label)

    def test_cold_boot_has_room_without_resetting_the_xctest_deadline(self):
        from unittest.mock import patch
        import json
        script = ROOT / "scripts/replay-ios-share.py"
        text = script.read_text()
        plan = compile(text[:text.index("with tempfile.TemporaryDirectory()")], str(script), "exec")
        phone = "B9F9D65E-B852-47C9-9C0D-14DCFA35C848"
        error = f"xcodebuild: error: Unable to find a device matching the provided destination specifier:\n\t{{ id:{phone} }}\n"
        with tempfile.TemporaryDirectory() as folder:
            scope = {"__file__": str(script)}
            with patch("sys.argv", [str(script), phone, folder, "session-details"]):
                exec(plan, scope)
            result = Path(folder) / "session-details.xcresult"
            command = ["xcodebuild", "test-without-building"]
            elapsed = 575  # Cold migration, install and sign-in preview before XCTest.
            calls = []

            def run(args, **options):
                nonlocal elapsed
                calls.append((args[0], options.get("timeout")))
                if len(calls) == 1:
                    elapsed += 100
                    return subprocess.CompletedProcess(args, 70, stderr=error)
                if args[0] == "xcrun":
                    elapsed += 35
                    data = {"devices": {"ios": [{"udid": phone, "state": "Booted", "isAvailable": True}]}}
                    return subprocess.CompletedProcess(args, 0, stdout=json.dumps(data))
                raise subprocess.TimeoutExpired(args, options.get("timeout"))

            with patch("time.monotonic", side_effect=lambda: elapsed), patch("subprocess.run", side_effect=run), \
                    patch("sys.stderr"), patch("sys.stdout"):
                status = scope["run_prebuilt"](command, result, phone)
            self.assertEqual(status.returncode, 124)
            self.assertEqual(calls, [("xcodebuild", 1200), ("xcrun", 45), ("xcodebuild", 1065)])
            self.assertIn("timeout-minutes: 30", self.jobs["ios-journey"])

    def test_iphone_access_edits_preserve_every_other_checkpoint_field(self):
        import json
        # A literal splice in this large JSON document makes Cumulus rescan
        # every source selector. Replacing the exact object keeps the edited
        # key testable while letting unrelated selectors share the baseline.
        path = "vlint.journeys.json"
        steps = json.loads((ROOT / path).read_bytes())["journeys"]["ios-access-and-hosts"]["steps"]
        cases = json.loads((ROOT / "cumulus.tests.json").read_bytes())["cases"]
        for case, image in [("replay.ios-access-missing-action", "ios-connected-macs.png"),
                            ("replay.ios-access-note", "ios-saved-macs.png")]:
            with self.subTest(case=case):
                hits = [(i, row) for i, row in enumerate(steps) if row.get("image") == image]
                self.assertEqual(len(hits), 1)
                index, row = hits[0]
                expected = dict(row)
                if case == "replay.ios-access-missing-action":
                    self.assertEqual(expected.pop("action"), "Open Computers.")
                else:
                    self.assertNotIn("note", expected)
                    expected["note"] = "Simulated connection"
                self.assertEqual(cases[case]["path"], path)
                self.assertEqual(cases[case].get("pointer"), f"/journeys/ios-access-and-hosts/steps/{index}")
                self.assertEqual(cases[case]["value"], expected)

    def test_journey_executables_use_the_pinned_bash_shebang(self):
        import json
        journeys = json.loads((ROOT / "vlint.journeys.json").read_bytes())["journeys"]
        direct = {row["run"][0] for row in journeys.values() if row["run"][0] != "bash"}
        self.assertTrue({"scripts/check-apple.sh", "scripts/replay-ios.sh"} <= direct)
        for name in sorted(direct):
            with self.subTest(script=name):
                self.assertRegex(name, r"^scripts/[a-z0-9-]+\.sh$")
                script = ROOT / name
                self.assertTrue(script.is_file() and os.access(script, os.X_OK), name)
                self.assertEqual(script.read_bytes().split(b"\n", 1)[0], b"#!/usr/bin/env bash")

    # spec[verify platform.launch.mvp]
    def test_launch_journeys_cover_the_packaged_window_status_item_and_iphone(self):
        import json
        journeys = json.loads((ROOT / "vlint.journeys.json").read_bytes())["journeys"]
        evidence = json.loads((ROOT / ".spec/repo.json").read_bytes())["evidence"]["platform.launch.mvp"]
        keys = {row["key"] for row in evidence if row["kind"] == "journey" and row["file"] == "vlint.journeys.json"}
        mac = self.jobs["macos-compile"].splitlines()
        for key, script in (("menu-bar-opens-app", "replay-home.sh"),
                            ("menu-bar-click-recovery", "replay-menu-bar.sh")):
            self.assertIn(key, keys)
            self.assertEqual(journeys[key]["run"], ["scripts/" + script])
            self.assertIn('run: bash scripts/' + script + ' "$RUNNER_TEMP/packaging/Vapor.app/Contents/MacOS/Vapor"',
                          [line.strip() for line in mac])

        iphone = self.jobs["ios-journey"]
        matrix = next(line for line in iphone.splitlines() if line.strip().startswith("journey: ["))
        groups = {name.strip() for name in matrix.split("[")[1].split("]")[0].split(",")}
        for key, group in (("ios-cloud-state-recovery", "preview"), ("ios-mission-grid", "composer-history")):
            self.assertIn(key, keys)
            self.assertIn(group, groups)
            self.assertEqual(journeys[key]["run"], ["scripts/replay-ios.sh"]
                             + ([] if group == "preview" else [group]))
        self.assertIn('run: bash scripts/replay-ios.sh "${{ matrix.journey }}"',
                      [line.strip() for line in iphone.splitlines()])

    def test_timing_upload_gets_one_required_retry_without_rerunning_the_measurement(self):
        mac = self.jobs["macos-compile"]
        steps = mac.split("\n      - ")[1:]
        uploads = [(i, step) for i, step in enumerate(steps) if "name: scroll-performance\n" in step]
        self.assertEqual(len(uploads), 2)
        (start, first), (end, last) = uploads
        self.assertIn("id: scroll_upload\n", first)
        self.assertIn("continue-on-error: true\n", first)
        self.assertIn("if: always()\n", first)
        self.assertIn("if: ${{ !cancelled() && steps.scroll_upload.outcome == 'failure' }}\n", last)
        self.assertNotIn("continue-on-error:", last)
        self.assertIn("if-no-files-found: error\n", last)
        for step in (first, last):
            self.assertRegex(step, r"uses: actions/upload-artifact@[a-f0-9]{40}\b")
            self.assertIn("path: ${{ runner.temp }}/scroll-performance.json\n", step)
            self.assertIn("retention-days: 1", step)
            self.assertNotIn("overwrite:", step)
        self.assertTrue(any("name: home-preview\n" in step for step in steps[start + 1:end]))
        self.assertEqual(mac.count("run: bash scripts/check-apple.sh"), 1)

    def test_workflow_jobs_wire_run_mac_and_run_ios_independently(self):
        detect_lines = {line.strip() for line in self.jobs["detect-mac-changes"].splitlines()}
        self.assertIn("PR_HEAD_SHA: ${{ github.event.pull_request.head.sha }}", detect_lines)
        self.assertIn("run_mac: ${{ steps.check.outputs.run_mac }}", detect_lines)
        self.assertIn("run_ios: ${{ steps.check.outputs.run_ios }}", detect_lines)

        mac_lines = {line.strip() for line in self.jobs["macos-compile"].splitlines()}
        self.assertIn("if: needs.detect-mac-changes.outputs.run_mac == 'true'", mac_lines)

        ios_lines = {line.strip() for line in self.jobs["ios-compile"].splitlines()}
        self.assertIn("if: needs.detect-mac-changes.outputs.run_ios == 'true'", ios_lines)

        journey_lines = {line.strip() for line in self.jobs["ios-journey"].splitlines()}
        self.assertIn("if: needs.detect-mac-changes.outputs.run_ios == 'true'", journey_lines)

        required_lines = {line.strip() for line in self.jobs["required"].splitlines()}
        self.assertIn("RUN_MAC: ${{ needs.detect-mac-changes.outputs.run_mac }}", required_lines)
        self.assertIn("RUN_IOS: ${{ needs.detect-mac-changes.outputs.run_ios }}", required_lines)
        self.assertIn("IOS_JOURNEY: ${{ needs.ios-journey.result }}", required_lines)

    def test_ios_paths_cover_every_ios_project_source_and_script_input(self):
        for entry in self.ios_paths:
            self.assertTrue((ROOT / entry).exists(), f"IOS_PATHS entry does not exist: {entry}")

        source_dirs = {f"Sources/{child.name}" for child in (ROOT / "Sources").iterdir() if child.is_dir()}
        classified = {entry for entry in self.ios_paths if entry.startswith("Sources/") and entry.count("/") == 1}
        self.assertEqual(source_dirs, classified | MAC_ONLY_SOURCES)

        project_yml = (ROOT / "ios/project.yml").read_text(encoding="utf-8")
        for line in project_yml.splitlines():
            stripped = line.split("#", 1)[0].strip()
            if "../" not in stripped:
                continue
            token = stripped.split("../", 1)[1].strip().strip("'\"")
            if not token:
                continue
            self.assertTrue(
                covered_by(token, self.ios_paths),
                f"ios/project.yml input `{token}` is not covered by IOS_PATHS",
            )

        for script_rel in ("scripts/check-ios.sh", "scripts/replay-ios.sh", "scripts/replay-ios-share.py"):
            self.assertTrue(covered_by(script_rel, self.ios_paths), script_rel)
            for line in (ROOT / script_rel).read_text(encoding="utf-8").splitlines():
                code = line.split("#", 1)[0]
                start = 0
                while True:
                    found = code.find("scripts/", start)
                    if found == -1:
                        break
                    tail = code[found:]
                    end = len(tail)
                    for stop in ('"', "'", " ", ")", "\t", ";"):
                        idx = tail.find(stop)
                        if idx != -1 and idx < end:
                            end = idx
                    referenced = tail[:end]
                    self.assertTrue(
                        covered_by(referenced, self.ios_paths),
                        f"{script_rel} invokes `{referenced}` outside IOS_PATHS",
                    )
                    start = found + len(referenced)

    def test_changed_paths_script_classifies_diffs(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            template = tmp_path / "template"
            template.mkdir()
            script_file = tmp_path / "check-changed-paths.sh"
            script_file.write_text(self.check_script, encoding="utf-8")
            failed_diff = tmp_path / "failed-diff.sh"
            failed_diff.write_text(
                'git() { if [[ "$1" == diff ]]; then return 129; fi; command git "$@"; }\n',
                encoding="utf-8",
            )

            def git_in(repo, *args):
                subprocess.run(
                    ["git", *args],
                    cwd=repo,
                    check=True,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )

            git_in(template, "init", "-q")
            git_in(template, "config", "user.email", "ci@vapor.town")
            git_in(template, "config", "user.name", "Vapor CI")
            git_in(template, "config", "commit.gpgsign", "false")

            for rel in (
                "scripts/cut-release.py",
                "Sources/VaporMacCore/Models.swift",
                "ios/project.yml",
                "CHANGELOG.md",
                "changes/README.md",
            ):
                dest = template / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / rel, dest)

            (template / "changes/note.md").write_text("- Initial release note.\n", encoding="utf-8")
            (template / "Sources/VaporIOS").mkdir(parents=True, exist_ok=True)
            (template / "Sources/VaporIOS/Existing.swift").write_text(
                "public struct ExistingIOSView {}\n" * 8,
                encoding="utf-8",
            )
            for entry in self.ios_paths:
                if (ROOT / entry).is_file() and not (template / entry).exists():
                    dest = template / entry
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_text("# baseline\n", encoding="utf-8")

            git_in(template, "add", "-A")
            git_in(template, "commit", "-q", "-m", "Base commit")
            base_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=template, text=True).strip()

            cases = [
                ("push-docs", "push", "files", {"README.md": "Docs update.\n"}, {"run_mac": "true", "run_ios": "true"}),
                ("pr-readme", "pull_request", "files", {"README.md": "Docs update.\n"}, {"run_mac": "false", "run_ios": "false"}),
                (
                    "pr-agents-and-note",
                    "pull_request",
                    "files",
                    {"AGENTS.md": "Guide update.\n", "changes/feature.md": "- Add feature.\n"},
                    {"run_mac": "false", "run_ios": "false"},
                ),
                ("pr-version-only", "pull_request", "release", None, {"run_mac": "false", "run_ios": "false"}),
                ("pr-rename-ios-to-docs", "pull_request", "rename", None, {"run_mac": "true", "run_ios": "true"}),
                ("pr-mac-over-ios", "pull_request", "files", {"Sources/VaporApp/Grid.swift": "// grid\n"},
                 {"run_mac": "true", "run_ios": "false"}),
                ("pr-ios-over-mac", "pull_request", "files", {"Sources/VaporIOS/Other.swift": "// phone\n"},
                 {"run_mac": "true", "run_ios": "true"}),
                ("pr-wrong-head", "pull_request", "files", {"README.md": "Docs.\n"},
                 {"run_mac": "true", "run_ios": "true"}),
                ("pr-wrong-base", "pull_request", "files", {"README.md": "Docs.\n"},
                 {"run_mac": "true", "run_ios": "true"}),
                ("pr-no-merge", "pull_request", "files", {"README.md": "Docs.\n"},
                 {"run_mac": "true", "run_ios": "true"}),
                ("pr-failed-diff", "pull_request", "files", {"README.md": "Docs.\n"},
                 {"run_mac": "true", "run_ios": "true"}),
            ]
            for mac_only in (
                "Sources/VaporApp/AppDelegate.swift",
                "Sources/VaporApp/Resources/MenuBarIcon.png",
                "Sources/VaporSpeech/main.swift",
                "Sources/VaporSpeechXPC/Client.swift",
                "Sources/VaporPDFWire/Wire.swift",
                "Sources/VaporPDFRenderer/main.swift",
                "Tests/VaporMacCoreTests/PoolTests.swift",
                "Resources/Builtins/browser-release.json",
                "Resources/Vapor.entitlements",
                "scripts/bundle-app.sh",
                ".github/workflows/sign-vapor-desktop.yml",
            ):
                cases.append(
                    (f"mac:{mac_only}", "pull_request", "files", {mac_only: "# changed\n"}, {"run_mac": "true", "run_ios": "false"})
                )
            for entry in self.ios_paths:
                rel = f"{entry}/SyntheticProbe.txt" if (ROOT / entry).is_dir() else entry
                cases.append(
                    (f"ios:{rel}", "pull_request", "files", {rel: "# changed for ios\n"}, {"run_mac": "true", "run_ios": "true"})
                )

            local_state = threading.local()
            counter = iter(range(64))
            counter_lock = threading.Lock()

            def worker_repo():
                if not hasattr(local_state, "repo"):
                    with counter_lock:
                        slot = next(counter)
                    clone = tmp_path / f"worker-{slot}"
                    shutil.copytree(template, clone)
                    local_state.repo = clone
                    local_state.output = tmp_path / f"output-{slot}.txt"
                return local_state.repo, local_state.output

            def run_case(case):
                label, event_name, kind, payload, expected = case
                repo, output_file = worker_repo()
                git_in(repo, "reset", "--hard", "-q", base_sha)
                git_in(repo, "clean", "-fdq")
                if kind == "files":
                    for rel, content in payload.items():
                        target = repo / rel
                        target.parent.mkdir(parents=True, exist_ok=True)
                        existing = target.read_text(encoding="utf-8") if target.exists() else ""
                        target.write_text(existing + content, encoding="utf-8")
                    git_in(repo, "add", "-A")
                elif kind == "release":
                    subprocess.run(
                        ["python3", "scripts/cut-release.py", "patch"],
                        cwd=repo,
                        check=True,
                        stdout=subprocess.DEVNULL,
                    )
                    git_in(repo, "add", "-A")
                elif kind == "rename":
                    (repo / "docs").mkdir(exist_ok=True)
                    git_in(repo, "mv", "Sources/VaporIOS/Existing.swift", "docs/Existing.swift")
                git_in(repo, "commit", "-q", "-m", f"Case {label}")

                # Actions checks out a merge. Its first parent can advance between
                # recording the event and preparing the checkout.
                head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
                if event_name == "pull_request" and label != "pr-no-merge":
                    git_in(repo, "checkout", "--detach", "-q", base_sha)
                    if label in ("pr-mac-over-ios", "pr-ios-over-mac"):
                        target = "VaporIOS" if label == "pr-mac-over-ios" else "VaporApp"
                        path = repo / "Sources" / target / "Concurrent.swift"
                        path.parent.mkdir(parents=True, exist_ok=True)
                        path.write_text("// merged first\n", encoding="utf-8")
                        git_in(repo, "add", "-A")
                        git_in(repo, "commit", "-q", "-m", "Advance main")
                    git_in(repo, "merge", "-q", "--no-ff", "-m", "Test merge", head)

                output_file.write_text("", encoding="utf-8")
                env = os.environ.copy()
                env["EVENT_NAME"] = event_name
                env["BASE_SHA"] = head if label == "pr-wrong-base" else base_sha
                env["PR_HEAD_SHA"] = base_sha if label == "pr-wrong-head" else head
                env["GITHUB_OUTPUT"] = str(output_file)
                if label == "pr-failed-diff":
                    env["BASH_ENV"] = str(failed_diff)
                completed = subprocess.run(
                    ["bash", str(script_file)],
                    cwd=repo,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                pairs = dict(
                    line.split("=", 1) for line in output_file.read_text(encoding="utf-8").splitlines() if line
                )
                return label, pairs, expected, completed.stderr

            workers = min(8, os.cpu_count() or 4)
            with ThreadPoolExecutor(max_workers=workers) as pool:
                results = list(pool.map(run_case, cases))

            for label, actual, expected, stderr in results:
                with self.subTest(case=label):
                    self.assertEqual(stderr, "")
                    self.assertEqual(actual, expected)

    def test_required_job_validates_mac_and_ios_independently(self):
        with tempfile.TemporaryDirectory() as tmp:
            script_file = Path(tmp) / "required.sh"
            script_file.write_text(self.required_script, encoding="utf-8")

            def run_required(core="success", long_run="success", detect="success",
                             run_mac="true", mac="success", run_ios="true", ios="success",
                             ios_journey=None):
                if ios_journey is None:
                    ios_journey = ios
                env = os.environ.copy()
                env.update({
                    "CORE": core,
                    "LONG": long_run,
                    "DETECT": detect,
                    "RUN_MAC": run_mac,
                    "MAC": mac,
                    "RUN_IOS": run_ios,
                    "IOS": ios,
                    "IOS_JOURNEY": ios_journey,
                })
                return subprocess.run(
                    ["bash", str(script_file)],
                    env=env,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                ).returncode

            for run_mac, mac in (("true", "success"), ("false", "skipped")):
                for run_ios, ios in (("true", "success"), ("false", "skipped")):
                    with self.subTest(run_mac=run_mac, mac=mac, run_ios=run_ios, ios=ios):
                        self.assertEqual(run_required(run_mac=run_mac, mac=mac, run_ios=run_ios, ios=ios), 0)

            for field in ("core", "long_run", "detect"):
                for bad in ("failure", "cancelled", "skipped", ""):
                    with self.subTest(field=field, bad=bad):
                        self.assertNotEqual(run_required(**{field: bad}), 0)

            invalid_pairs = (
                ("true", "skipped"),
                ("true", "failure"),
                ("true", "cancelled"),
                ("false", "success"),
                ("false", "failure"),
                ("false", "cancelled"),
                ("", "skipped"),
                ("", "success"),
            )
            for bad_flag, bad_result in invalid_pairs:
                with self.subTest(mac_pair=(bad_flag, bad_result)):
                    self.assertNotEqual(run_required(run_mac=bad_flag, mac=bad_result), 0)
                with self.subTest(ios_pair=(bad_flag, bad_result)):
                    self.assertNotEqual(run_required(run_ios=bad_flag, ios=bad_result), 0)
            self.assertNotEqual(run_required(run_ios="true", ios="success", ios_journey="failure"), 0)
            self.assertNotEqual(run_required(run_ios="true", ios="success", ios_journey="skipped"), 0)
            self.assertNotEqual(run_required(run_ios="false", ios="skipped", ios_journey="success"), 0)


if __name__ == "__main__":
    unittest.main()
