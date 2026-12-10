#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Compile the resolved MLX kernel sources when packaging a command-line SwiftPM build."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile


def run(*command):
    subprocess.run(command, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path, help="destination mlx-swift_Cmlx.bundle")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    package = root / ".build/checkouts/mlx-swift"
    pinned = next(pin for pin in json.loads((root / "Package.resolved").read_text())["pins"]
                  if pin["identity"] == "mlx-swift")["state"]["revision"]
    actual = subprocess.check_output(["git", "-C", package, "rev-parse", "HEAD"], text=True).strip()
    if actual != pinned:
        raise SystemExit("Resolve Package.swift before compiling MLX kernels.")
    sources = package / "Source/Cmlx/mlx-generated/metal"
    kernels = sorted(sources.rglob("*.metal"))
    if not kernels:
        raise SystemExit("No generated Metal kernels in pinned MLX checkout.")
    # Prefer the Xcode selected by the release runner or developer. A CLT-only selection
    # lacks metal; locate the installed Xcode in that case without altering xcode-select.
    if not os.environ.get("DEVELOPER_DIR"):
        selected = subprocess.check_output(["xcode-select","-p"], text=True).strip()
        if selected.endswith("/CommandLineTools") and Path("/Applications/Xcode.app").is_dir():
            os.environ["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    probe = subprocess.run(["xcrun","-sdk","macosx","metal","--version"], capture_output=True)
    if probe.returncode:
        if os.environ.get("GITHUB_ACTIONS") == "true":
            run("xcrun","xcodebuild","-downloadComponent","MetalToolchain")
        else:
            raise SystemExit("Apple's Metal Toolchain is required. Install it under Xcode Settings > Components.")
    destination = args.bundle / "Contents/Resources"
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="mlx-shaders-", dir=destination.parent) as temp:
        build = Path(temp)

        def compile_kernel(index_and_source):
            idx, source = index_and_source
            output = build / f"{idx}.air"
            run("xcrun","-sdk","macosx","metal","-x","metal","-fno-fast-math","-mmacosx-version-min=14.0",
                "-Wno-c++17-extensions","-Wno-c++20-extensions","-I",sources,"-c",source,"-o",output)
            return output

        with ThreadPoolExecutor(max_workers=2) as pool:
            objects = list(pool.map(compile_kernel,enumerate(kernels)))
        merged = build / "default.metallib"
        run("xcrun","-sdk","macosx","metallib",*objects,"-o",merged)
        os.replace(merged, destination / "default.metallib")
    with (args.bundle / "Contents/Info.plist").open("wb") as output:
        plistlib.dump({"CFBundleIdentifier":"org.swiftpm.mlx-swift.Cmlx","CFBundlePackageType":"BNDL",
                       "CFBundleName":"mlx-swift_Cmlx","CFBundleVersion":"1"},output)


if __name__ == "__main__":
    main()
