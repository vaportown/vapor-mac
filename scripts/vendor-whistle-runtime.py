#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Rebuild the vendored Whistle CPU runtime on Apple silicon from hash-pinned inputs."""
import argparse
import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1] / "Vendor" / "WhistleRuntime" / "generated"
WASM = "https://huggingface.co/Cactus-Compute/cactus/resolve/d5ad8824d2f5305114f9b2eceb1e7c682b4edfc1/releases/4.2.2/wasm/cactus.wasm"
SIMDE = "71fd833d9666141edcd1d3c109a80e228303d8d7"
INPUTS = {
    "cactus.wasm": (WASM, "97e7cd983709da956bd9a9baf53ca452d4c82c78a128ca04ec5676310e554b39"),
    "wabt.tgz": ("https://github.com/WebAssembly/wabt/releases/download/1.0.42/wabt-1.0.42-macos-arm64.tar.gz",
                 "3f654779b436c628db3ca4323c51538815f5fbc887a6d5f3bb1c18d36281e240"),
    "simde.tgz": (f"https://codeload.github.com/simd-everywhere/simde/tar.gz/{SIMDE}",
                  "72b2c14a487560b7eb203795f2c2fead5c7499662e639944cca2a9bb19f09029"),
}


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError("upstream allocation code changed")
    return text.replace(old, new)


def generate(work, cache):
    for name, (url, digest) in INPUTS.items():
        dest = work / name
        if cache:
            shutil.copyfile(cache / name, dest)
        else:
            with urllib.request.urlopen(url) as src, dest.open("wb") as out:
                shutil.copyfileobj(src, out)
        if hashlib.sha256(dest.read_bytes()).hexdigest() != digest:
            raise ValueError(f"unexpected digest for {name}")
        if name.endswith(".tgz"):
            # Only these verified upstream release archives are extracted.
            with tarfile.open(dest) as archive:
                archive.extractall(work, filter="data")
    wabt = work / "wabt-1.0.42"
    subprocess.run([wabt / "bin/wasm2c", "--num-outputs", "8", "cactus.wasm", "-o", "engine.c"],
                   check=True, cwd=work)
    output = work / "generated"
    output.mkdir()
    for source in sorted(work.glob("engine*")) + sorted((wabt / "share/wabt/wasm2c").iterdir()):
        shutil.copyfile(source, output / source.name)
    for name in ["wasm-rt.h", "wasm-rt-exceptions.h"]:
        shutil.copyfile(wabt / "include" / name, output / name)
    # An allocation failure during instantiation must unwind to the host.
    helper = output / "wasm-rt-mem-impl-helper.inc"
    helper.write_text(replace_once(helper.read_text(), "if (byte_length != 0 && !memory->data) {\n    abort();",
        "if (byte_length != 0 && !memory->data) {\n    wasm_rt_trap(WASM_RT_TRAP_EXHAUSTION);"))
    helper = output / "wasm-rt-impl-tableops.inc"
    allocation = "table->data = calloc(table->size, sizeof(WASM_RT_TABLE_ELEMENT_TYPE));"
    helper.write_text(replace_once(helper.read_text(), allocation,
        allocation + "\n  if (table->size && !table->data) wasm_rt_trap(WASM_RT_TRAP_EXHAUSTION);"))
    # Include only the transitive, quoted SIMD headers the Apple targets use.
    simde = (work / f"simde-{SIMDE}").resolve()
    pending = [simde / "simde/wasm/simd128.h"]
    while pending:
        file = pending.pop().resolve()
        target = output / file.relative_to(simde)
        if target.exists():
            continue
        target.parent.mkdir(exist_ok=True, parents=True)
        shutil.copyfile(file, target)
        for include in re.findall(r'^\s*#\s*include\s+"([^"]+)"', file.read_text(), re.M):
            candidate = file.parent / include
            if candidate.is_file():
                pending.append(candidate)
    for file in output.rglob("*"):
        if file.is_file():
            file.write_text("\n".join(line.rstrip() for line in file.read_text().splitlines()).rstrip() + "\n")
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, help="directory containing the three pinned downloads")
    parser.add_argument("--check", action="store_true", help="byte-compare all files without modifying the tree")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        output = generate(Path(directory), args.cache)
        files = {p.relative_to(output): p for p in output.rglob("*") if p.is_file()}
        existing = {p.relative_to(ROOT) for p in ROOT.rglob("*") if p.is_file()}
        if existing - files.keys():
            raise ValueError("unexpected files in generated source")
        for relative, source in files.items():
            dest = ROOT / relative
            if args.check:
                if not dest.exists() or source.read_bytes() != dest.read_bytes():
                    raise ValueError(f"generated source mismatch: {relative}")
            else:
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, dest)


if __name__ == "__main__":
    main()
