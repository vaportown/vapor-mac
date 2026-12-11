#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Collect distribution notices from the exact SwiftPM sources linked by the Apple apps."""
import argparse
from collections import defaultdict
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "Resources/Builtins/VaporSwift-NOTICES.txt"


def collect():
    checkouts = {path.name.lower(): path for path in (ROOT / ".build/checkouts").iterdir()}
    pins = json.loads((ROOT / "Package.resolved").read_text())["pins"]
    documents = defaultdict(list)
    for pin in sorted(pins, key=lambda item: item["identity"]):
        checkout = checkouts[pin["identity"]]
        revision = subprocess.check_output(["git", "-C", checkout, "rev-parse", "HEAD"], text=True).strip()
        if revision != pin["state"]["revision"]:
            raise SystemExit(f"Resolve {pin['identity']} at its pinned revision before collecting notices")
        dirs = [checkout]
        if pin["identity"] == "mlx-swift":
            dirs += [checkout / "Source/Cmlx" / name for name in ("fmt", "json", "metal-cpp", "mlx", "mlx-c")]
        if pin["identity"] == "vapor-ui":
            dirs.append(checkout / "Sources/VaporUITokens/Resources/Plex")
        for directory in dirs:
            licenses = sorted(path for path in directory.iterdir() if path.is_file()
                              and path.name.upper().split(".")[0] in ("COPYING", "LICENCE", "LICENSE", "NOTICE"))
            if not licenses:
                raise SystemExit(f"No distribution notice in {directory}")
            for license_file in licenses:
                text = "\n".join(line.rstrip() for line in license_file.read_text().splitlines()).strip()
                documents[text].append(f"{pin['identity']} {revision} / {license_file.relative_to(checkout)}")
    return "Vapor Apple dependency notices\n\n" + "\n\n".join(
        "\n".join(sources) + "\n\n" + text for text, sources in documents.items()) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    expected = collect()
    if args.check:
        if expected != OUT.read_text():
            raise SystemExit("Regenerate notices with python3 scripts/swift-notices.py")
    else:
        OUT.write_text(expected)
