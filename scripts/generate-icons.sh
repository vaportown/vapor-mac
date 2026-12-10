#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# Deterministically generates macOS AppIcon.icns and MenuBarIcon(@2x).png
# from the canonical Vapor Euler Spiral SVG (Sources/VaporApp/Resources/vapor-mark.svg).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RES_DIR="$ROOT_DIR/Sources/VaporApp/Resources"
MARK_SVG="$RES_DIR/vapor-mark.svg"

if [[ ! -f "$MARK_SVG" ]]; then
  echo "error: missing $MARK_SVG" >&2
  exit 1
fi

command -v rsvg-convert >/dev/null 2>&1 || { echo "error: rsvg-convert required (brew install librsvg)" >&2; exit 1; }
command -v iconutil >/dev/null 2>&1 || { echo "error: iconutil required (macOS)" >&2; exit 1; }

# Extract inner SVG markup (<defs> + <path> elements)
INNER="$(sed '1d;$d' "$MARK_SVG")"
INNER_LIGHT="$(printf '%s\n' "$INNER" | sed 's/fill="currentColor"/fill="#f2f2f0"/g')"
INNER_BLACK="$(printf '%s\n' "$INNER" | sed 's/fill="currentColor"/fill="#000000"/g')"

# 1. Apple HIG macOS App Icon master SVG (824x824 squircle centered in 1024x1024 canvas)
APP_ICON_SVG="$RES_DIR/AppIcon.svg"
cat > "$APP_ICON_SVG" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" fill="none" role="img" aria-label="Vapor macOS App Icon">
  <defs>
    <linearGradient id="vapor-plate" x1="100" y1="100" x2="924" y2="924" gradientUnits="userSpaceOnUse">
      <stop offset="0%" stop-color="#1c1c1c" />
      <stop offset="100%" stop-color="#0d0d0d" />
    </linearGradient>
  </defs>
  <rect x="100" y="100" width="824" height="824" rx="186" fill="url(#vapor-plate)" stroke="#ffffff" stroke-opacity="0.14" stroke-width="4" />
  <g transform="translate(212 212) scale(6.0)">
$INNER_LIGHT
  </g>
</svg>
EOF

# 2. Monochrome black template SVG for macOS menu bar (NSImage.isTemplate = true)
MENUBAR_SVG="$RES_DIR/MenuBarIcon.svg"
cat > "$MENUBAR_SVG" <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" fill="none" role="img" aria-label="Vapor Menu Bar Icon">
$INNER_BLACK
</svg>
EOF

# 3. Rasterize MenuBarIcon.png (18x18) and MenuBarIcon@2x.png (36x36)
rsvg-convert -w 18 -h 18 "$MENUBAR_SVG" -o "$RES_DIR/MenuBarIcon.png"
rsvg-convert -w 36 -h 36 "$MENUBAR_SVG" -o "$RES_DIR/MenuBarIcon@2x.png"

# 4. Build AppIcon.iconset (1024x1024 master -> sips resized PNGs for macOS iconutil compatibility)
TMP_DIR="$(mktemp -d /tmp/vapor-iconset.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT
ICONSET="$TMP_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"

MASTER_PNG="$TMP_DIR/master_1024.png"
rsvg-convert -w 1024 -h 1024 "$APP_ICON_SVG" -o "$MASTER_PNG"

for sz in 16 32 128 256 512; do
  sz2=$((sz * 2))
  sips -z "$sz"  "$sz"  "$MASTER_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sips -z "$sz2" "$sz2" "$MASTER_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done

iconutil -c icns "$ICONSET" -o "$RES_DIR/AppIcon.icns"

echo "Generated macOS Vapor icons in $RES_DIR:"
ls -lh "$RES_DIR/AppIcon.icns" "$RES_DIR/MenuBarIcon.png" "$RES_DIR/MenuBarIcon@2x.png"
