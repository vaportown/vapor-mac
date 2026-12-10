#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Reject helpers that predate visible handoff completion and the fixed footer."""
from __future__ import annotations

import os
import pathlib
import plistlib
import re
import sys

MINIMUM_VERSION = (0, 3, 3)


def verify(app: pathlib.Path) -> None:
    try:
        with (app / "Contents/Info.plist").open("rb") as source:
            info = plistlib.load(source)
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise ValueError(f"Cannot read VaporBrowser metadata at {app}: {error}") from error
    if not isinstance(info, dict):
        raise ValueError(f"Expected a VaporBrowser metadata dictionary at {app}.")
    if info.get("CFBundleIdentifier") != "town.vapor.browser" or info.get("CFBundleExecutable") != "vapor-browser":
        raise ValueError(f"Expected VaporBrowser.app (town.vapor.browser) at {app}.")
    executable = app / "Contents/MacOS/vapor-browser"
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise ValueError(f"VaporBrowser executable is missing or not executable at {app}.")
    raw_version = info.get("CFBundleShortVersionString", "")
    stable = re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?", str(raw_version))
    if stable is None or tuple(map(int, stable.groups())) < MINIMUM_VERSION:
        raise ValueError(f"VaporBrowser {raw_version!r} at {app} is unsupported. Use stable VaporBrowser 0.3.3 or newer with visible handoff completion.")


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: verify-browser-helper.py VaporBrowser.app", file=sys.stderr)
        return 2
    try:
        verify(pathlib.Path(sys.argv[1]))
    except ValueError as error:
        print(f"error: {error} Supply a verified release with --browser-app PATH.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
