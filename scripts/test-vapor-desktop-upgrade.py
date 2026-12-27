#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT
"""Exercise an in-place ZIP replacement in a fresh hosted runner's private folder."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

PREVIOUS = "0.8.10"
PREVIOUS_BUILD = "1"
PREVIOUS_SHA256 = "03a1dc4245923707b5bb6c058e0f855348905028c80b98e375ac50aa2e86d365"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def replace(root, check):
    """Operate only on the two staged copies and restore the old copy on failure."""
    app = root / "installed/Vapor.app"
    candidate = root / "candidate/Vapor.app"
    backup = root / "old.app"
    for folder in (root, app.parent, candidate.parent, app, candidate):
        require(folder.is_dir() and not folder.is_symlink(), "Expected a private staged directory")
    require(not os.path.lexists(backup), "A previous change is incomplete")
    try:
        app.rename(backup)
        candidate.rename(app)
        check(app)
    except BaseException:
        if backup.exists():
            if app.exists():
                app.rename(candidate)
            backup.rename(app)
        raise


def check_copy(app, version, build, home):
    for command in (["codesign", "--verify", "--deep", "--strict"],
                    ["xcrun", "stapler", "validate"],
                    ["spctl", "--assess", "--type", "execute"]):
        subprocess.run([*command, app], check=True, timeout=90)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    # spec[test update.apps.own-channel]
    require(info["CFBundleIdentifier"] == "town.vapor.app" and
            info["SUFeedURL"] == "https://vapor.town/mac/appcast.xml" and
            info["CFBundleVersion"] == build and info["CFBundleShortVersionString"] == version,
            "Unexpected release or channel")
    env = {"HOME": str(home), "PATH": "/usr/bin:/bin", "DO_NOT_TRACK": "1", "VAPOR_DISABLE_UPDATES": "1"}
    for binary in ("vapor", "vapord"):
        result = subprocess.check_output([app / "Contents/Helpers" / binary, "--version"],
                                         text=True, env=env, timeout=15)
        require(result.strip() == f"{binary} {version}", "Unexpected helper version")
    subprocess.run([app / "Contents/MacOS/Vapor", "--self-test"], env=env, check=True, timeout=120)
    return info["SUPublicEDKey"]


def check_reporting(app, version, build, home):
    # Exercise the shipped helper without a daemon, network delivery or user data.
    helper = app / "Contents/Helpers/vapor"
    env = {"HOME": str(home), "PATH": "/usr/bin:/bin", "VAPOR_DISABLE_UPDATES": "1"}

    def run(*arguments, **settings):
        return subprocess.run([helper, "telemetry", *arguments], env={**env, **settings},
                              capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL)

    # spec[test telemetry.consent.notice-first] spec[test telemetry.consent.overrides]
    denied = run("notice-mac", DO_NOT_TRACK="1")
    require(denied.returncode == 1 and not denied.stdout, "Do Not Track did not suppress the notice")
    pending = run("notice-mac")
    require(pending.returncode == 0 and pending.stdout.startswith("VAPOR_MAC_NOTICE_1\n"),
            "The signed release did not offer the first-run choice")
    queue = home / ".local/state/vapor/telemetry/spool.jsonl"
    feature = ("record-mac", "mac_service_ready", build)
    require(run(*feature).returncode == 0 and not queue.exists(),
            "A report reached the queue before the notice")

    # Only the CLI runs here. The daemon that sends this queue never starts.
    require(run("acknowledge-mac").returncode == 0, "Could not acknowledge the synthetic notice")
    initial = queue.read_bytes()
    require([json.loads(line)["event"] for line in initial.splitlines()] == ["install_first_run"],
            "Expected a single first run after the notice")
    silent = run(*feature, DO_NOT_TRACK="1")
    require(silent.returncode == 0 and not silent.stdout and not silent.stderr and queue.read_bytes() == initial,
            "Do Not Track did not suppress the report")
    bad = run("record-mac", "mac_service_ready", "unlisted")
    require(bad.returncode != 0 and queue.read_bytes() == initial, "Accepted a nonnumeric local build")
    sample = run(*feature)
    events = [json.loads(line) for line in queue.read_bytes().splitlines()]
    ready = [event["properties"] for event in events if event["event"] == "feature_used"]
    require(sample.returncode == 0 and len(ready) == 1, "Missing local readiness report")
    expected = {"app": "vapor-desktop", "channel": "stable", "app_version": version,
                "feature": "mac_service_ready", "result": "ready", "$process_person_profile": False,
                "build": os.environ["DESKTOP_SOURCE"][:12]}
    require(all(ready[0].get(key) == value for key, value in expected.items()),
            "The signed desktop report has unexpected metadata")
    require(not any(e["event"] == "update_applied" for e in events),
            "A manual ZIP replacement was counted as an automatic update")
    require(run("disable").returncode == 0 and not queue.exists(), "Opting out did not clear the queue")


def qualify():
    require(os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted" and sys.platform == "darwin",
            "Use a fresh hosted Mac")
    require(subprocess.check_output(["spctl", "--status"], text=True).strip() == "assessments enabled",
            "Gatekeeper is required")
    version, build = os.environ["DESKTOP_VERSION"], os.environ["VAPOR_MAC_BUILD"]
    require(int(build) > int(PREVIOUS_BUILD), "Expected a later build")
    new_zip = Path(f"dist/Vapor-{version}-macos.zip")
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as scratch:
        root = Path(scratch)
        home = root / "home"
        home.mkdir()
        old_zip = root / "old.zip"
        url = (f"https://github.com/vaportown/vapor/releases/download/desktop-v{PREVIOUS}-{PREVIOUS_BUILD}"
               f"/Vapor-{PREVIOUS}-macos.zip")
        subprocess.run(["curl", "--proto", "=https", "--proto-redir", "=https", "--location", "--fail", "--silent", "--show-error",
                        "--max-time", "180", "--retry", "2", "--output", old_zip, url], check=True)
        require(hashlib.sha256(old_zip.read_bytes()).hexdigest() == PREVIOUS_SHA256,
                "Previous desktop digest did not match")
        for name, archive in [("installed", old_zip), ("candidate", new_zip)]:
            subprocess.run(["ditto", "-x", "-k", archive, root / name], check=True)
        installed = root / "installed/Vapor.app"
        key = check_copy(installed, PREVIOUS, PREVIOUS_BUILD, home)
        require(bool(key), "Missing update key")
        marker = home / "upgrade-fixture"
        marker.write_text("local")

        def verify(app):
            require(key == check_copy(app, version, build, home), "Unexpected update key")
            require(marker.read_text() == "local", "The home changed during replacement")
            check_reporting(app, version, build, home)

        replace(root, verify)
        print(f"Verified signed ZIP replacement {PREVIOUS} ({PREVIOUS_BUILD}) to {version} ({build})")


class StagedUpgradeTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        for which in ("installed", "candidate"):
            app = self.root / which / "Vapor.app"
            app.mkdir(parents=True)
            (app / "marker").write_text(which)

    def test_detects_a_queued_report_despite_do_not_track(self):
        home = self.root / "home"
        home.mkdir()
        queue = home / ".local/state/vapor/telemetry/spool.jsonl"
        event = {"event": "feature_used", "properties": {
            "app": "vapor-desktop", "app_version": "1.0.0", "channel": "stable",
            "build": "a" * 12, "feature": "mac_service_ready", "result": "ready",
            "$process_person_profile": False}}
        row = json.dumps(event) + "\n"

        def helper(args, *, env, **kwargs):
            self.assertEqual(env["HOME"], str(home))
            denied = env.get("DO_NOT_TRACK") == "1"
            if args[2] == "notice-mac":
                return subprocess.CompletedProcess(args, int(denied), "" if denied else "VAPOR_MAC_NOTICE_1\n", "")
            if args[2] == "acknowledge-mac":
                queue.parent.mkdir(parents=True, exist_ok=True)
                queue.write_text('{"event":"install_first_run"}\n')
                return subprocess.CompletedProcess(args, 0, "", "")
            if args[2] == "disable":
                queue.unlink()
                return subprocess.CompletedProcess(args, 0, "", "")
            self.assertEqual(args[2:4], ["record-mac", "mac_service_ready"])
            if args[4] == "unlisted":
                return subprocess.CompletedProcess(args, 1, "", "")
            if queue.exists() and (not denied or broken):
                with queue.open("a") as output:
                    output.write(row)
            return subprocess.CompletedProcess(args, 0, "", "")

        with patch.dict(os.environ, {"DESKTOP_SOURCE": "a" * 40}), patch.object(subprocess, "run", helper):
            broken = False
            check_reporting(self.root / "installed/Vapor.app", "1.0.0", "2", home)
            broken = True
            with self.assertRaisesRegex(ValueError, "Do Not Track"):
                check_reporting(self.root / "installed/Vapor.app", "1.0.0", "2", home)

    def test_success(self):
        replace(self.root, lambda app: self.assertEqual((app / "marker").read_text(), "candidate"))
        self.assertEqual((self.root / "old.app/marker").read_text(), "installed")

    def test_interrupted_after_backup_rename(self):
        original = Path.rename

        def interrupted(path, destination):
            original(path, destination)
            if destination == self.root / "old.app":
                raise KeyboardInterrupt()

        with patch.object(Path, "rename", interrupted), self.assertRaises(KeyboardInterrupt):
            replace(self.root, self.fail)
        self.assertTrue((self.root / "installed/Vapor.app/marker").is_file())

    def test_interruption_or_bad_input(self):
        for reason in (ValueError("bad version"), KeyboardInterrupt()):
            def fail(_):
                raise reason
            with self.assertRaises(type(reason)):
                replace(self.root, fail)
            for which in ("installed", "candidate"):
                self.assertEqual((self.root / which / "Vapor.app/marker").read_text(), which)
        (self.root / "old.app").mkdir()
        with self.assertRaises(ValueError):
            replace(self.root, self.fail)


if __name__ == "__main__":
    if sys.argv[1:] == ["--qualify"]:
        qualify()
    else:
        unittest.main()
