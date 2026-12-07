"""Check that CodeQL can follow returned values through a shared shipping Swift source."""
import argparse
import csv
from pathlib import Path
import subprocess
import tempfile


QUERY = Path(__file__).resolve().parents[1] / ".github/codeql/swift-semantic-coverage.ql"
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("codeql", help="path to the CodeQL executable from the analysis step")
    parser.add_argument("database", type=Path, help="finalized Swift CodeQL database")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="vapor-swift-semantics-") as scratch:
        result = Path(scratch) / "coverage.bqrs"
        csv_file = Path(scratch) / "coverage.csv"
        subprocess.run([args.codeql, "query", "run", str(QUERY), "--threads=2", "--ram=2048",
                        f"--database={args.database}", f"--output={result}"], check=True)
        subprocess.run([args.codeql, "bqrs", "decode", str(result), "--format=csv",
                        f"--output={csv_file}"], check=True)
        with csv_file.open(encoding="utf-8", newline="") as report:
            try:
                print(f"{SOURCE}: {verify(report)}")
            except (ValueError, csv.Error) as error:
                raise SystemExit(str(error)) from error


if __name__ == "__main__":
    main()
