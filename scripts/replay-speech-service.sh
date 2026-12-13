#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT
# CI only, on the hosted macOS runner: never on a person's screen. Launches the packaged app
# with a disconnected store, which says hello to its bundled speech service, checks the
# welcome and that a prompt start is refused as switched off, then exits. The service must
# exit after the app's connection goes. Nothing opens a microphone.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
binary="${1:?usage: replay-speech-service.sh <path to Vapor.app/Contents/MacOS/Vapor>}"
OUT_DIR="${VLINT_WALK_DIR:-$ROOT_DIR/dist/speech-service-journey}"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
service="$(cd "$(dirname "$binary")/.." && pwd)/XPCServices/VaporSpeech.xpc/Contents/MacOS/VaporSpeech"
test -x "$service"

# Every state path is in a folder of its own, removed afterwards.
sandbox="$(mktemp -d "${TMPDIR:-/tmp}/vapor-speech-service.XXXXXXXX")"
trap 'rm -rf "$sandbox"' EXIT
CFFIXED_USER_HOME="$sandbox" \
VAPOR_DAEMON_URL=http://127.0.0.1:1 VAPOR_BROWSER_URL=http://127.0.0.1:1 \
VAPOR_MAC_LOG_PATH="$sandbox/events.jsonl" VAPOR_MAC_STATE_PATH="$sandbox/state.json" VAPOR_MAC_MARKS_PATH="$sandbox/session-marks.json" \
VAPOR_MAC_PENDING_DISPATCHES_PATH="$sandbox/pending-dispatches.json" \
VAPOR_MAC_SPEECH_SERVICE_JOURNEY="$OUT_DIR" \
  python3 - "$binary" "$service" <<'PY'
import subprocess
import sys
import time

binary, service = sys.argv[1], sys.argv[2]

def service_running():
    return subprocess.run(["pgrep", "-f", service], capture_output=True).returncode == 0

# A blocked AppKit event loop cannot time itself out.
with subprocess.Popen([binary, "-SUEnableAutomaticChecks", "NO"]) as app:
    try:
        code = app.wait(timeout=45)
    except subprocess.TimeoutExpired:
        app.terminate()
        app.wait(timeout=10)
        raise SystemExit("Speech service journey timed out waiting for the app")
    if code:
        raise SystemExit(code)

# The app's connection is gone with the app: the service lets go and exits.
deadline = time.monotonic() + 10
while service_running():
    if time.monotonic() > deadline:
        raise SystemExit("The speech service was still running 10 s after the app exited")
    time.sleep(0.2)
PY

grep -qx 'welcome build=.*; start refused: switchedOff' "$OUT_DIR/speech-service.txt"
cat "$OUT_DIR/speech-service.txt"
