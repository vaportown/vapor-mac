#!/usr/bin/env bash
# Code-enforced test-time and reducer hot-path budget gate for vaportown/vapor-mac (Linux CI).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Build the tests with warnings-as-errors first: core_test_ms times only the test run.
swift build --package-path "$ROOT_DIR" --build-tests -Xswiftc -warnings-as-errors
BIN_DIR="$(swift build --package-path "$ROOT_DIR" --show-bin-path)"

rc=0
python3 "$ROOT_DIR/scripts/check-budgets.py" "$ROOT_DIR/budgets.json" "$BIN_DIR/VaporMacPackageTests.xctest" || rc=$?

# TEMPORARY A/B (removed before review): the previous measurement, on the same runner.
for _ in 1 2; do
  START_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
  swift test --package-path "$ROOT_DIR" --skip-build --filter VaporMacCoreTests 2>&1 | tee /dev/null | grep -E "PERF_METRIC|Executed .* tests" | tail -2
  END_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
  echo "AB previous method: $((END_MS - START_MS)) ms"
  START_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
  swift test --package-path "$ROOT_DIR" --skip-build --filter VaporMacCoreTests 2>&1 | tee "$(mktemp)"
  END_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
  echo "AB previous method, log streamed: $((END_MS - START_MS)) ms"
done
exit "$rc"
