#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

set -euo pipefail
check="$(dirname "$0")/check-codeql-apple-product.sh"
# shellcheck source=scripts/apple-toolchain.sh
source "$(dirname "$0")/apple-toolchain.sh"
if [[ -z "${VAPOR_CODEQL_METAL_BIN:-}" ]]; then
  metallib="$(xcrun --sdk macosx --find metallib)"
  VAPOR_CODEQL_METAL_BIN="$(dirname "$metallib")"
  export VAPOR_CODEQL_METAL_BIN
fi
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
printf 'int main(void) { return 0; }\n' > "$fixture/main.c"
printf '#include <metal_stdlib>\nkernel void probe(device uint *r [[buffer(0)]], uint index [[thread_position_in_grid]]) { r[index] = index; }\n' > "$fixture/probe.metal"
for sdk in macosx iphoneos; do
  case "$sdk" in macosx) target=air64-apple-macos14.0 ;; iphoneos) target=air64-apple-ios17.0 ;; esac
  sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
  "$VAPOR_CODEQL_METAL_BIN/metal" -target "$target" -isysroot "$sdk_path" -c "$fixture/probe.metal" -o "$fixture/$sdk.air"
  "$VAPOR_CODEQL_METAL_BIN/metallib" "$fixture/$sdk.air" -o "$fixture/$sdk.metallib"
done
mac_shader="$fixture/macosx.metallib"
device_shader="$fixture/iphoneos.metallib"
printf 'product fixture\n' > "$fixture/text"
: > "$fixture/empty"
head -c 64 "$mac_shader" > "$fixture/truncated"
for arch in arm64 x86_64; do
  xcrun --sdk macosx clang -arch "$arch" -mmacosx-version-min=14.0 "$fixture/main.c" -o "$fixture/$arch"
done
xcrun lipo -create "$fixture/arm64" "$fixture/x86_64" -output "$fixture/universal"
xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=17.0 "$fixture/main.c" -o "$fixture/device"
xcrun --sdk iphonesimulator clang -target arm64-apple-ios17.0-simulator "$fixture/main.c" -o "$fixture/simulator"
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -c "$fixture/main.c" -o "$fixture/object"

for mac in arm64 universal; do
  bash "$check" "$fixture/$mac" MACOS "$mac_shader"
done
bash "$check" "$fixture/device" IOS "$device_shader"
expect_rejection() {
  if bash "$check" "$@" > "$fixture/rejection.log" 2>&1; then
    echo "Accepted an invalid product: $*" >&2
    exit 1
  fi
  cat "$fixture/rejection.log"
}
expect_rejection "$fixture/x86_64" MACOS "$mac_shader"
expect_rejection "$fixture/device" MACOS "$device_shader"
expect_rejection "$fixture/simulator" IOS "$device_shader"
expect_rejection "$fixture/object" MACOS "$mac_shader"
expect_rejection "$fixture/missing" MACOS "$mac_shader"
expect_rejection "$fixture/arm64" MACOS "$fixture/missing"
expect_rejection "$fixture/arm64" MACOS "$fixture/empty"
expect_rejection "$fixture/arm64" MACOS "$fixture"
expect_rejection "$fixture/arm64" MACOS "$fixture/text"
expect_rejection "$fixture/arm64" MACOS "$fixture/truncated"
expect_rejection "$fixture/device" IOS "$mac_shader"
echo "Apple product verifier passed thin, universal and physical-device fixtures and eleven refusals."
