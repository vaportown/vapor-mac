# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Check source ownership, parameter identity and a real cross-module value in a Swift product graph."""
import argparse
import csv
from pathlib import Path
import subprocess
import tempfile


QUERIES = Path(__file__).resolve().parents[1] / ".github/codeql"
SOURCE = "Sources/VaporMacCore/AccountHelpers.swift"


def verify(report):
    rows = list(csv.reader(report, strict=True))
    columns = ["source", "returns", "attached", "directReturns", "directInFlow", "ambiguous"]
    if len(rows) != 2 or rows[0] != columns or len(rows[1]) != len(columns) or rows[1][0] != SOURCE:
        raise ValueError(f"Expected one Swift semantic coverage row for {SOURCE}")

    returns, attached, direct, in_flow, ambiguous = map(int, rows[1][1:])
    counts = (f"{returns} returns, {attached} attached, {in_flow} of {direct} direct returns in data flow, "
              f"{ambiguous} ambiguous parents")
    if returns != attached or not 0 < in_flow <= direct <= returns or ambiguous != 0:
        raise ValueError(f"Incomplete Swift semantic coverage for {SOURCE}: {counts}")
    return counts


def verify_parameters(report, platform):
    reader = csv.DictReader(report, strict=True)
    if reader.fieldnames != ["component", "bodies", "positions", "duplicatePositions", "duplicateSelf"]:
        raise ValueError("Unexpected parameter identity fields")
    expected = {"VaporMacCore", "VaporCoreBindings", "VaporUI", "VaporML",
                "VaporIOS" if platform == "iphoneos" else "VaporApp"}
    seen = set()
    for row in reader:
        component = row["component"]
        if component in seen or component not in expected:
            raise ValueError(f"Unexpected or duplicate Swift component: {component}")
        seen.add(component)
        bodies, positions, duplicates, selves = (int(row[k]) for k in reader.fieldnames[1:])
        print(f"{component}: {bodies} source function bodies, {positions} formal parameter positions")
        if bodies < 1 or positions < 1 or duplicates != 0 or selves != 0:
            raise ValueError(f"{component}: {duplicates} ambiguous argument positions, {selves} ambiguous self parameters")
    if seen != expected:
        raise ValueError(f"Missing Swift component: {sorted(expected - seen)}")


def verify_flow(report):
    rows = csv.reader(report, strict=True)
    if next(rows, None) != ["callerLine", "calleeLine"]:
        raise ValueError("Unexpected Swift UI to Core flow fields")
    sites = [(int(caller), int(callee)) for caller, callee in rows]
    if not sites or any(min(site) <= 0 for site in sites):
        raise ValueError("No source-backed flow from the UI session timestamp to its formatter")
    print(f"Followed the UI session timestamp into its Core formatter at {len(sites)} source pairs")


def run_query(codeql, database, scratch, name):
    result = scratch / f"{name}.bqrs"
    csv_file = result.with_suffix(".csv")
    subprocess.run([codeql, "query", "run", str(QUERIES / f"{name}.ql"), "--threads=2", "--ram=2048",
                    f"--database={database}", f"--output={result}"], check=True)
    subprocess.run([codeql, "bqrs", "decode", str(result), "--format=csv", f"--output={csv_file}"], check=True)
    return csv_file


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("codeql", help="path to the CodeQL executable from the analysis step")
    parser.add_argument("database", type=Path, help="finalized Swift CodeQL database")
    parser.add_argument("platform", choices=["macos", "iphoneos"])
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="vapor-swift-semantics-") as directory:
        def query(name):
            return run_query(args.codeql, args.database, Path(directory), name).open(encoding="utf-8", newline="")

        with query("swift-semantic-coverage") as report:
            print(f"{SOURCE}: {verify(report)}")
        with query("swift-parameter-identity") as report:
            verify_parameters(report, args.platform)
        with query("swift-ui-core-flow") as report:
            verify_flow(report)


if __name__ == "__main__":
    main()
