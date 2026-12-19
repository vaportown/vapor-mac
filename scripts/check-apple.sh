#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Build XCTest bundles with the same Metal resources as the shipping executable.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
source scripts/apple-toolchain.sh
configuration="${1:-debug}"
case "$configuration" in debug|release) ;; *) echo "Expected debug or release." >&2; exit 2 ;; esac
vapor_swift_test_build -c "$configuration" --build-tests
# Resolve SwiftPM first so the notice check sees each dependency at its pinned commit.
python3 scripts/swift-notices.py --check
products="$(vapor_development_products -c "$configuration")"
test -s "$products/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
if [[ -n "${2:-}" ]]; then
  suite="${2%%.*}"
  case "$suite" in VaporAppTests|VaporMLTests|VaporMacCoreTests|VaporMacSpeechTests|VaporMacComposeTests|VaporMacCaptureTests|VaporMacSpeechServiceTests|VaporSpeechXPCTests|VaporTabLinkTests) ;; *) echo "Unknown test bundle." >&2; exit 2 ;; esac
  xcrun xctest -XCTest "$2" "$products/$suite.xctest"
else
  # Run isolated non-AppKit bundles concurrently, then run VaporAppTests uncontended.
  python3 - "$products" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os
import subprocess
import sys

products = sys.argv[1]
parallel_suites = [
    "VaporMacCoreTests",
    "VaporMacSpeechTests",
    "VaporMacComposeTests",
    "VaporMacCaptureTests",
    "VaporMacSpeechServiceTests",
    "VaporSpeechXPCTests",
    "VaporMLTests",
    "VaporTabLinkTests",
]

def run_suite(suite):
    cmd = ["xcrun", "xctest", os.path.join(products, f"{suite}.xctest")]
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    return suite, cmd, proc.returncode, proc.stdout

workers = min(3, len(parallel_suites), os.cpu_count() or 2)
with ThreadPoolExecutor(max_workers=workers) as pool:
    results = list(pool.map(run_suite, parallel_suites))

for suite, cmd, code, out in results:
    if out:
        sys.stdout.write(out)
        if not out.endswith("\n"):
            sys.stdout.write("\n")
    if code != 0:
        raise subprocess.CalledProcessError(code, cmd)
PY
  xcrun xctest "$products/VaporAppTests.xctest"
  if [ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_OS:-}" = macOS ] && [ -n "${VAPOR_SCROLL_RECEIPT:-}" ] && [ "$configuration" = debug ]; then
    python3 -IB scripts/probe-scroll-start.py "$products/VaporAppTests.xctest"
  fi
fi
