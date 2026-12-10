#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Sync the pinned Settings artwork or check the shipping asset catalog offline."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / "Sources/VaporUI/Resources"
CATALOG = RESOURCES / "ModelVendors.xcassets"
INFO = {"version": 1, "author": "vapor"}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def sync(check):
    vendors = json.loads((RESOURCES / "model-vendor-icons.json").read_bytes())["vendors"]
    models = set()
    slugs = set()
    files = {CATALOG / "Contents.json": {"info": INFO}}
    images = {}
    for vendor in vendors:
        slug = vendor["id"]
        if slug in slugs or not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", slug):
            raise ValueError(f"Duplicate or invalid vendor ID: {slug}")
        slugs.add(slug)
        if not vendor["name"] or not vendor["models"] or not vendor["evidence"]:
            raise ValueError(f"Missing vendor name, model IDs, or publisher evidence: {slug}")
        for model in vendor["models"]:
            if model in models:
                raise ValueError(f"Multiple publishers for {model}")
            models.add(model)
        filename = vendor.get("file")
        if not filename:
            if not 1 <= len(vendor.get("initials", "")) <= 2:
                raise ValueError(f"Supply publisher initials or artwork for {slug}")
            continue
        if (Path(filename).name != filename or Path(filename).suffix not in {".svg", ".png"}
                or not vendor["source"].startswith("https://")
                or not re.fullmatch(r"[0-9a-f]{64}", vendor["sha256"])):
            raise ValueError(f"Invalid icon filename, source, or SHA-256: {slug}")
        appearance = vendor.get("appearance", "template")
        if appearance not in {"template", "original"}:
            raise ValueError(f"Invalid rendering intent: {appearance}")
        folder = CATALOG / f"model-vendor-{slug}.imageset"
        images[folder / filename] = vendor
        properties = {"template-rendering-intent": appearance}
        if filename.endswith(".svg"):
            properties["preserves-vector-representation"] = True
        files[folder / "Contents.json"] = {
            "info": INFO, "images": [{"filename": filename, "idiom": "universal"}],
            "properties": properties,
        }

    # Both speech models have separate, individually pinned manifests.
    inventory = json.loads((ROOT / "Sources/VaporML/Resources/model-catalog.json").read_bytes())
    difference = (set(inventory) | {"parakeet-ultra", "silero-vad", "parakeet-keywords"}) ^ models
    if difference:
        raise ValueError(f"Model IDs differ between Settings and the vendor registry: {sorted(difference)}")
    extra = {p for p in CATALOG.rglob("*") if p.is_file()} - files.keys() - images.keys()
    if extra:
        raise ValueError(f"Remove obsolete asset files: {sorted(str(p) for p in extra)}")

    for path, vendor in images.items():
        if path.is_file() and digest(path.read_bytes()) == vendor["sha256"]:
            continue
        if check:
            raise ValueError(f"Missing or changed artwork: {path.relative_to(ROOT)}")
        data = subprocess.check_output([
            "curl", "--fail", "--silent", "--show-error", "--location", "--max-time", "30",
            "--proto", "=https", "--proto-redir", "=https", vendor["source"],
        ])
        if digest(data) != vendor["sha256"]:
            raise ValueError(f"Upstream artwork differs from the pinned SHA-256: {vendor['id']}")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    for path, metadata in files.items():
        expected = (json.dumps(metadata, indent=2) + "\n").encode()
        if not path.is_file() or path.read_bytes() != expected:
            if check:
                raise ValueError(f"Run --sync to update {path.relative_to(ROOT)}")
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(expected)
    print(f"Verified artwork for {len(models)} models from {len(vendors)} publishers.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="verify checked-in files without a network connection")
    mode.add_argument("--sync", action="store_true", help="restore pinned assets and write catalog metadata")
    try:
        sync(parser.parse_args().check)
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")
