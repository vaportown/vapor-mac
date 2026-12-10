#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# The speech service in Vapor.app: Contents/XPCServices/VaporSpeech.xpc, an XPC service that
# only the app instance containing it can reach. scripts/bundle-app.sh runs both steps, and
# scripts/check-speech-service-bundle.py checks the result. It captures nothing in this build.
#
#   assemble APP BINARY  Copy the VaporSpeech executable and write its Info.plist:
#                        Resources/SpeechService/Info.plist with the versions, minimum system,
#                        and microphone usage string of APP's own Info.plist.
#   sign APP             Sign it inside out, before the app: hardened runtime, its own
#                        entitlements, and launch constraints that let the kernel run it only
#                        with launchd as its parent and Vapor as its responsible process. With
#                        APPLE_DEVELOPER_ID it is signed with that identity and the responsible
#                        constraint names Vapor's team and signing identifier; ad hoc, which has
#                        no team, it names the signing identifier alone.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESOURCES="$ROOT_DIR/Resources/SpeechService"

usage() {
  echo "usage: scripts/bundle-speech-service.sh assemble APP BINARY | sign APP" >&2
  exit 2
}

# Remove every run path from a Mach-O file with one architecture.
strip_thin_run_paths() {
  local rpath
  while IFS= read -r rpath; do
    [[ -n "$rpath" ]] && install_name_tool -delete_rpath "$rpath" "$1"
  done < <(
    otool -l "$1" | awk '
      $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
      in_rpath && $1 == "path" { print $2; in_rpath = 0 }
    '
  )
}

# Remove every run path from an executable. A release build has two architectures, and
# install_name_tool deletes a path only when every architecture in the file has it, once:
# `otool -l` lists a shared path once per architecture, and the second delete failed the
# 0.14.4 release. Each architecture is edited alone and the file is put back together.
strip_run_paths() {
  local binary="$1" archs arch work
  local -a slices=()
  archs="$(lipo -archs "$binary")"
  if [[ "$archs" != *" "* ]]; then
    strip_thin_run_paths "$binary"
    return
  fi
  work="$(mktemp -d)"
  for arch in $archs; do
    lipo "$binary" -thin "$arch" -output "$work/$arch"
    strip_thin_run_paths "$work/$arch"
    slices+=("$work/$arch")
  done
  lipo -create "${slices[@]}" -output "$binary"
  rm -rf "$work"
}

[[ $# -ge 2 ]] || usage
APP="$2"
SERVICE="$APP/Contents/XPCServices/VaporSpeech.xpc"

case "$1" in
  assemble)
    [[ $# -eq 3 && -x "$3" && -f "$APP/Contents/Info.plist" ]] || usage
    mkdir -p "$SERVICE/Contents/MacOS"
    cp "$3" "$SERVICE/Contents/MacOS/VaporSpeech"
    chmod 755 "$SERVICE/Contents/MacOS/VaporSpeech"
    cp "$RESOURCES/Info.plist" "$SERVICE/Contents/Info.plist"
    for key in CFBundleShortVersionString CFBundleVersion LSMinimumSystemVersion NSMicrophoneUsageDescription; do
      plutil -replace "$key" -string "$(plutil -extract "$key" raw -o - "$APP/Contents/Info.plist")" "$SERVICE/Contents/Info.plist"
    done
    plutil -convert xml1 "$SERVICE/Contents/Info.plist"
    # It links system libraries only, and keeps no build path.
    strip_run_paths "$SERVICE/Contents/MacOS/VaporSpeech"
    ;;
  sign)
    [[ $# -eq 2 && -d "$SERVICE" ]] || usage
    responsible="$RESOURCES/launch-responsible-adhoc.plist"
    args=(--force --options runtime)
    if [[ -n "${APPLE_DEVELOPER_ID:-}" ]]; then
      responsible="$RESOURCES/launch-responsible.plist"
      args+=(--sign "$APPLE_DEVELOPER_ID" --timestamp)
      if [[ -n "${SIGNING_KEYCHAIN_PATH:-}" ]]; then
        args+=(--keychain "$SIGNING_KEYCHAIN_PATH")
      fi
    else
      args+=(--sign -)
    fi
    codesign "${args[@]}" --identifier town.vapor.mac.speech \
      --entitlements "$RESOURCES/VaporSpeech.entitlements" \
      --launch-constraint-parent "$RESOURCES/launch-parent.plist" \
      --launch-constraint-responsible "$responsible" "$SERVICE"
    ;;
  *)
    usage
    ;;
esac
