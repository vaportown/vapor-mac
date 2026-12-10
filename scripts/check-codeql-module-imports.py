# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Verify that Xcode consumed the same Swift modules the instrumented compiler emitted."""
import argparse
from pathlib import Path
import shlex


def verify(build):
    modules = {path.stem: path.resolve() for path in (build / "compiler-modules").glob("*.swiftmodule") if path.is_file()}
    if not {"VaporUI", "VaporMacCore", "VaporML"} <= modules.keys():
        raise ValueError("Missing compiler output for a shared shipping module")
    imports = {}
    for response in (build / "Build/Intermediates.noindex").rglob("*emit-module.d"):
        # The compiler writes a Make rule for the module and again for its documentation.
        # Only the module rule is needed. Parse escaped paths just as the compiler wrote them.
        for rule in response.read_text().splitlines():
            target, sep, prerequisites = rule.partition(" : ")
            if not sep or not target.endswith(".swiftmodule"):
                continue
            [target_path] = shlex.split(target)
            destination = Path(target_path)
            if modules.get(destination.stem) != destination.resolve():
                raise ValueError(f"Module was emitted outside the analysis directory: {destination}")
            dependencies = imports.setdefault(destination.stem, set())
            for token in shlex.split(prerequisites):
                path = Path(token)
                if path.suffix != ".swiftmodule":
                    continue
                name = path.parent.stem if path.parent.suffix == ".swiftmodule" else path.stem
                if name in modules:
                    if path.resolve() != modules[name]:
                        raise ValueError(f"{destination.stem} loaded a copy of {name}: {path}; expected {modules[name]}")
                    dependencies.add(name)
    if set(imports) != modules.keys():
        raise ValueError(f"Missing module dependency records for {sorted(modules.keys() - imports.keys())}")
    if not {"VaporML", "VaporMacCore"} <= imports["VaporUI"]:
        raise ValueError("Missing SwiftUI dependency evidence for VaporML or VaporMacCore")
    print(f"Verified {len(modules)} original Swift compiler outputs and {sum(map(len, imports.values()))} imports")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build", type=Path, help="the traced Xcode derived data path")
    verify(parser.parse_args().build)
