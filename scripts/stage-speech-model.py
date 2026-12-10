#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Stage a pinned speech conversion and its license notices for an immutable release."""
import argparse
import hashlib
import json
import re
from pathlib import Path
from typing import NamedTuple
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]


class Model(NamedTuple):
    name: str
    title: str
    repository: str
    revision: str
    license: str
    notice: Path
    cards: tuple[tuple[str, str, int, str], ...]

    @property
    def tag(self):
        return f"speech-{self.name}-{self.revision}"


PARAKEET = Model("parakeet-ultra", "Parakeet Ultra speech model", "FluidInference/parakeet-ultra-coreml",
                 "95eaa59a39d4394f047a4dc5cce480388a60d1b6", "CC-BY-4.0", ROOT / "release/speech/NOTICE.md", (
    ("MOONDREAM.md", "https://huggingface.co/moondream/parakeet-ultra/resolve/73175eb7aeb0d82f1e2a6b53b3aabc10a90bcd0b/README.md",
     6433, "d4a8b60c83df734ea0373931ba9548f07bdcbab683d19c7f5777a6a83f0971c8"),
    ("NVIDIA.md", "https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3/resolve/541d1f99c6b0c3cd0b11a95167540bb8edefd82b/README.md",
     42888, "7a4306a43f395e3a716e77f1d81c03db18a0a355d7b566bb1d6307213ba0302b"),
))
SILERO = Model("silero-vad", "Silero voice activity model", "FluidInference/silero-vad-coreml",
               "b419383c55c110e2c9271fa6ee0ea83d03c70d96", "MIT", ROOT / "release/speech/silero-vad/NOTICE.md", (
    ("ONNX-README.md", "https://huggingface.co/onnx-community/silero-vad/resolve/e71cae966052b992a7eca6b17738916ce0eca4ec/README.md",
     59, "394ac7912169c60fa95cc6c33c615f78368749f0f305b6cb43058a28233cf00a"),
    ("ONNX-LICENSE.txt", "https://huggingface.co/onnx-community/silero-vad/resolve/e71cae966052b992a7eca6b17738916ce0eca4ec/LICENSE",
     1075, "2e63e9a38b6e8fc0c7bc37ce174caca1862870856c6daf5697cfb785e925520b"),
))
KEYWORDS = Model("parakeet-keywords", "Parakeet English keyword model", "FluidInference/parakeet-ctc-110m-coreml",
                 "accdafd8cf8a2ff1cabe3c11e54416b405d409aa", "CC-BY-4.0 AND Apache-2.0",
                 ROOT / "release/speech/parakeet-keywords/NOTICE.md", ())
MODELS = {model.name: model for model in (PARAKEET, SILERO, KEYWORDS)}
SOURCE_OVERRIDES = {
    ("silero-vad", "LICENSE.txt"): "https://raw.githubusercontent.com/snakers4/silero-vad/7e30209a3e901f9842f81b225f3e93d8199902b1/LICENSE",
    ("parakeet-keywords", "NVIDIA.md"): "https://huggingface.co/nvidia/parakeet-tdt_ctc-110m/resolve/431a349f3051ab85c22b9b7a2741b5fe77065665/README.md",
}


def parakeet_files():
    # Refuse a changed native model or a line the pinned inventory cannot read.
    source = (ROOT / "Sources/VaporML/ParakeetArtifacts.swift").read_text()
    if f'static let model = "{PARAKEET.repository}@{PARAKEET.revision}"' not in source:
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


def inventory(model=PARAKEET):
    if model == PARAKEET:
        return parakeet_files()
    manifest = json.loads((ROOT / "Sources/VaporML/Resources" / f"{model.name}.json").read_text())
    if manifest["repository"] != model.repository or manifest["revision"] != model.revision:
        raise ValueError("The native model revision differs from its publisher")
    entries = []
    for file in manifest["files"]:
        path = file["path"]
        if (not re.fullmatch(r"[A-Za-z0-9._/-]+", path) or any(part in ("", ".", "..") for part in path.split("/"))
                or not 0 < file["bytes"] < 2**31 or not re.fullmatch(r"[a-f0-9]{64}", file["sha256"])):
            raise ValueError("Invalid native model manifest entry")
        name = path.replace("/", "--")
        if file["url"] != f"https://github.com/vaportown/vapor-mac/releases/download/{model.tag}/{name}":
            raise ValueError("Unexpected native model download source")
        entries.append(dict(path=path, bytes=file["bytes"], sha256=file["sha256"], asset=name))
    count = {SILERO.name: 7, KEYWORDS.name: 16}[model.name]
    if len(entries) != count or len({f["asset"].lower() for f in entries}) != count:
        raise ValueError("Unexpected native model files")
    return entries


def manifest_bytes(files, model=PARAKEET):
    manifest = {"repository": model.repository, "revision": model.revision, "license": model.license, "files": files}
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


def fetch(root, path, model):
    if root is not None:
        return (root / path).open("rb")
    if model == KEYWORDS and path in ("CC-BY-4.0.txt", "Apache-2.0.txt"):
        return (model.notice.parent / path).open("rb")
    source = SOURCE_OVERRIDES.get((model.name, path), f"https://huggingface.co/{model.repository}/resolve/{model.revision}/{path}")
    return urlopen(source, timeout=90)


def stage(destination, local=None, model=PARAKEET):
    destination.mkdir(parents=True, exist_ok=True)
    if any(destination.iterdir()):
        raise ValueError("Staging requires an empty directory")
    files = inventory(model)
    for entry in files:
        with fetch(local, entry["path"], model) as source:
            copy_verified(source, destination / entry["asset"], entry["bytes"], entry["sha256"])
    for name, url, size, digest in model.cards:
        with urlopen(url, timeout=90) as source:
            copy_verified(source, destination / name, size, digest)
    (destination / "NOTICE.md").write_bytes(model.notice.read_bytes())
    (destination / "model.json").write_bytes(manifest_bytes(files, model))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--from-directory", type=Path, help="read the pinned model from a local verified install")
    parser.add_argument("--model", choices=MODELS, default=PARAKEET.name)
    args = parser.parse_args()
    stage(args.destination, args.from_directory, MODELS[args.model])
