#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

set -euo pipefail
binary=${1:?Expected an Apple executable}
platform=${2:?Expected the Apple platform}
shader=${3:?Expected the bundled Metal library}
metal_bin=${VAPOR_CODEQL_METAL_BIN:?Expected the selected Apple Metal tools directory}
case "$platform" in MACOS|IOS) ;; *) echo "Unsupported platform: $platform" >&2; exit 2 ;; esac

python3 - "$binary" "$shader" <<'PY'
from pathlib import Path
import sys

for kind, name in zip(("Executable", "Metal library"), sys.argv[1:]):
    print(f"{kind}: {Path(name).resolve()}")
PY
if [[ ! -f "$binary" ]]; then
  echo "Missing linked executable at $binary" >&2
  exit 1
fi
/usr/bin/file "$binary"
xcrun lipo -archs "$binary"
if ! xcrun lipo "$binary" -verify_arch arm64; then
  echo "The linked executable has no arm64 slice." >&2
  exit 1
fi
header="$(xcrun otool -arch arm64 -hv "$binary")"
printf '%s\n' "$header"
if ! awk '$5 == "EXECUTE" { found = 1 } END { exit !found }' <<< "$header"; then
  echo "The arm64 Mach-O slice must be a linked executable." >&2
  exit 1
fi
metadata="$(xcrun vtool -arch arm64 -show-build "$binary")"
printf '%s\n' "$metadata"
if ! awk -v expected="$platform" '$1 == "platform" && $2 == expected { found = 1 } END { exit !found }' <<< "$metadata"; then
  echo "The arm64 slice must target $platform." >&2
  exit 1
fi
if [[ ! -f "$shader" || ! -s "$shader" ]]; then
  echo "Missing or empty regular Metal library at $shader" >&2
  exit 1
fi
/usr/bin/file "$shader"
/usr/bin/stat -f 'Metal library size: %z bytes' "$shader"
"$metal_bin/metal-validate" "$shader"
shader_platform="$("$metal_bin/metal-vtool" --show "$shader" | awk '$1 == "Platform" { print $2 }')"
if [[ "$shader_platform" != "$platform" ]]; then
  echo "Metal library platform <$shader_platform> must be $platform." >&2
  exit 1
fi
echo "Verified Metal library for $shader_platform"
