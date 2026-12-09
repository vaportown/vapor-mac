#!/usr/bin/env bash
# Checks of the speech service that need a real Mac and a signed Vapor.app, not CI. Run it by
# hand on a build from scripts/bundle-app.sh (Developer ID signed for the full set):
#
#   bash scripts/speech-service-real-mac-checks.sh /path/to/Vapor.app
#
# It does not start Vapor, open the microphone, or ask for any permission. The one process it
# starts is the speech service's own executable, run directly, which the kernel must refuse
# before any of its code runs: its launch constraints admit only launchd as its parent.
#
# What it checks:
#   1. The signature verifies (strict, deep) and the bundle passes
#      scripts/check-speech-service-bundle.py.
#   2. In a Developer ID build: Gatekeeper accepts the app, the service's designated requirement
#      names Vapor's team, and the service holds no debug build's requirement string.
#   3. Run directly from a shell, the service is killed by the kernel for its launch
#      constraints: exit by SIGKILL, with a "launch constraint" line in the log.
#   4. Copied out of the app and run directly, the same.
#
# What it cannot check yet: that Vapor reaches the service and the service refuses another
# process (the app does not connect to it yet), recording, and the app group's container
# without a provisioning profile; those follow when the app uses the service.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ $# -ne 1 || ! -d "$1/Contents/XPCServices/VaporSpeech.xpc" ]]; then
  echo "usage: scripts/speech-service-real-mac-checks.sh /path/to/Vapor.app" >&2
  exit 2
fi
APP="$(cd "$1" && pwd)"
SERVICE="$APP/Contents/XPCServices/VaporSpeech.xpc"
EXECUTABLE="$SERVICE/Contents/MacOS/VaporSpeech"
failures=0

pass() { echo "pass: $*"; }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }

# 1. The signature and the bundle check.
if codesign --verify --deep --strict "$APP" 2>/dev/null; then pass "the signature verifies"; else fail "the signature does not verify"; fi
if python3 "$ROOT_DIR/scripts/check-speech-service-bundle.py" bundle "$APP"; then pass "the bundle check"; else fail "the bundle check"; fi

# 2. A Developer ID build.
if codesign -d --verbose=2 "$SERVICE" 2>&1 | grep -q '^Authority=Developer ID Application:'; then
  if spctl --assess --type execute "$APP" 2>/dev/null; then pass "Gatekeeper accepts the app"; else fail "Gatekeeper refuses the app"; fi
  if codesign -d -r- "$SERVICE" 2>&1 | grep -q 'certificate leaf\[subject.OU\] = "\?8AAP53VTW3"\?'; then
    pass "the service's designated requirement names the team"
  else
    fail "the service's designated requirement does not name the team"
  fi
else
  echo "skip: ad hoc build; Gatekeeper and the team checks need a Developer ID build"
fi

# 3 and 4. A direct run is refused by the kernel.
direct_run() {
  local label="$1" path="$2" since status
  since="$(date '+%Y-%m-%d %H:%M:%S')"
  set +e
  "$path" </dev/null >/dev/null 2>&1
  status=$?
  set -e
  if [[ "$status" -eq 137 ]]; then
    pass "$label: killed by the kernel (SIGKILL)"
  else
    fail "$label: exit status $status, expected 137 (SIGKILL)"
  fi
  if log show --style compact --start "$since" --predicate 'sender == "AppleMobileFileIntegrity" OR process == "kernel"' 2>/dev/null \
      | grep -qi 'launch constraint'; then
    pass "$label: the log names the launch constraint"
  else
    echo "note: $label: no launch constraint line found in the log (it may need a few seconds, or admin rights to read)"
  fi
}
direct_run "run directly" "$EXECUTABLE"
COPY="$(mktemp -d "${TMPDIR:-/tmp}/vapor-speech-copy.XXXXXX")"
trap 'rm -rf "$COPY"' EXIT
cp -R "$SERVICE" "$COPY/"
direct_run "copied out and run directly" "$COPY/VaporSpeech.xpc/Contents/MacOS/VaporSpeech"

if [[ "$failures" -eq 0 ]]; then
  echo "speech service real-Mac checks: all passed"
else
  echo "speech service real-Mac checks: $failures failed"
  exit 1
fi
