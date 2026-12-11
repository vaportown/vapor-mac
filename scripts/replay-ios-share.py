#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Capture the actual share service, paired review and reopened editor on replay-ios.sh's device."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parent.parent
phone, output = sys.argv[1], Path(sys.argv[2])
with tempfile.TemporaryDirectory() as temp:
    result = Path(temp, "share.xcresult")
    images = Path(temp, "attachments")
    attempt = subprocess.run(["xcodebuild", "-quiet", "-onlyUsePackageVersionsFromResolvedFile",
                    "-project", "ios/VaporIOS.xcodeproj", "-scheme", "VaporIOS",
                    "-destination", "id=" + phone, "-derivedDataPath", "dist/ios-Debug",
                    "-resultBundlePath", result, "-parallel-testing-enabled", "NO",
                    "-only-testing:VaporIOSUITests/PromptShareTests", "ARCHS=arm64",
                    "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO", "test"], cwd=root)
    if attempt.returncode:
        if result.exists():
            summary = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "summary",
                                      "--path", result], capture_output=True, text=True)
            if summary.returncode == 0:
                for failure in json.loads(summary.stdout).get("testFailures", []):
                    print(failure.get("testName"), failure.get("failureText"), file=sys.stderr)
            shutil.move(result, output / "failed-share.xcresult")
        sys.exit(attempt.returncode)
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", result,
                    "--output-path", images], check=True)
    records = [a for test in json.loads((images / "manifest.json").read_text()) for a in test["attachments"]]
    for name in ("ios-share-extension", "ios-share-review", "ios-share-restored"):
        matches = [a for a in records if a["suggestedHumanReadableName"].startswith(name)]
        if len(matches) != 1:
            sys.exit("Expected one screenshot for " + name)
        source = images / matches[0]["exportedFileName"]
        with source.open("rb") as f:
            if f.read(8) != b"\x89PNG\r\n\x1a\n":
                sys.exit("Expected a PNG screenshot for " + name)
        shutil.copyfile(source, output / (name + ".png"))
