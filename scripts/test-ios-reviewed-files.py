#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Exercise real Files on a disposable, signed-out iPhone simulator."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import time
import uuid
import wave

ROOT = Path(__file__).resolve().parents[1]
SESSION = {"version": 1, "issuer": "https://vapor.town", "audience": "vapor.sessions.paired.v1",
           "host_id": "fixture-owned-offline", "grant_id": "g-" + "a" * 32}
LAYOUT = {"schema": 1, "id": "sessions", "revision": 1, "query": "sessions.list", "title": "Sessions",
          "columns": [{"id": "session-name", "field": "name", "label": "Conversation"},
                      {"id": "session-status", "field": "status", "label": "Status"},
                      {"id": "session-project", "field": "project", "label": "Project"}]}


def simulator(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True, timeout=240).strip()


def stage(device):
    simulator("boot", device)
    simulator("bootstatus", device, "-b")
    simulator("launch", device, "com.apple.DocumentsApp")
    locations = simulator("get_app_container", device, "com.apple.DocumentsApp", "groups")
    groups = dict(line.split("\t", 1) for line in locations.splitlines())
    group = Path(groups["group.com.apple.FileProvider.LocalStorage"]).resolve(strict=True)
    if device not in group.parts:
        raise RuntimeError("Files group is outside the new simulator")
    directory = group / "File Provider Storage"
    deadline = time.monotonic() + 15
    while not directory.is_dir() and time.monotonic() < deadline:
        time.sleep(0.25)
    directory.mkdir(exist_ok=True)
    if directory.resolve().parent != group or directory.is_symlink():
        raise RuntimeError("Files storage is outside the new app group")
    for name, value in [("Vapor-Sessions-Fixture", SESSION), ("Vapor-Conversation-Layout", LAYOUT)]:
        with (directory / (name + ".json")).open("x", encoding="utf-8") as file:
            json.dump(value, file)
    # A minute of silence keeps native controls active across a trip to the Home Screen.
    with (directory / "Vapor-Audio-Preview.wav").open("xb") as stream, wave.open(stream, "wb") as audio:
        audio.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
        audio.writeframes(bytes(60 * 8000 * 2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", help="Installed runtime ID from xcrun simctl list runtimes")
    parser.add_argument("--device-type", default="com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro")
    parser.add_argument("--result", type=Path, help="New path to retain the result bundle")
    args = parser.parse_args()
    subprocess.run(["bash", "scripts/check-ios.sh", "Debug", "simulator"], cwd=ROOT, check=True)
    created = simulator("create", "Vapor reviewed Files fixture", args.device_type, args.runtime)
    device = str(uuid.UUID(created)).upper()
    try:
        stage(device)
        result = ["-resultBundlePath", str(args.result.resolve())] if args.result else []
        subprocess.run(
            ["xcodebuild", "test", "-onlyUsePackageVersionsFromResolvedFile", "-parallel-testing-enabled", "NO",
             "-project", "VaporIOS.xcodeproj", "-scheme", "VaporIOS", "-configuration", "Debug",
             "-destination", f"platform=iOS Simulator,id={device}", "-derivedDataPath", str(ROOT / "dist/ios-Debug"),
             "-only-testing:VaporIOSUITests/ReviewedSessionsTests/testOwnedFilesPickLayoutThenRestoreAfterReentry",
             "-only-testing:VaporIOSUITests/ReviewedSessionsTests/testPreviewAudioInBackgroundWithoutChangingPrompt",
             *result, "ARCHS=arm64", "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO"],
            cwd=ROOT / "ios", env={**os.environ, "TEST_RUNNER_VAPOR_REVIEWED_FILES": "1"}, check=True)
    finally:
        subprocess.run(["xcrun", "simctl", "shutdown", device], check=False)
        simulator("delete", device)


if __name__ == "__main__":
    main()
