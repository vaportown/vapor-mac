#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Run the Cumulus suite and individual journey edits against this checkout."""

import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent.parent
CASES = ROOT / "scripts/fixtures/iphone-journey-mutations.json"
DOCUMENT_CASES = ROOT / "scripts/fixtures/journey-document-mutations.json"


def main():
    # Map edits can exhaust the shared JSON and quote-search budgets. Give
    # each of these edits its own probe without changing the registered map.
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
    documents = json.loads(DOCUMENT_CASES.read_bytes())
    if not documents:
        raise ValueError("Missing journey document cases")
    for name, case in documents.items():
        if case["kind"] != "document":
            raise ValueError(f"{name} must test a document edit")
        expected = case["expect"]
        # Exit 1 means no claims reopened. A quiet control must still produce
        # a valid report with no source, document, or broken claim.
        result = subprocess.run(
            ["cumulus", "probe", case["path"], "--before", case["before"], "--after", case["after"], "--json"],
            cwd=ROOT, check=False, stdout=subprocess.PIPE, timeout=12,
        )
        if result.returncode != (0 if expected else 1):
            raise ValueError(f"{name} returned unexpected probe status {result.returncode}")
        report = json.loads(result.stdout)
        if (report["path"] != case["path"] or report["source"] != case.get("expectSource", [])
                or report["document"] != expected or report["affected"] != expected or report["broken"]):
            raise ValueError(f"{name} changed the wrong claims: {report}")
    print(f"{len(documents)} journey document probes passed")


if __name__ == "__main__":
    main()
