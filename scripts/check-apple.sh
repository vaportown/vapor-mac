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
vapor_swift_build -c "$configuration" --build-tests --disable-sandbox -Xswiftc -enable-testing
products="$(vapor_development_products -c "$configuration")"
test -s "$products/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
if [[ -n "${2:-}" ]]; then
  suite="${2%%.*}"
  case "$suite" in VaporAppTests|VaporMLTests|VaporMacCoreTests|VaporMacSpeechTests|VaporMacComposeTests|VaporMacCaptureTests|VaporMacSpeechServiceTests|VaporSpeechXPCTests) ;; *) echo "Unknown test bundle." >&2; exit 2 ;; esac
  xcrun xctest -XCTest "$2" "$products/$suite.xctest"
else
  for suite in VaporMacCoreTests VaporMacSpeechTests VaporMacComposeTests VaporMacCaptureTests VaporMacSpeechServiceTests VaporSpeechXPCTests VaporMLTests VaporAppTests; do
    xcrun xctest "$products/$suite.xctest"
  done
fi
