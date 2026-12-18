#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Run the full Cumulus suite and the phone journey edits against this checkout."""

import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent.parent
CASES = ROOT / "scripts/fixtures/iphone-journey-mutations.json"


def main():
    # Keep the existing suite whole. Each extra edited map costs thousands of
    # decoded values, so run the new phone cases as individual in-memory probes.
    subprocess.run(["cumulus", "test"], cwd=ROOT, check=True, timeout=120)
    cases = json.loads(CASES.read_bytes())
    if not cases:
        raise ValueError("Missing iPhone journey cases")
    for name, case in cases.items():
        result = subprocess.run(
            ["cumulus", "probe", case["path"], "--pointer", case["pointer"],
             "--value", json.dumps(case["value"]), "--json"],
            cwd=ROOT, check=True, stdout=subprocess.PIPE, timeout=12,
        )
        report = json.loads(result.stdout)
        if (report["path"] != case["path"] or report["source"] != case["expect"]
                or report["affected"] != case["expect"] or report["broken"] != case["expectBroken"]):
            raise ValueError(f"{name} changed the wrong claims: {report}")
    print(f"{len(cases)} iPhone journey probes passed")


if __name__ == "__main__":
    main()
