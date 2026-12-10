#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Verify bundling preserved every admitted Browser file, mode and link target."""
import hashlib
import os
from pathlib import Path
import stat
import sys


def manifest(app):
    if not app.is_dir() or app.is_symlink():
        raise ValueError("Browser app must be a physical directory")
    entries = {".": ("directory", stat.S_IMODE(app.stat().st_mode))}
    for path in sorted(app.rglob("*")):
        name = path.relative_to(app).as_posix()
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            entries[name] = ("link", os.readlink(path))
        elif stat.S_ISDIR(mode):
            entries[name] = ("directory", stat.S_IMODE(mode))
        elif stat.S_ISREG(mode):
            digest = hashlib.sha256()
            with path.open("rb") as source:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    digest.update(chunk)
            entries[name] = ("file", stat.S_IMODE(mode), digest.hexdigest())
        else:
            raise ValueError("Browser app contains a non-file member")
    if "Contents/MacOS/vapor-browser" not in entries or "Contents/_CodeSignature/CodeResources" not in entries:
        raise ValueError("Browser app has no signed executable contents")
    return entries


def verify(source, embedded):
    if manifest(source) != manifest(embedded):
        raise ValueError("Embedded Browser differs from the admitted app's files, modes or links")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: verify-embedded-browser.py ADMITTED_APP EMBEDDED_APP")
    verify(Path(sys.argv[1]), Path(sys.argv[2]))
    print("Embedded Browser exactly preserves admitted files, modes and link targets.")
