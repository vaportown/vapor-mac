#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Run on the hosted macOS runner with a WindowServer, never on the owner's active screen.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
OUT_DIR="${VLINT_WALK_DIR:-$ROOT_DIR/dist/menu-bar-journey}"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
binary="${1:-}"
if [[ -z "$binary" ]]; then
  source scripts/apple-toolchain.sh
  vapor_swift_build --package-path "$ROOT_DIR" -c debug --disable-sandbox
  products="$(vapor_development_products --package-path "$ROOT_DIR" -c debug)"
  binary="$products/Vapor"
fi

# Each replay gets a separate defaults/home directory. The debug journey uses a
# disconnected store and never starts the user's daemon, ML socket, or Keychain login.
sandbox="$(mktemp -d "${TMPDIR:-/tmp}/vapor-menu-bar.XXXXXXXX")"
trap 'rm -rf "$sandbox"' EXIT
CFFIXED_USER_HOME="$sandbox" \
VAPOR_DAEMON_URL=http://127.0.0.1:1 VAPOR_BROWSER_URL=http://127.0.0.1:1 \
VAPOR_MAC_LOG_PATH="$OUT_DIR/events.jsonl" VAPOR_MAC_STATE_PATH="$OUT_DIR/state.json" VAPOR_MAC_MARKS_PATH="$OUT_DIR/session-marks.json" \
VAPOR_MAC_MENU_BAR_JOURNEY="$OUT_DIR" \
  python3 - "$binary" <<'PY'
import subprocess
import sys

# A blocked AppKit event loop cannot time itself out.
with subprocess.Popen([sys.argv[1], "-SUEnableAutomaticChecks", "NO"]) as app:
    try:
        code = app.wait(timeout=45)
    except subprocess.TimeoutExpired:
        app.terminate()
        app.wait(timeout=10)
        raise SystemExit("Menu bar journey timed out waiting for the app's event loop")
    if code:
        raise SystemExit(code)
PY

test -s "$OUT_DIR/01-open-hidden-app.png"
test -s "$OUT_DIR/02-recovered-main-window.png"
test -s "$OUT_DIR/03-transparent-panel-recovery.png"
test -s "$OUT_DIR/04-recording-mark.png"
