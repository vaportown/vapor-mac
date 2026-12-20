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
filter="${2:-}"
measurement=false
case "$configuration:${filter%%/*}" in
  release:VaporAppTests.DisplayScrollTests|release:VaporAppTests.ReaderDisplayPassTests)
    measurement=true
    # Pass the define to SwiftPM's build tools only. No Debug hooks in the measured app.
    vapor_swift_test_build -c release --build-tests -Xbuild-tools-swiftc -DVAPOR_SCROLL_MEASUREMENT
    ;;
  *) vapor_swift_test_build -c "$configuration" --build-tests ;;
esac
# Resolve SwiftPM first so the notice check sees each dependency at its pinned commit.
python3 scripts/swift-notices.py --check
products="$(vapor_development_products -c "$configuration")"
test -s "$products/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
if [[ "$measurement" == true ]]; then
  python3 -IB scripts/run-scroll-test.py "$products" "$filter"
elif [[ -n "${2:-}" ]]; then
  suite="${2%%.*}"
  case "$suite" in VaporAppTests|VaporMLTests|VaporMacCoreTests|VaporMacSpeechTests|VaporMacComposeTests|VaporMacCaptureTests|VaporMacSpeechServiceTests|VaporSpeechXPCTests|VaporTabLinkTests) ;; *) echo "Unknown test bundle." >&2; exit 2 ;; esac
  python3 -IB scripts/run-xctest.py -XCTest "$2" "$products/$suite.xctest"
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
    cmd = [sys.executable, "-IB", "scripts/run-xctest.py", os.path.join(products, f"{suite}.xctest")]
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
  python3 -IB scripts/run-xctest.py "$products/VaporAppTests.xctest"
  # Keep the full-suite timing. Compare its first scroll with the same
  # window in a new process, away from views retained by earlier tests.
  if [[ "$configuration" == debug && "${GITHUB_ACTIONS:-}" == true && "${RUNNER_OS:-}" == macOS && -n "${VAPOR_SCROLL_RECEIPT:-}" ]]; then
    python3 -IB - "$products/VaporAppTests.xctest" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

target = Path(os.environ["VAPOR_SCROLL_RECEIPT"])
suite = json.loads(target.read_bytes())
if suite["eligible"]:
    with tempfile.TemporaryDirectory(dir=target.parent) as scratch:
        result = Path(scratch) / "scroll.json"
        test = "VaporAppTests.DisplayScrollTests/testVisibleSessionListAtDisplayRate"
        subprocess.run([sys.executable, "-IB", "scripts/run-xctest.py", "-XCTest", test, sys.argv[1]],
                       check=True, timeout=150,
                       env=dict(os.environ, VAPOR_SCROLL_RECEIPT=str(result)))
        suite["freshProcess"] = json.loads(result.read_bytes())
        result.write_text(json.dumps(suite, indent=2, sort_keys=True) + "\n")
        result.replace(target)
PY
    python3 -IB scripts/scroll-report.py --require-pair "$VAPOR_SCROLL_RECEIPT" \
      >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
  fi
fi
