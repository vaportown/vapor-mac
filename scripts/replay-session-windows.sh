#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Only the generator sees the input stream. The offscreen Mac test reads synthetic rows.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
suite=VaporAppTests.SessionWindowReplayTests
unset VAPOR_REPLAY_EMBEDDINGS
if [[ ${1:-} == --model ]]; then
  if [[ ${VAPOR_MODELS_DIR:-} != /* || ! -d "$VAPOR_MODELS_DIR" ]]; then
    echo 'Use --model with VAPOR_MODELS_DIR set to an absolute path to a local model store.' >&2
    exit 2
  fi
  export VAPOR_REPLAY_EMBEDDINGS=1
  if [[ $# == 1 ]]; then
    suite=VaporAppTests.SessionWindowModelTests
  else
    shift
    case "$1" in
      --current|--input|--vapor-input) ;;
      *) echo 'Follow --model with --current, --input - or --vapor-input - for a single sample.' >&2; exit 2 ;;
    esac
  fi
fi
out="${VLINT_WALK_DIR:-$PWD/dist/session-windows}"
mkdir -p "$out"
if [[ $# -gt 0 && -z "${VLINT_WALK_DIR:-}" ]]; then
  # Keep personal observations out of the shareable generated sweep.
  out="$(mktemp -d "$PWD/dist/session-sample.XXXXXXXX")"
fi
out="$(cd "$out" && pwd)"
fixtures="$(mktemp -d "$out/fixtures.XXXXXXXX")"
generate() {
  local name="$1"
  shift
  python3 -B scripts/session-window.py "$@" > "$fixtures/$name.json"
}

if [[ ${1:-} == --model ]]; then
  for count in 12 75 158; do
    generate "$count" --count "$count" --open-only
  done
elif [[ $# -eq 1 && $1 == --current ]]; then
  # One explicit read from the managed loopback endpoint. No proxy,
  # redirects, credentials, raw snapshot file, or live connection in the app.
  curl -q --noproxy 127.0.0.1 --fail --silent --show-error --max-time 10 --max-filesize 8388608 \
    http://127.0.0.1:7845/v1/tasks | generate sample --vapor-input - --captured-at now
elif [[ $# -gt 0 ]]; then
  generate sample "$@"
else
  for count in 0 1 4 12 17 32 75 158 2000; do
    generate "$count" --count "$count" --open-only
  done
  generate history --count 75
  generate interrupted --count 75 --open-only --phase interrupted
  generate updated --count 75 --open-only --phase updated
fi

VAPOR_WINDOW_FIXTURES="$fixtures" VLINT_WALK_DIR="$out" \
VAPOR_MAC_LOG_PATH="$out/vapor-mac.jsonl" VAPOR_MAC_MARKS_PATH="$out/session-marks.json" \
  bash scripts/check-apple.sh debug "$suite" </dev/null
if [[ ${1:-} == --model ]]; then
  python3 -B scripts/session-window-report.py --model "$out"
  printf 'Try nine lookups in %s/lookup.html\n' "$out"
else
  python3 -B scripts/session-window-report.py "$out"
fi
printf 'Compare layouts in %s/index.html\n' "$out"
