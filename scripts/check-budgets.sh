#!/usr/bin/env bash
# Code-enforced test-time and reducer hot-path budget gate for vaportown/vapor-mac (Linux CI).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Build the tests with warnings-as-errors first: core_test_ms times only the test run.
swift build --package-path "$ROOT_DIR" --build-tests -Xswiftc -warnings-as-errors
BIN_DIR="$(swift build --package-path "$ROOT_DIR" --show-bin-path)"

python3 "$ROOT_DIR/scripts/check-budgets.py" "$ROOT_DIR/budgets.json" "$BIN_DIR/VaporMacPackageTests.xctest"
