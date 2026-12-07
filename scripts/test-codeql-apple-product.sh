#!/usr/bin/env bash
set -euo pipefail
check="$(dirname "$0")/check-codeql-apple-product.sh"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
printf 'int main(void) { return 0; }\n' > "$fixture/main.c"
printf 'product fixture\n' > "$fixture/nonempty"
: > "$fixture/empty"
for arch in arm64 x86_64; do
  xcrun --sdk macosx clang -arch "$arch" -mmacosx-version-min=14.0 "$fixture/main.c" -o "$fixture/$arch"
done
xcrun lipo -create "$fixture/arm64" "$fixture/x86_64" -output "$fixture/universal"
xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=17.0 "$fixture/main.c" -o "$fixture/device"
xcrun --sdk iphonesimulator clang -target arm64-apple-ios17.0-simulator "$fixture/main.c" -o "$fixture/simulator"
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -c "$fixture/main.c" -o "$fixture/object"

for mac in arm64 universal; do
  bash "$check" "$fixture/$mac" MACOS "$fixture/nonempty"
done
bash "$check" "$fixture/device" IOS "$fixture/nonempty"
expect_rejection() {
  if bash "$check" "$@" > "$fixture/rejection.log" 2>&1; then
    echo "Accepted an invalid product: $*" >&2
    exit 1
  fi
  cat "$fixture/rejection.log"
}
expect_rejection "$fixture/x86_64" MACOS "$fixture/nonempty"
expect_rejection "$fixture/device" MACOS "$fixture/nonempty"
expect_rejection "$fixture/simulator" IOS "$fixture/nonempty"
expect_rejection "$fixture/object" MACOS "$fixture/nonempty"
expect_rejection "$fixture/missing" MACOS "$fixture/nonempty"
expect_rejection "$fixture/arm64" MACOS "$fixture/missing"
expect_rejection "$fixture/arm64" MACOS "$fixture/empty"
echo "Apple product verifier passed thin, universal and physical-device fixtures and seven refusals."
