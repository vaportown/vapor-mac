#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCENARIO="active-workspace"
PORT=17845
BROWSER_PORT=17846
OUT_DIR="$ROOT_DIR/dist/dogfood"
APP_BIN=""
SESSION="vapor-dogfood"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      APP_BIN="$2"
      shift 2
      ;;
    --out)
      OUT_DIR="$2"
      shift 2
      ;;
    --scenario)
      SCENARIO="$2"
      shift 2
      ;;
    --port)
      PORT="$2"
      shift 2
      ;;
    --browser-port)
      BROWSER_PORT="$2"
      shift 2
      ;;
    --session)
      SESSION="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

mkdir -p "$OUT_DIR"
LOG_PATH="$OUT_DIR/vapor-mac.jsonl"
STATE_PATH="$OUT_DIR/vapor-mac-state.json"
rm -f "$LOG_PATH" "$STATE_PATH"

SERVER_PID=""
APP_PID=""

cleanup() {
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill -TERM "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill -TERM "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if ! command -v agent-desktop >/dev/null 2>&1; then
  echo "error: agent-desktop is not installed or not in PATH" >&2
  exit 1
fi

if [[ -z "$APP_BIN" ]]; then
  echo "==> Building Vapor executable..."
  source "$ROOT_DIR/scripts/apple-toolchain.sh"
  vapor_swift_build --package-path "$ROOT_DIR" --disable-sandbox --product Vapor
  APP_BIN="$(vapor_development_products --package-path "$ROOT_DIR")/Vapor"
fi

if [[ -d "$APP_BIN" && -x "$APP_BIN/Contents/MacOS/Vapor" ]]; then
  APP_BIN="$APP_BIN/Contents/MacOS/Vapor"
fi

if [[ ! -x "$APP_BIN" ]]; then
  echo "error: Vapor executable not found at $APP_BIN" >&2
  exit 1
fi

echo "==> Starting scenario server ($SCENARIO) on :$PORT / :$BROWSER_PORT..."
python3 "$ROOT_DIR/scripts/scenario-server.py" \
  --scenario "$SCENARIO" \
  --port "$PORT" \
  --browser-port "$BROWSER_PORT" \
  >"$OUT_DIR/scenario-server.log" 2>&1 &
SERVER_PID=$!

if [[ "$SCENARIO" != "offline" ]]; then
  for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:$PORT/v1/health" >/dev/null 2>&1; then
      break
    fi
    sleep 0.15
  done
  curl -fsS "http://127.0.0.1:$PORT/v1/health" >/dev/null
fi

echo "==> Launching Vapor in window mode..."
VAPOR_MAC_WINDOW_MODE=1 \
VAPOR_DAEMON_URL="http://127.0.0.1:$PORT" \
VAPOR_BROWSER_URL="http://127.0.0.1:$BROWSER_PORT" \
VAPOR_MAC_LOG_PATH="$LOG_PATH" \
VAPOR_MAC_STATE_PATH="$STATE_PATH" \
VAPOR_MAC_MARKS_PATH="$(dirname "$STATE_PATH")/session-marks.json" \
  "$APP_BIN" >"$OUT_DIR/vapor-app.log" 2>&1 &
APP_PID=$!

find_ref() {
  local snap="$1"
  local pattern="$2"
  printf '%s\n' "$snap" | python3 "$ROOT_DIR/scripts/dogfood-find-ref.py" "$pattern"
}

ad() {
  agent-desktop --session "$SESSION" "$@"
}

echo "==> Waiting for Vapor Dogfood window..."
SNAP=""
for _ in $(seq 1 40); do
  SNAP="$(ad snapshot --app Vapor -i --compact 2>/dev/null || true)"
  if echo "$SNAP" | grep -qE 'vapor\.dispatch\.input|Dispatch a session'; then
    break
  fi
  sleep 0.25
done

if [[ -z "$SNAP" ]]; then
  echo "error: failed to capture initial Vapor accessibility snapshot" >&2
  exit 1
fi

echo "$SNAP" >"$OUT_DIR/01-tasks.snapshot.txt"
ad screenshot --app Vapor "$OUT_DIR/01-tasks.png"

echo "==> Dispatching test prompt..."
INPUT_REF="$(find_ref "$SNAP" 'vapor\.dispatch\.input|Dispatch a session')"
if [[ -z "$INPUT_REF" ]]; then
  echo "error: could not locate dispatch input" >&2
  exit 1
fi
# Type two lines the way a person does: text, Return, more text. Return has to make a new
# line (it used to select everything instead) and the field has to grow to show both.
input_ref() {
  find_ref "$(ad snapshot --app Vapor -i --compact)" 'vapor\.dispatch\.input|Dispatch a session'
}
input_property() {
  ad get "$(input_ref)" --property "$1" | python3 -c '
import json, sys
response = json.load(sys.stdin)
if response.get("ok") is not True:
    sys.exit("error: could not read the prompt field: %r" % (response,))
data = response.get("data", {})
value = data.get("value", data.get("result", data.get(sys.argv[1])))
print(json.dumps(value))
' "$1"
}
HEIGHT_EMPTY="$(input_property bounds | python3 -c 'import json,sys; b=json.load(sys.stdin); print(b.get("height", b.get("h", 0)))')"
ad focus "$INPUT_REF"
ad type "$INPUT_REF" "Verify Home dogfood dispatch"
sleep 0.2
ad press return --app Vapor
sleep 0.2
ad type "$(input_ref)" "and keep the second line"
sleep 0.3
VALUE_JSON="$(input_property value)"
if [[ "$VALUE_JSON" != '"Verify Home dogfood dispatch\nand keep the second line"' ]]; then
  echo "error: Return did not make a new line in the prompt; the field holds $VALUE_JSON" >&2
  exit 1
fi
HEIGHT_TWO_LINES="$(input_property bounds | python3 -c 'import json,sys; b=json.load(sys.stdin); print(b.get("height", b.get("h", 0)))')"
if ! python3 -c 'import sys; sys.exit(0 if float(sys.argv[2]) > float(sys.argv[1]) + 6 else 1)' "$HEIGHT_EMPTY" "$HEIGHT_TWO_LINES"; then
  echo "error: the prompt did not grow for a second line ($HEIGHT_EMPTY -> $HEIGHT_TWO_LINES)" >&2
  exit 1
fi
ad screenshot --app Vapor "$OUT_DIR/01b-two-line-prompt.png"
SNAP_READY="$(ad snapshot --app Vapor -i --compact)"
if [[ -z "$(find_ref "$SNAP_READY" 'vapor\.dispatch\.attach')" ]]; then
  echo "error: the attach button is missing beside the prompt" >&2
  exit 1
fi
SEND_REF="$(find_ref "$SNAP_READY" 'vapor\.dispatch\.send')"
if [[ -z "$SEND_REF" ]]; then
  echo "error: dispatch action did not appear after entering the prompt" >&2
  exit 1
fi
# Command-Return dispatches from the keyboard.
ad press cmd+return --app Vapor
sleep 0.6

SNAP_DISPATCHED="$(ad snapshot --app Vapor -i --compact)"
echo "$SNAP_DISPATCHED" >"$OUT_DIR/02-dispatched.snapshot.txt"
# Sessions are listed first on Home, so the dispatched task is visible without navigating.
TASK_REF="$(find_ref "$SNAP_DISPATCHED" 'vapor\.task\.')"
if [[ -z "$TASK_REF" ]] || ! echo "$SNAP_DISPATCHED" | grep -qi "dogfood"; then
  echo "error: dispatched task missing from Home after dispatch" >&2
  exit 1
fi
ad is "$TASK_REF" --property visible | python3 -c '
import json, sys
response = json.load(sys.stdin)
data = response.get("data", {})
if (response.get("ok") is not True or response.get("command") != "is"
        or data.get("property") != "visible" or data.get("result") is not True
        or data.get("ref") != sys.argv[1]):
    sys.exit("error: Home did not show a task row after dispatch")
' "$TASK_REF"
if ! echo "$SNAP_DISPATCHED" | grep -q "Needs you"; then
  echo "error: the session waiting on a permission request is not listed under Needs you" >&2
  exit 1
fi
ad screenshot --app Vapor "$OUT_DIR/02-dispatched.png"

echo "==> Closing 1 browser tab on Home..."
SNAP_POOL="$(ad snapshot --app Vapor -i --compact)"
echo "$SNAP_POOL" >"$OUT_DIR/03-home-browser.snapshot.txt"
CLOSE_TAB_REF="$(find_ref "$SNAP_POOL" 'vapor\.browser\.closeTab\.|Close tab')"
if [[ -n "$CLOSE_TAB_REF" ]]; then
  ad scroll-to "$CLOSE_TAB_REF"
  SNAP_POOL="$(ad snapshot --app Vapor -i --compact)"
  CLOSE_TAB_REF="$(find_ref "$SNAP_POOL" 'vapor\.browser\.closeTab\.|Close tab')"
  ad click "$CLOSE_TAB_REF"
  sleep 0.5
fi
ad screenshot --app Vapor "$OUT_DIR/03-home-browser.png"

echo "==> Expanding Add harness below the harness list on Home..."
SNAP_HOME="$(ad snapshot --app Vapor -i --compact)"
ADD_REF="$(find_ref "$SNAP_HOME" 'vapor\.accounts\.inlineAdd|Add harness')"
if [[ -n "$ADD_REF" ]]; then
  ad scroll-to "$ADD_REF"
  SNAP_HOME="$(ad snapshot --app Vapor -i --compact)"
  ADD_REF="$(find_ref "$SNAP_HOME" 'vapor\.accounts\.inlineAdd|Add harness')"
  ad click "$ADD_REF"
  sleep 0.4
  ad screenshot --app Vapor "$OUT_DIR/04-add-account.png"
fi

echo "==> Opening Settings view..."
SNAP_BACK="$(ad snapshot --app Vapor -i --compact)"
SETTINGS_REF="$(find_ref "$SNAP_BACK" 'vapor\.header\.settings|Settings')"
if [[ -n "$SETTINGS_REF" ]]; then
  ad click "$SETTINGS_REF"
  sleep 0.4
  ad screenshot --app Vapor "$OUT_DIR/05-settings.png"
fi

echo "==> Triggering SIGUSR1 diagnostics snapshot..."
kill -USR1 "$APP_PID"
for _ in $(seq 1 20); do
  if [[ -s "$STATE_PATH" ]]; then
    break
  fi
  sleep 0.15
done

if [[ ! -s "$STATE_PATH" ]]; then
  echo "error: $STATE_PATH was not written after SIGUSR1" >&2
  exit 1
fi

python3 -m json.tool "$STATE_PATH" >/dev/null
echo "==> Dogfood UI run complete! Artifacts written to $OUT_DIR"
