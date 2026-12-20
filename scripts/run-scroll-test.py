#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Launch one optimized XCTest process with the verified SwiftPM framework."""

from pathlib import Path
import runpy
import subprocess
import sys


def run(products, selector):
    frameworks = products / "PackageFrameworks"
    if not (frameworks / "Sparkle.framework/Versions/B/Sparkle").is_file():
        raise SystemExit("Missing the pinned Sparkle framework for the Release scroll test.")
    bundle = products / "VaporAppTests.xctest"
    env = runpy.run_path(str(Path(__file__).with_name("run-xctest.py")))["test_environment"](bundle)
    # A bare XCTest bundle can lack the PackageFrameworks rpath on Xcode 26.
    # Resolve the active tool first so xcrun cannot strip the loader setting.
    xctest = subprocess.check_output(["xcrun", "--find", "xctest"], env=env, text=True, timeout=12).strip()
    subprocess.run([xctest, "-XCTest", selector, str(bundle)],
                   env=dict(env, DYLD_FRAMEWORK_PATH=str(frameworks)), check=True, timeout=150)


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(), sys.argv[2])
