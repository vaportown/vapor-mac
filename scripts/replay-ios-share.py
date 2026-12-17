#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Capture the share and access tests on replay-ios.sh's disposable simulator."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parent.parent
phone, output = sys.argv[1], Path(sys.argv[2])
journey = sys.argv[3] if len(sys.argv) > 3 else "share"
journeys = {
    "writing": ("ComposerHistoryTests", ("ios-recent-search", "ios-recent-preview", "ios-attach-hint")),
    "access": ("CompanionRecoveryTests", (
        "ios-access-retry", "ios-settings-retry", "ios-harness-settings", "ios-connected-macs",
        "ios-switched-sessions", "ios-session-mac-picker", "ios-saved-macs", "ios-pool-owners",
    )),
    "share": ("PromptShareTests", ("ios-share-extension", "ios-share-review", "ios-share-restored")),
}
# Share the build and simulator. A failed assertion in one journey should not
# prevent the other suites from running and reporting their own failures.
draft_recovery = (
    "PromptDraftRecoveryTests",
    ("ios-send-failure", "ios-send-unconfirmed", "ios-send-repeat", "ios-mission-action", "ios-prompt-brief"),
)
if journey == "composer-history":
    selected = [journeys["writing"]]
elif journey == "draft-recovery":
    selected = [draft_recovery]
else:
    selected = list(journeys.values()) if journey == "ci" else [journeys[journey]]
    if journey in ("ci", "writing"):
        selected.append(draft_recovery)
    if journey in ("ci", "access"):
        selected.append((
            "ForumInlinePanelTests/testSwipeFromThreadReturnsToForumThenOpenAppsFromSettings",
            ("ios-forum-threads", "ios-apps-settings", "ios-apps-library"),
        ))
        selected.append(("SessionRowActionTests/testOpenSessionTracksActivityAndRetiresOldRequests", ()))
        selected.append(("SessionRowActionTests/testIdleSessionShowsItsTitleAndOneCopyableRexPathWithoutADecision", ()))
        selected.append((
            "SessionRowActionTests/testBrowserRequestsPointToTheRightDeviceAndLeavePermissionsAlone",
            ("ios-session-point", "ios-session-browser", "ios-session-shared"),
        ))
        # Pairing and the single-tab viewer require the iOS 26 CryptoKit API.
        runtime = json.loads((output / "runner.json").read_text())["runtimeVersion"]
        if int(runtime.split(".")[0]) >= 26:
            selected.append(("IOSTabTests", ()))
            selected.append(("IOSTabScreenTests", (
                "Shared tab portrait", "Shared tab landscape", "Shared tab returned", "Shared tab stopped",
            )))
suites = ["-only-testing:VaporIOSUITests/" + suite for suite, _ in selected]
checkpoints = [name for _, names in selected for name in names]


def export_checkpoints(result, images, names, required=True):
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", result,
                    "--output-path", images], check=True, timeout=90)
    records = [a for test in json.loads((images / "manifest.json").read_text()) for a in test["attachments"]]
    for name in names:
        matches = [a for a in records if a["suggestedHumanReadableName"].startswith(name)]
        if not matches and not required:
            continue
        if len(matches) != 1:
            raise ValueError("Expected one screenshot for " + name)
        source = images / matches[0]["exportedFileName"]
        with source.open("rb") as f:
            if f.read(8) != b"\x89PNG\r\n\x1a\n":
                raise ValueError("Expected a PNG screenshot for " + name)
        shutil.copyfile(source, output / (name + ".png"))
    return records


with tempfile.TemporaryDirectory() as temp:
    result = Path(temp, journey + ".xcresult")
    images = Path(temp, "attachments")
    if os.environ.get("VAPOR_IOS_PREBUILT") == "1":
        xctestruns = sorted((root / "dist/ios-Debug/Build/Products").glob("*.xctestrun"))
        if len(xctestruns) != 1:
            sys.exit(f"Expected one prebuilt .xctestrun in dist/ios-Debug/Build/Products, found {len(xctestruns)}")
        cmd = ["xcodebuild", "-quiet", "-xctestrun", str(xctestruns[0]),
               "-destination", "id=" + phone, "-resultBundlePath", str(result),
               "-parallel-testing-enabled", "NO", *suites, "test-without-building"]
    else:
        cmd = ["xcodebuild", "-quiet", "-onlyUsePackageVersionsFromResolvedFile",
               "-project", "ios/VaporIOS.xcodeproj", "-scheme", "VaporIOS",
               "-destination", "id=" + phone, "-derivedDataPath", "dist/ios-Debug",
               "-resultBundlePath", str(result), "-parallel-testing-enabled", "NO",
               *suites, "ARCHS=arm64",
               "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO", "test"]
    attempt = subprocess.run(cmd, cwd=root)
    if attempt.returncode:
        if result.exists():
            summary = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "summary",
                                      "--path", result], capture_output=True, text=True)
            if summary.returncode == 0:
                for failure in json.loads(summary.stdout).get("testFailures", []):
                    print(failure.get("testName"), failure.get("failureText"), file=sys.stderr)
            if draft_recovery in selected:
                # Only the named synthetic failure checkpoint belongs in the
                # CI artifact. Preserve the original exit code if export fails.
                try:
                    export_checkpoints(result, images, ["ios-send-missing"], required=False)
                except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
                    print(f"Unable to export draft diagnostics: {error}", file=sys.stderr)
            shutil.move(result, output / f"failed-{journey}.xcresult")
        sys.exit(attempt.returncode)
    records = export_checkpoints(result, images, checkpoints)
    if journey in ("ci", "writing", "draft-recovery"):
        for field in ("prompt", "title"):
            label = f"ios-{field}-first-read"
            delayed = sum(a["suggestedHumanReadableName"].startswith(label) for a in records)
            print(f"Draft recovery: {delayed} delayed {field} readings")
