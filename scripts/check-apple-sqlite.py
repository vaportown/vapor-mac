#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Check the shipped app's strong SQLite imports against Apple's SDK availability annotations."""
import argparse
import plistlib
import re
import subprocess
from pathlib import Path


# sqlite3_sourceid() from the bundled amalgamation in the pinned Rust SDK.
SQLITE_SOURCE_ID = b"2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76"


def has_bundled_engine(binary, arch):
    with subprocess.Popen(["/usr/bin/strings", "-arch", arch, "-n", str(len(SQLITE_SOURCE_ID)), binary],
                          stdout=subprocess.PIPE) as process:
        # Consume the entire stream so a tool error remains visible.
        present = False
        for line in process.stdout:
            if line.rstrip(b"\r\n") == SQLITE_SOURCE_ID:
                present = True
        if process.wait():
            raise ValueError(f"Could not inspect SQLite source identity in {binary.name} ({arch})")
        return present


def sqlite_imports(binary, arch):
    output = subprocess.check_output(["nm", "-arch", arch, "-um", binary], text=True)
    names = set()
    for line in output.splitlines():
        if not re.search(r"\(from libsqlite3(?:\.0)?\)$", line):
            continue
        fields = line.split()
        if "weak" in fields:
            continue
        symbol = re.search(r"\bexternal _([A-Za-z_][A-Za-z_0-9]*) \(from ", line)
        if symbol is None:
            raise ValueError(f"Unrecognized SQLite import in {binary.name} ({arch}): {line}")
        names.add(symbol.group(1))
    return sorted(names)


def version_tuple(value):
    if not re.fullmatch(r"\d+(?:\.\d+){0,2}", value):
        raise ValueError(f"Invalid Apple deployment version: {value}")
    return tuple((list(map(int, value.split("."))) + [0, 0])[:3])


def check_deployment(binary, arch, sdk, floor):
    platforms = {"macosx": "MACOS", "iphoneos": "IOS", "iphonesimulator": "IOSSIMULATOR"}
    load = subprocess.check_output(["vtool", "-arch", arch, "-show-build", binary], text=True)
    platform = re.findall(r"^\s*platform (\w+)", load, re.M)
    versions = re.findall(r"^\s*minos ([\d.]+)", load, re.M)
    if platform != [platforms[sdk]] or len(versions) != 1 or version_tuple(versions[0]) > version_tuple(floor):
        raise ValueError(f"Linked {binary.name} ({arch}) targets {platform}/{versions}, above or outside {sdk} {floor}")


def verify(app, sdk):
    mac = sdk == "macosx"
    root = app / "Contents" if mac else app
    with (root / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    floor = info["LSMinimumSystemVersion" if mac else "MinimumOSVersion"]
    supported = "14.0" if mac else "17.0"
    if version_tuple(floor) > version_tuple(supported):
        raise ValueError(f"Bundle requires {floor}, above the supported {sdk} {supported} floor")
    name = info["CFBundleExecutable"]
    if not re.fullmatch(r"\d+(?:\.\d+){0,2}", floor) or not name or Path(name).name != name:
        raise ValueError("Invalid deployment target or executable name in bundle")
    executable = (root / "MacOS" if mac else root) / name
    binaries = [executable]
    # Xcode can put the actual app code in a companion dylib in a Debug build.
    debug = executable.with_name(name + ".debug.dylib")
    if debug.is_file():
        binaries.append(debug)
    app_arches = set(subprocess.check_output(["lipo", "-archs", executable], text=True).split())
    verified_engine = set()
    for binary in binaries:
        arches = subprocess.check_output(["lipo", "-archs", binary], text=True).split()
        if not arches:
            raise ValueError(f"Missing Mach-O architecture in {binary.name}")
        for arch in arches:
            check_deployment(binary, arch, sdk, floor)
            if has_bundled_engine(binary, arch):
                verified_engine.add(arch)
            names = sqlite_imports(binary, arch)
            platform = "macos" if mac else "ios"
            target = f"{arch}-apple-{platform}{floor}" + ("-simulator" if sdk == "iphonesimulator" else "")
            if names:
                code = "#include <sqlite3.h>\nvoid check(void) {\n"
                code += "".join(f"    (void)&{symbol};\n" for symbol in names) + "}\n"
                subprocess.run(["xcrun", "--sdk", sdk, "clang", "-target", target,
                                "-Werror=unguarded-availability", "-fsyntax-only", "-x", "c", "-"],
                               input=code, text=True, check=True)
            print(f"{binary.name}: {len(names)} strong system SQLite imports checked for {target}", flush=True)
    if missing := app_arches - verified_engine:
        raise ValueError("Linked app lacks the pinned SQLite source identity on " + ", ".join(sorted(missing)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("sdk", choices=["macosx", "iphoneos", "iphonesimulator"])
    args = parser.parse_args()
    verify(args.app, args.sdk)
