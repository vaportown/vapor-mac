#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Verify that every non-system dependency reachable from the Mac executable ships in its app."""
from pathlib import Path
import plistlib
import subprocess
import sys


LOAD = {"LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_LOAD_UPWARD_DYLIB", "LC_REEXPORT_DYLIB", "LC_LAZY_LOAD_DYLIB"}


def system(path):
    parts = Path(path).parts
    return ".." not in parts and (parts[:3] == ("/", "usr", "lib") or parts[:3] == ("/", "System", "Library"))


def commands(binary, arch):
    output = subprocess.check_output(["otool", "-arch", arch, "-l", binary], text=True)
    kind = None
    for line in output.splitlines():
        fields = line.strip().split(maxsplit=1)
        if len(fields) != 2:
            continue
        key, value = fields
        if key == "cmd":
            kind = value
        elif (key == "name" and kind in LOAD) or (key == "path" and kind == "LC_RPATH"):
            yield kind, value.rsplit(" (offset ", 1)[0]


def verify(app):
    app = Path(app).resolve(strict=True)
    with (app / "Contents/Info.plist").open("rb") as f:
        name = plistlib.load(f)["CFBundleExecutable"]
    if not name or Path(name).name != name:
        raise ValueError("Invalid bundle executable name")
    executable = (app / "Contents/MacOS" / name).resolve(strict=True)
    if not executable.is_relative_to(app):
        raise ValueError("Main executable escapes its bundle")
    arches = subprocess.check_output(["lipo", "-archs", executable], text=True).split()
    if not arches:
        raise ValueError("Missing Mach-O executable architecture")

    def inside(path):
        resolved = path.resolve()
        if not resolved.is_relative_to(app):
            raise ValueError(f"Application dependency escapes the installed bundle: {path}")
        return resolved

    for arch in arches:
        pending, seen = [(executable, ())], set()
        while pending:
            binary, inherited = pending.pop()
            if binary in seen:
                continue
            seen.add(binary)
            if arch not in subprocess.check_output(["lipo", "-archs", binary], text=True).split():
                raise ValueError(f"{binary.name} lacks required {arch} architecture")
            def expand(name):
                token, _, rest = name.partition("/")
                if token == "@loader_path":
                    return inside(binary.parent / rest)
                if token == "@executable_path":
                    return inside(executable.parent / rest)
                raise ValueError(f"{binary.name} depends on external path {name}")
            records = list(commands(binary, arch))
            rpaths = tuple(expand(name) for kind, name in records if kind == "LC_RPATH" and not system(name)) + inherited
            for kind, name in records:
                if kind == "LC_RPATH" or system(name):
                    continue
                if name.startswith("@rpath/"):
                    relative = name.removeprefix("@rpath/")
                    target = next((path for root in rpaths if (path := inside(root / relative)).is_file()), None)
                else:
                    target = expand(name)
                if target is None or not target.is_file():
                    raise ValueError(f"{binary.name} requires missing bundled dependency {name} ({arch})")
                pending.append((target, rpaths))
        print(f"Verified {len(seen)} reachable Mach-O images for {arch} using only bundled and macOS system paths.")


if __name__ == "__main__":
    verify(sys.argv[1])
