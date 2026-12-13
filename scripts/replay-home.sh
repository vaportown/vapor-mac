#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Real native views, rendered offscreen with activation prohibited.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${VLINT_WALK_DIR:-$ROOT_DIR/dist/home-journey}"
mkdir -p "$OUT_DIR"
binary="${1:-}"
if [[ -z "$binary" ]]; then
  source "$ROOT_DIR/scripts/apple-toolchain.sh"
  vapor_swift_build --package-path "$ROOT_DIR" -c debug --disable-sandbox
  PRODUCT_DIR="$(vapor_development_products --package-path "$ROOT_DIR" -c debug)"
  binary="$PRODUCT_DIR/Vapor"
fi
VAPOR_DAEMON_URL="http://127.0.0.1:7845" \
VAPOR_BROWSER_URL="http://127.0.0.1:7846" \
VAPOR_MAC_LOG_PATH="$OUT_DIR/vapor-mac.jsonl" \
VAPOR_MAC_STATE_PATH="$OUT_DIR/vapor-mac-state.json" \
VAPOR_MAC_MARKS_PATH="$OUT_DIR/session-marks.json" \
  "$binary" --render-snapshots "$OUT_DIR"
