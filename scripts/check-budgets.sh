#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Code-enforced test-time and reducer hot-path budget gate for vaportown/vapor-mac (Linux CI).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Usage: check-budgets.sh [SUITE BUDGET_KEY]; defaults to VaporMacCoreTests and core_test_ms.
# Build the tests with warnings-as-errors first: the budget times only the test run.
swift build --package-path "$ROOT_DIR" --build-tests -Xswiftc -warnings-as-errors \
  --experimental-test-entry-point-path "$ROOT_DIR/scripts/LinuxBudgetMain.swift"
BIN_DIR="$(swift build --package-path "$ROOT_DIR" --show-bin-path)"

python3 "$ROOT_DIR/scripts/check-budgets.py" "$ROOT_DIR/budgets.json" "$BIN_DIR/VaporMacPackageTests.xctest" "$@"
