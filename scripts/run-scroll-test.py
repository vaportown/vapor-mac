#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Launch one optimized XCTest process with the verified SwiftPM framework."""

import os
from pathlib import Path
import subprocess
import sys


def run(products, selector):
    frameworks = products / "PackageFrameworks"
    if not (frameworks / "Sparkle.framework/Versions/B/Sparkle").is_file():
        raise SystemExit("Missing the pinned Sparkle framework for the Release scroll test.")
    # A bare XCTest bundle can lack the PackageFrameworks rpath on Xcode 26.
    # Resolve the active tool first so xcrun cannot strip the loader setting.
    xctest = subprocess.check_output(["xcrun", "--find", "xctest"], text=True, timeout=12).strip()
    subprocess.run([xctest, "-XCTest", selector, str(products / "VaporAppTests.xctest")],
                   env=dict(os.environ, DYLD_FRAMEWORK_PATH=str(frameworks)), check=True, timeout=150)


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(), sys.argv[2])
