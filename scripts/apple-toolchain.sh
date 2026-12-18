# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Source from Apple build entry points. Xcode can register Metal as a separate
# toolchain while its default metal shim still reports the component missing.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  DEVELOPER_DIR="$(xcode-select -p)"
  if [[ "$DEVELOPER_DIR" == */CommandLineTools && -d /Applications/Xcode.app ]]; then
    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
  export DEVELOPER_DIR
fi

vapor_select_metal() {
  local component
  component="$(xcrun xcodebuild -showComponent MetalToolchain -json 2>/dev/null |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["toolchainIdentifier"])' 2>/dev/null)" || component=""
  if [[ -n "$component" ]] && TOOLCHAINS="$component" xcrun -sdk macosx metal --version >/dev/null 2>&1; then
    export TOOLCHAINS="$component"
  fi
  xcrun -sdk macosx metal --version >/dev/null 2>&1
}

if ! vapor_select_metal; then
  if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    xcrun xcodebuild -downloadComponent MetalToolchain
  fi
  if ! vapor_select_metal; then
    echo "Install Metal Toolchain in the selected Xcode's Settings > Components." >&2
    return 1
  fi
fi

vapor_swift_build() {
  if [[ -n "${TOOLCHAINS:-}" ]]; then
    xcrun swift build --build-system swiftbuild -Xxcbuild "TOOLCHAINS=$TOOLCHAINS com.apple.dt.toolchain.XcodeDefault" "$@"
  else
    xcrun swift build --build-system swiftbuild "$@"
  fi
}

# Switching compiler flags between a test and a replay rebuilds their shared modules.
vapor_swift_test_build() {
  # Bound the compiler fan-out on a shared Mac. Keep hosted defaults intact.
  if [[ -n "${VAPOR_TEST_BUILD_JOBS:-}" ]]; then
    if [[ ! "$VAPOR_TEST_BUILD_JOBS" =~ ^[1-9][0-9]*$ ]]; then
      echo "VAPOR_TEST_BUILD_JOBS must be a positive integer." >&2
      return 2
    fi
    set -- --jobs "$VAPOR_TEST_BUILD_JOBS" "$@"
  fi
  vapor_swift_build --package-path "$ROOT_DIR" --disable-sandbox -Xswiftc -enable-testing "$@"
}

# SwiftBuild processes the binary framework for linking, but Xcode versions
# differ on whether a bare XCTest or executable can find it at launch. Populate
# its existing development rpath from the same SwiftPM artifact as the app.
vapor_development_products() {
  local products sparkle framework
  products="$(vapor_swift_build "$@" --show-bin-path)" || return 1
  sparkle="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
  framework="$products/PackageFrameworks/Sparkle.framework"
  if [[ ! -f "$sparkle/Versions/B/Sparkle" ]]; then
    echo "SwiftPM did not resolve the pinned Sparkle.framework." >&2
    return 1
  fi
  mkdir -p "$products/PackageFrameworks" || return 1
  # The relative link survives hosted cache restores. A concurrent process or
  # SwiftBuild can have already installed the framework in this directory.
  python3 - "$sparkle" "$framework" <<'PYTHON' || return 1
import os
import sys

source, destination = sys.argv[1:]
try:
    os.symlink(os.path.relpath(source, os.path.dirname(destination)), destination)
except FileExistsError:
    pass
PYTHON
  cmp "$sparkle/Versions/B/Sparkle" "$framework/Versions/B/Sparkle" >&2 || return 1
  echo "$products"
}
