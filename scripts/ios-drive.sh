#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Drive the iPhone app on a dedicated, persistent simulator so UI changes can be iterated on from a terminal.
#   scripts/ios-drive.sh start            create the simulator if needed, build, and start the driver (background)
#   scripts/ios-drive.sh send '<json>'    run one command (see ios/UITests/VaporDriver.swift) and print the reply
#   scripts/ios-drive.sh stop             quit the driver and shut the simulator down (its sign-in is kept)
# The simulator is named "Vapor Drive" and is never deleted here: its Keychain holds the sign-in between runs.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/scripts/apple-toolchain.sh"
NAME="Vapor Drive"
DRIVE_DIR="${VAPOR_DRIVE_DIR:-$ROOT_DIR/dist/ios-drive}"
BUILD_DIR="$ROOT_DIR/dist/ios-ui"
udid() { xcrun simctl list devices -j | python3 -c "
import json,sys
for runtime in json.load(sys.stdin)['devices'].values():
    for d in runtime:
        if d['name']=='$NAME' and d.get('isAvailable'): print(d['udid']); sys.exit()"; }
case "${1:-}" in
  start)
    id="$(udid || true)"
    if [[ -z "$id" ]]; then
      runtime="${VAPOR_DRIVE_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-26-5}"  # what most iPhones run today
      type="$(xcrun simctl list devicetypes -j | python3 -c "
import json,sys
t=[x['identifier'] for x in json.load(sys.stdin)['devicetypes'] if x['name']=='iPhone 17']
print(t[0])")"
      id="$(xcrun simctl create "$NAME" "$type" "$runtime")"
    fi
    xcrun simctl boot "$id" 2>/dev/null || true
    xcrun simctl bootstatus "$id" -b >/dev/null
    xcrun simctl status_bar "$id" override --time '9:41' --batteryState charged --batteryLevel 100
    cd "$ROOT_DIR/ios"
    xcodegen generate --spec project.yml >/dev/null
    mkdir -p VaporIOS.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
    cp "$ROOT_DIR/Package.resolved" VaporIOS.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
    case "$DRIVE_DIR" in "$ROOT_DIR"/dist/*) ;; *) echo "VAPOR_DRIVE_DIR must be under $ROOT_DIR/dist" >&2; exit 2 ;; esac
    if [[ -f "$DRIVE_DIR/pid" ]] && kill -0 "$(cat "$DRIVE_DIR/pid")" 2>/dev/null; then echo "driver already running" >&2; exit 1; fi
    rm -rf "$DRIVE_DIR"; mkdir -p "$DRIVE_DIR"
    TEST_RUNNER_VAPOR_DRIVE_DIR="$DRIVE_DIR" xcodebuild -onlyUsePackageVersionsFromResolvedFile -quiet \
      -project VaporIOS.xcodeproj -scheme VaporIOS -configuration Debug -destination "id=$id" \
      -derivedDataPath "$BUILD_DIR" ARCHS=arm64 CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO test > "$DRIVE_DIR/xcodebuild.log" 2>&1 &
    echo $! > "$DRIVE_DIR/pid"
    for _ in $(seq 1 600); do [[ -f "$DRIVE_DIR/ready" ]] && { echo "driver ready ($id)"; exit 0; }
      kill -0 "$(cat "$DRIVE_DIR/pid")" 2>/dev/null || { tail -20 "$DRIVE_DIR/xcodebuild.log"; exit 1; }; sleep 2; done
    echo "driver did not start" >&2; exit 1 ;;
  send)
    # One sender at a time: a lock directory serializes the command numbers.
    until mkdir "$DRIVE_DIR/send.lock" 2>/dev/null; do sleep 0.2; done
    trap 'rmdir "$DRIVE_DIR/send.lock" 2>/dev/null' EXIT
    n="$(printf '%04d' "$(( $(ls "$DRIVE_DIR/in" | wc -l) + 1 ))")"
    printf '%s' "$2" > "$DRIVE_DIR/in/$n.tmp" && mv "$DRIVE_DIR/in/$n.tmp" "$DRIVE_DIR/in/$n.json"
    for _ in $(seq 1 120); do [[ -f "$DRIVE_DIR/out/$n.json" ]] && { cat "$DRIVE_DIR/out/$n.json"; echo; exit 0; }; sleep 0.5; done
    echo "no reply" >&2; exit 1 ;;
  stop)
    "$0" send '{"op":"quit"}' >/dev/null 2>&1 || true
    sleep 2; [[ -f "$DRIVE_DIR/pid" ]] && kill "$(cat "$DRIVE_DIR/pid")" 2>/dev/null || true
    xcrun simctl shutdown "$(udid)" 2>/dev/null || true ;;
  *) echo "Usage: $0 start|send '<json>'|stop" >&2; exit 2 ;;
esac
