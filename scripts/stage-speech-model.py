#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Stage the same public, licensed Parakeet bytes the native client already verifies."""
import argparse
import hashlib
import json
import re
from pathlib import Path
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = "FluidInference/parakeet-ultra-coreml"
REVISION = "95eaa59a39d4394f047a4dc5cce480388a60d1b6"
TAG = f"speech-parakeet-ultra-{REVISION}"
CARDS = [
    ("MOONDREAM.md", "moondream/parakeet-ultra", "73175eb7aeb0d82f1e2a6b53b3aabc10a90bcd0b", 6433,
     "d4a8b60c83df734ea0373931ba9548f07bdcbab683d19c7f5777a6a83f0971c8"),
    ("NVIDIA.md", "nvidia/parakeet-tdt-0.6b-v3", "541d1f99c6b0c3cd0b11a95167540bb8edefd82b", 42888,
     "7a4306a43f395e3a716e77f1d81c03db18a0a355d7b566bb1d6307213ba0302b"),
]


def inventory():
    # Refuse a changed native model or a line the pinned inventory cannot read.
    source = (ROOT / "Sources/VaporML/ParakeetArtifacts.swift").read_text()
    if f'static let model = "{REPOSITORY}@{REVISION}"' not in source:
        raise ValueError("The native Parakeet revision has changed")
    lines = source.split("static let files: [File] = [", 1)[1].split("]", 1)[0].strip().splitlines()
    files = []
    for line in lines:
        match = re.fullmatch(r'File\(path: "([A-Za-z0-9._/-]+)", bytes: (\d+), sha256: "([a-f0-9]{64})"\),', line.strip())
        if not match:
            raise ValueError("Unrecognized native model manifest entry")
        name, size, digest = match.groups()
        if any(part in ("", ".", "..") for part in name.split("/")) or not 0 < int(size) < 2**31:
            raise ValueError("Invalid model path or asset length")
        files.append(dict(path=name, bytes=int(size), sha256=digest, asset=name.replace("/", "--")))
    if len(files) != 19 or len({f["asset"].lower() for f in files}) != len(files):
        raise ValueError("Unexpected model file set")
    return files


def manifest_bytes(files):
    manifest = {"repository": REPOSITORY, "revision": REVISION, "license": "CC-BY-4.0", "files": files}
    return (json.dumps(manifest, indent=2) + "\n").encode()


def copy_verified(source, destination, size, expected):
    digest = hashlib.sha256()
    seen = 0
    with destination.open("xb") as output:
        while chunk := source.read(min(1024 * 1024, size - seen + 1)):
            seen += len(chunk)
            if seen > size:
                raise ValueError(f"Oversized upstream file for {destination.name}")
            digest.update(chunk)
            output.write(chunk)
    if seen != size or digest.hexdigest() != expected:
        raise ValueError(f"Upstream content differs from its pin for {destination.name}")


def fetch(root, path, revision, repository):
    if root is not None:
        return (root / path).open("rb")
    return urlopen(f"https://huggingface.co/{repository}/resolve/{revision}/{path}", timeout=90)


def stage(destination, local=None):
    destination.mkdir(parents=True, exist_ok=True)
    if any(destination.iterdir()):
        raise ValueError("Staging requires an empty directory")
    files = inventory()
    for entry in files:
        with fetch(local, entry["path"], REVISION, REPOSITORY) as source:
            copy_verified(source, destination / entry["asset"], entry["bytes"], entry["sha256"])
    for name, repository, revision, size, digest in CARDS:
        with fetch(None, "README.md", revision, repository) as source:
            copy_verified(source, destination / name, size, digest)
    (destination / "NOTICE.md").write_bytes((ROOT / "release/speech/NOTICE.md").read_bytes())
    (destination / "model.json").write_bytes(manifest_bytes(files))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--from-directory", type=Path, help="read the pinned model from a local verified install")
    args = parser.parse_args()
    stage(args.destination, args.from_directory)
