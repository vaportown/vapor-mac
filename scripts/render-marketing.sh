#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

# Product screenshots from the real SwiftUI views, offscreen:
#   bash scripts/render-marketing.sh
# Writes docs/images/*.png (override with OUT_DIR). No window opens and no daemon is contacted.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/docs/images}"
LOG_DIR="$(mktemp -d)"
trap 'rm -rf "$LOG_DIR"' EXIT
mkdir -p "$OUT_DIR"
source "$ROOT_DIR/scripts/apple-toolchain.sh"
# Match the test replays so the demo can reuse the same build and jobs limit.
vapor_swift_test_build -c debug
PRODUCT_DIR="$(vapor_development_products --package-path "$ROOT_DIR")"
VAPOR_MAC_LOG_PATH="$LOG_DIR/vapor-mac.jsonl" \
VAPOR_MAC_STATE_PATH="$LOG_DIR/vapor-mac-state.json" \
VAPOR_MAC_MARKS_PATH="$LOG_DIR/session-marks.json" \
  "$PRODUCT_DIR/VaporCompanionFixture" --render-marketing "$OUT_DIR"
