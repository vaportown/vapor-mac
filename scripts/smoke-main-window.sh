#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

# Opens the real main window against the mock daemon for a few seconds, has the app draw
# itself to a file, then quits it. Shows a window: run it in CI, never on the owner's active screen.
#   bash scripts/smoke-main-window.sh
# Sends no clicks or keys. It checks that the window opens, lists the mock sessions, becomes
# a regular app with a menu bar, and that closing down is clean.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/dist/main-window-smoke}"
SCENARIO="${SCENARIO:-active-workspace}"
mkdir -p "$OUT_DIR"
rm -f "$OUT_DIR/main-window.png" "$OUT_DIR/main-window.png.json" "$OUT_DIR/done" "$OUT_DIR/steps.json"

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}
PORT="$(free_port)"
BROWSER_PORT="$(free_port)"
SERVER_PID=""
APP_PID=""
cleanup() {
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill -TERM "$APP_PID" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.3; done
  fi
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill -TERM "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

source "$ROOT_DIR/scripts/apple-toolchain.sh"
vapor_swift_build --package-path "$ROOT_DIR" --disable-sandbox >/dev/null
PRODUCT_DIR="$(vapor_development_products --package-path "$ROOT_DIR")"

python3 "$ROOT_DIR/scripts/scenario-server.py" --scenario "$SCENARIO" --port "$PORT" --browser-port "$BROWSER_PORT" \
  >"$OUT_DIR/scenario-server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 40); do
  if curl -fsS "http://127.0.0.1:$PORT/v1/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

VAPOR_MAC_MAIN_WINDOW=1 \
VAPOR_MAC_MAIN_WINDOW_SHOT="$OUT_DIR/main-window.png" \
VAPOR_MAC_MAIN_WINDOW_SCRIPT="${SCRIPT:-}" \
VAPOR_DAEMON_URL="http://127.0.0.1:$PORT" \
VAPOR_BROWSER_URL="http://127.0.0.1:$BROWSER_PORT" \
VAPOR_MAC_LOG_PATH="$OUT_DIR/vapor-mac.jsonl" \
VAPOR_MAC_STATE_PATH="$OUT_DIR/vapor-mac-state.json" \
VAPOR_MAC_MARKS_PATH="$OUT_DIR/session-marks.json" \
  "$PRODUCT_DIR/VaporCompanionFixture" >"$OUT_DIR/app.log" 2>&1 &
APP_PID=$!

for _ in $(seq 1 60); do
  [[ -f "$OUT_DIR/main-window.png.json" ]] && break
  kill -0 "$APP_PID" 2>/dev/null || { echo "error: the app exited early" >&2; cat "$OUT_DIR/app.log" >&2; exit 1; }
  sleep 0.25
done
[[ -f "$OUT_DIR/main-window.png.json" ]] || { echo "error: the window never reported its state" >&2; exit 1; }
kill -0 "$APP_PID" 2>/dev/null || { echo "error: the app is not running after opening the window" >&2; exit 1; }

python3 - "$OUT_DIR/main-window.png.json" "$SCENARIO" <<'PY'
import json, sys
facts = json.load(open(sys.argv[1]))
problems = []
if not facts.get("visible"): problems.append("window not visible")
if facts.get("activation_policy") != "regular": problems.append(f"activation policy {facts.get('activation_policy')}")
if "File" not in facts.get("main_menu_items", []): problems.append("no app menu")
if sys.argv[2] != "offline" and not facts.get("connected"): problems.append("not connected to the mock daemon")
# Only the scenario with running work has sessions to list and select.
if sys.argv[2] == "active-workspace":
    if facts.get("sessions_listed", 0) < 1: problems.append("no sessions listed")
    if not facts.get("selected"): problems.append("no session selected")
print(json.dumps(facts, sort_keys=True))
if problems:
    print("error: " + "; ".join(problems), file=sys.stderr)
    sys.exit(1)
PY
grep -q '"main_window_opened"' "$OUT_DIR/vapor-mac.jsonl" || { echo "error: no main_window_opened event" >&2; exit 1; }

# With SCRIPT=steps.json the app then drives its own window (see MainWindowDriver) and
# leaves steps.json and any shots in OUT_DIR.
if [[ -n "${SCRIPT:-}" ]]; then
  for _ in $(seq 1 240); do
    [[ -f "$OUT_DIR/done" ]] && break
    kill -0 "$APP_PID" 2>/dev/null || { echo "error: the app exited during the script" >&2; tail -20 "$OUT_DIR/app.log" >&2; exit 1; }
    sleep 0.25
  done
  [[ -f "$OUT_DIR/done" ]] || { echo "error: the script did not finish" >&2; exit 1; }
  # Which sessions the app asked the daemon to bring forward in Rex, in order.
  curl -fsS "http://127.0.0.1:$PORT/__scenario/focus-log" >"$OUT_DIR/focus-log.json" 2>/dev/null || true
  echo "script finished: $OUT_DIR/steps.json"
fi
echo "main window smoke passed: $OUT_DIR/main-window.png"
