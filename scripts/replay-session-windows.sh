#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Only the generator sees the input stream. The offscreen Mac test reads synthetic rows.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
out="${VLINT_WALK_DIR:-$PWD/dist/session-windows}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
fixtures="$(mktemp -d "$out/fixtures.XXXXXXXX")"
generate() {
  local name="$1"
  shift
  python3 -B scripts/session-window.py "$@" > "$fixtures/$name.json"
}

if [[ $# -gt 0 ]]; then
  generate sample "$@"
else
  for count in 0 1 4 12 32 75 158 2000; do
    generate "$count" --count "$count" --open-only
  done
  generate history --count 75
  generate interrupted --count 75 --open-only --phase interrupted
  generate updated --count 75 --open-only --phase updated
fi

VAPOR_WINDOW_FIXTURES="$fixtures" VLINT_WALK_DIR="$out" \
VAPOR_MAC_LOG_PATH="$out/vapor-mac.jsonl" VAPOR_MAC_MARKS_PATH="$out/session-marks.json" \
  bash scripts/check-apple.sh debug VaporAppTests.SessionWindowReplayTests </dev/null
python3 -B scripts/session-window-report.py "$out"
