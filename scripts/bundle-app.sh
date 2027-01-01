#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODELS_FILE="$ROOT_DIR/Sources/VaporMacCore/Models.swift"

usage() {
  cat <<'EOF'
Usage: scripts/bundle-app.sh [options]

Options:
  --out <app-path>               Output .app bundle path (default: dist/Vapor.app)
  --version <semver>             CFBundleShortVersionString (default: read from Models.swift)
  --build-number <number>        CFBundleVersion (default: read from Models.swift)
  --binary <path>                Pre-built Vapor with VaporPDFRenderer beside it (default: build both)
  --speech-service <path>        Pre-built VaporSpeech executable path (default: beside --binary, or built)
  --browser-app <app-path>       Optional stable VaporBrowser.app >= 0.3.3 to bundle in Contents/Helpers/
  --preserve-browser-signature   Preserve an independently admitted Browser's signed bytes
  --claude-reset-app <app-path>  Optional VaporClaudeReset.app to bundle in Contents/Helpers/
  --skip-builtins                Do not bundle built-in helper apps
  -h, --help                     Show this help
EOF
}

extract_swift_const() {
  local name="$1"
  sed -nE "s/^[[:space:]]*public static let ${name} = \"([^\"]+)\"/\1/p" "$MODELS_FILE" | head -n 1
}

OUT_PATH="$ROOT_DIR/dist/Vapor.app"
VERSION=""
BUILD_NUMBER=""
BINARY_PATH=""
SPEECH_SERVICE_PATH=""
BROWSER_APP="${VAPOR_BROWSER_APP:-}"
BROWSER_APP_EXPLICIT=0
CLAUDE_RESET_APP="${VAPOR_CLAUDE_RESET_APP:-}"
SKIP_BUILTINS=0
PRESERVE_BROWSER_SIGNATURE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      OUT_PATH="$2"
      shift 2
      ;;
    --version)
      VERSION="$2"
      shift 2
      ;;
    --build-number)
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --binary)
      BINARY_PATH="$2"
      shift 2
      ;;
    --speech-service)
      SPEECH_SERVICE_PATH="$2"
      shift 2
      ;;
    --browser-app)
      BROWSER_APP="$2"
      BROWSER_APP_EXPLICIT=1
      shift 2
      ;;
    --claude-reset-app)
      CLAUDE_RESET_APP="$2"
      shift 2
      ;;
    --preserve-browser-signature)
      PRESERVE_BROWSER_SIGNATURE=1
      shift
      ;;
    --skip-builtins)
      SKIP_BUILTINS=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$VERSION" ]]; then
  VERSION="$(extract_swift_const current)"
fi
if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$(extract_swift_const buildNumber)"
fi
SPARKLE_PUBLIC_KEY="$(extract_swift_const sparklePublicKey)"

if [[ -z "$VERSION" || -z "$BUILD_NUMBER" || -z "$SPARKLE_PUBLIC_KEY" ]]; then
  echo "error: failed to read version/build/Sparkle key from $MODELS_FILE" >&2
  exit 1
fi

if [[ "$OUT_PATH" != *.app ]]; then
  OUT_PATH="${OUT_PATH%/}/Vapor.app"
fi

if [[ "$PRESERVE_BROWSER_SIGNATURE" -eq 1 && ( "$SKIP_BUILTINS" -ne 0 || "$BROWSER_APP_EXPLICIT" -ne 1 ) ]]; then
  echo "error: preserving Browser bytes requires an explicit admitted helper" >&2
  exit 1
fi

# Resolve and validate helpers before building or replacing an existing artifact.
# Signature/provenance qualification remains with release admission and the
# existing inside-out signing/verification below; this enforces compatibility.
if [[ "$SKIP_BUILTINS" -eq 0 ]]; then
  if [[ -z "$BROWSER_APP" ]]; then
    for candidate in "$HOME/Applications/VaporBrowser.app" "/Applications/VaporBrowser.app"; do
      if [[ -d "$candidate" ]]; then
        BROWSER_APP="$candidate"
        break
      fi
    done
  fi
  if [[ -n "$BROWSER_APP" ]]; then
    python3 "$ROOT_DIR/scripts/verify-browser-helper.py" "$BROWSER_APP"
  fi
  if [[ -z "$CLAUDE_RESET_APP" ]]; then
    for candidate in "$HOME/Applications/VaporClaudeReset.app" "/Applications/VaporClaudeReset.app"; do
      if [[ -d "$candidate" ]]; then
        CLAUDE_RESET_APP="$candidate"
        break
      fi
    done
  fi
fi

if [[ "$PRESERVE_BROWSER_SIGNATURE" -eq 1 ]]; then
  codesign --verify --deep --strict "$BROWSER_APP"
fi

if [[ -z "$BINARY_PATH" ]]; then
  echo "Building Vapor (release)..."
  source "$ROOT_DIR/scripts/apple-toolchain.sh"
  vapor_swift_build --package-path "$ROOT_DIR" -c release --product Vapor
  vapor_swift_build --package-path "$ROOT_DIR" -c release --product VaporSpeech
  vapor_swift_build --package-path "$ROOT_DIR" -c release --product VaporPDFRenderer
  BIN_DIR="$(vapor_swift_build --package-path "$ROOT_DIR" -c release --show-bin-path)"
  BINARY_PATH="$BIN_DIR/Vapor"
fi
if [[ -z "$SPEECH_SERVICE_PATH" ]]; then
  SPEECH_SERVICE_PATH="$(dirname "$BINARY_PATH")/VaporSpeech"
fi

if [[ ! -x "$BINARY_PATH" ]]; then
  echo "error: Vapor binary not found or not executable at $BINARY_PATH" >&2
  exit 1
fi
if [[ ! -x "$SPEECH_SERVICE_PATH" ]]; then
  echo "error: VaporSpeech binary not found or not executable at $SPEECH_SERVICE_PATH" >&2
  exit 1
fi

PDF_PRODUCT="$(dirname "$BINARY_PATH")/VaporPDFRenderer"
if [[ ! -f "$PDF_PRODUCT" || ! -x "$PDF_PRODUCT" || -L "$PDF_PRODUCT" ]]; then
  echo "error: expected a VaporPDFRenderer executable at $PDF_PRODUCT" >&2
  exit 1
fi

SPARKLE_SRC="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
if [[ ! -d "$SPARKLE_SRC" ]]; then
  echo "error: Sparkle.framework not found at $SPARKLE_SRC" >&2
  exit 1
fi

# Assemble a sibling first so failed resource checks, signing, or notarization
# preflight leave the previously installed bundle recoverable.
FINAL_PATH="$OUT_PATH"
mkdir -p "$(dirname "$FINAL_PATH")"
STAGE="$(mktemp -d "$(dirname "$FINAL_PATH")/.vapor-package.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
OUT_PATH="$STAGE/$(basename "$FINAL_PATH")"
echo "Bundling $FINAL_PATH (v$VERSION, build $BUILD_NUMBER)..."
mkdir -p "$OUT_PATH/Contents/MacOS" "$OUT_PATH/Contents/Frameworks" "$OUT_PATH/Contents/Resources"

cp "$BINARY_PATH" "$OUT_PATH/Contents/MacOS/Vapor"
chmod 755 "$OUT_PATH/Contents/MacOS/Vapor"
PDF_BIN="$OUT_PATH/Contents/MacOS/VaporPDFRenderer"
cp "$PDF_PRODUCT" "$PDF_BIN"
chmod 755 "$PDF_BIN"

# Copy macOS AppIcon.icns, menu bar template icons, and SwiftPM resource bundle if present
RES_SRC="$ROOT_DIR/Sources/VaporApp/Resources"
if [[ -f "$RES_SRC/AppIcon.icns" ]]; then
  cp "$RES_SRC/AppIcon.icns" "$OUT_PATH/Contents/Resources/AppIcon.icns"
fi
for icon_png in MenuBarIcon.png MenuBarIcon@2x.png; do
  if [[ -f "$RES_SRC/$icon_png" ]]; then
    cp "$RES_SRC/$icon_png" "$OUT_PATH/Contents/Resources/$icon_png"
  fi
done
if [[ -d "$RES_SRC/Fonts" ]]; then
  mkdir -p "$OUT_PATH/Contents/Resources/Fonts"
  for font_ttf in "$RES_SRC/Fonts"/*.ttf; do
    if [[ -f "$font_ttf" ]]; then
      cp "$font_ttf" "$OUT_PATH/Contents/Resources/Fonts/"
    fi
  done
fi
# SwiftPM may nest resource bundles in the built tool's resources directory.
# The ASR-only FluidAudio dependency disables its TTS trait and G2P lexicon.
# The Hub bundle has tokenizer defaults and Crypto ships its Apple privacy manifest.
PRODUCT_DIR="$(dirname "$BINARY_PATH")"
for bundle in VaporMac_VaporApp VaporMac_VaporUI VaporMac_VaporML VaporMac_ClefFlash VaporMac_WhistleEngine VaporUITokens_VaporUITokens swift-transformers_Hub swift-crypto_Crypto; do
  source_bundle="$PRODUCT_DIR/$bundle.bundle"
  [[ -d "$source_bundle" ]] || source_bundle="$PRODUCT_DIR/../Resources/$bundle.bundle"
  [[ -d "$source_bundle" ]] || { echo "Missing SwiftPM resources: $bundle.bundle" >&2; exit 1; }
  ditto "$source_bundle" "$OUT_PATH/Contents/Resources/$bundle.bundle"
done
test -s "$OUT_PATH/Contents/Resources/VaporMac_VaporUI.bundle/Contents/Resources/Assets.car"
plex_resources="$OUT_PATH/Contents/Resources/VaporUITokens_VaporUITokens.bundle/Contents/Resources/Plex"
for resource in IBMPlexSans-Regular.otf IBMPlexSerif-Regular.otf IBMPlexMono-Regular.otf LICENSE.txt; do
  test -s "$plex_resources/$resource"
done
whistle_resources="$OUT_PATH/Contents/Resources/VaporMac_WhistleEngine.bundle/Contents/Resources"
for resource in whistle.cact Whistle-NOTICES.txt; do
  cmp "$ROOT_DIR/Vendor/WhistleEngine/Resources/$resource" "$whistle_resources/$resource"
done
shader_bundle="$PRODUCT_DIR/mlx-swift_Cmlx.bundle"
[[ -d "$shader_bundle" ]] || shader_bundle="$PRODUCT_DIR/../Resources/mlx-swift_Cmlx.bundle"
if [[ -s "$shader_bundle/Contents/Resources/default.metallib" ]]; then
  ditto "$shader_bundle" "$OUT_PATH/Contents/Resources/mlx-swift_Cmlx.bundle"
else
  # An explicitly supplied executable may come from the command-line-only build engine.
  python3 "$ROOT_DIR/scripts/build-mlx-kernels.py" "$OUT_PATH/Contents/Resources/mlx-swift_Cmlx.bundle"
fi
# Ship license and notice files alongside the code whose weights remain optional.
cp "$ROOT_DIR/scripts/install.sh" "$OUT_PATH/Contents/Resources/install-vapor.sh"
cp "$ROOT_DIR/LICENSE" "$OUT_PATH/Contents/Resources/LICENSE"
LICENSES="$OUT_PATH/Contents/Resources/ThirdPartyLicenses"
mkdir -p "$LICENSES"
cp "$ROOT_DIR/Resources/Builtins/VaporAppCore-NOTICES.txt" "$LICENSES/"
python3 "$ROOT_DIR/scripts/swift-notices.py" --check
cp "$ROOT_DIR/Resources/Builtins/VaporSwift-NOTICES.txt" "$LICENSES/"
ditto "$SPARKLE_SRC" "$OUT_PATH/Contents/Frameworks/Sparkle.framework"

# Bundle built-in helper apps (VaporBrowser.app & VaporClaudeReset.app) when available.
if [[ "$SKIP_BUILTINS" -eq 0 ]]; then
  if [[ -n "$BROWSER_APP" && -d "$BROWSER_APP" ]]; then
    mkdir -p "$OUT_PATH/Contents/Helpers"
    echo "Bundling built-in VaporBrowser.app from $BROWSER_APP..."
    ditto "$BROWSER_APP" "$OUT_PATH/Contents/Helpers/VaporBrowser.app"
  fi
  if [[ -n "$CLAUDE_RESET_APP" && -d "$CLAUDE_RESET_APP" ]]; then
    mkdir -p "$OUT_PATH/Contents/Helpers"
    echo "Bundling built-in VaporClaudeReset.app from $CLAUDE_RESET_APP..."
    ditto "$CLAUDE_RESET_APP" "$OUT_PATH/Contents/Helpers/VaporClaudeReset.app"
  fi
fi

# Only the hosted release marks the bundle official; with the Developer ID signature check
# this is what lets the app send telemetry (debug, local, and fork builds never do).
OFFICIAL_BUILD_KEY=""
if [[ "${VAPOR_OFFICIAL_BUILD:-0}" == "1" ]]; then
  OFFICIAL_BUILD_KEY="<key>VaporOfficialBuild</key><true/>"
fi

cat > "$OUT_PATH/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>ATSApplicationFontsPath</key>
  <string>Fonts</string>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Vapor</string>
  <key>CFBundleExecutable</key>
  <string>Vapor</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>town.vapor.mac</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>CFBundleURLName</key><string>town.vapor.workspace</string>
    <key>CFBundleURLSchemes</key><array><string>vapor</string></array>
  </dict></array>
  <key>VaporTerminalDictationProtocol</key>
  <integer>1</integer>
  <key>VaporTerminalMeetingProtocol</key>
  <integer>1</integer>
  <key>VaporAgentsProtocolVersion</key>
  <integer>1</integer>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Vapor</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>VaporPDFRendererHashes</key>
  <string/>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Show the session you open in Rex.</string>
  <key>NSBonjourServices</key>
  <array><string>_vapor-reads._tcp</string><string>_vapor-edit._tcp</string><string>_vapor-phone._tcp</string></array>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Read and reply to sessions, review Mission schedules and prompts, or share selected summaries, replies, images, files, folders, and links with your nearby iPhone over an encrypted connection.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Vapor turns your speech into text on this device. Audio is not sent to any speech service.</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © 2026 XTE Industries LLC.</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>
  <key>SUFeedURL</key>
  <string>https://github.com/vaportown/vapor-mac/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key>
  <string>${SPARKLE_PUBLIC_KEY}</string>
  ${OFFICIAL_BUILD_KEY}
</dict>
</plist>
EOF

# The speech service, Contents/XPCServices/VaporSpeech.xpc. It captures nothing in this build.
bash "$ROOT_DIR/scripts/bundle-speech-service.sh" assemble "$OUT_PATH" "$SPEECH_SERVICE_PATH"

# SwiftPM command-line products lack an app bundle's Copy Swift Libraries phase.
# Use the selected Xcode runtime, so older supported Macs can load the app with
# no developer tools installed.
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == */CommandLineTools ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
swiftc_path="$(xcrun --toolchain com.apple.dt.toolchain.XcodeDefault --find swiftc)"
toolchain_lib="$(dirname "$(dirname "$swiftc_path")")/lib"
runtime_sources=()
for runtime_dir in "$toolchain_lib"/swift-*/macosx; do
  [[ -d "$runtime_dir" ]] && runtime_sources+=(--source-libraries "$runtime_dir")
done
xcrun swift-stdlib-tool --copy --platform macosx --scan-executable "$OUT_PATH/Contents/MacOS/Vapor" --scan-executable "$PDF_BIN" \
  --destination "$OUT_PATH/Contents/Frameworks" "${runtime_sources[@]}"
required_runtimes="$(otool -L "$OUT_PATH/Contents/MacOS/Vapor" "$PDF_BIN" | awk 'index($1, "@rpath/libswift") == 1 && $1 ~ /\.dylib$/ { print substr($1, 8) }')"
while IFS= read -r runtime_name; do
  [[ -n "$runtime_name" ]] || continue
  [[ "$runtime_name" != */* && -f "$OUT_PATH/Contents/Frameworks/$runtime_name" ]] || {
    echo "Missing back-deployed Swift runtime: $runtime_name" >&2
    exit 1
  }
done <<< "$required_runtimes"

# Remove build-host paths and resolve application frameworks within the bundle.
EXEC_BIN="$OUT_PATH/Contents/MacOS/Vapor"
for binary in "$EXEC_BIN" "$PDF_BIN"; do
  HAS_FRAMEWORKS_RPATH=0
  while IFS= read -r rpath; do
    [[ -z "$rpath" ]] && continue
    if [[ "$rpath" == "@executable_path/../Frameworks" ]]; then
      HAS_FRAMEWORKS_RPATH=1
    elif [[ "$rpath" == *".build/"* || "$rpath" == /*.xctoolchain/* ]]; then
      install_name_tool -delete_rpath "$rpath" "$binary"
    fi
  done < <(
    otool -l "$binary" | awk '
      $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
      in_rpath && $1 == "path" { print $2; in_rpath = 0 }
    '
  )

  if [[ "$HAS_FRAMEWORKS_RPATH" -eq 0 ]]; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$binary"
  fi
done

# Strictly inside-out signing (never --deep).
sign_item() {
  local target="$1"
  shift
  local args=(--force)
  if [[ -n "${APPLE_DEVELOPER_ID:-}" ]]; then
    args+=(--sign "$APPLE_DEVELOPER_ID" --options runtime --timestamp)
    if [[ -n "${SIGNING_KEYCHAIN_PATH:-}" ]]; then
      args+=(--keychain "$SIGNING_KEYCHAIN_PATH")
    fi
  else
    args+=(--sign -)
  fi
  codesign "${args[@]}" "$@" "$target"
}

sign_sparkle_framework() {
  local fw="$1"
  local ver="$fw/Versions/B"
  [[ -d "$ver" ]] || return 0
  [[ -d "$ver/XPCServices/Installer.xpc" ]] && sign_item "$ver/XPCServices/Installer.xpc"
  [[ -d "$ver/XPCServices/Downloader.xpc" ]] && sign_item "$ver/XPCServices/Downloader.xpc" --preserve-metadata=entitlements
  [[ -f "$ver/Autoupdate" ]] && sign_item "$ver/Autoupdate"
  [[ -f "$ver/Updater.app/Contents/MacOS/Updater" ]] && sign_item "$ver/Updater.app/Contents/MacOS/Updater"
  [[ -d "$ver/Updater.app" ]] && sign_item "$ver/Updater.app"
  sign_item "$fw"
}

sign_helper_app() {
  local helper="$1"
  [[ -d "$helper" ]] || return 0
  if [[ -d "$helper/Contents/Frameworks/Sparkle.framework" ]]; then
    sign_sparkle_framework "$helper/Contents/Frameworks/Sparkle.framework"
  fi
  if [[ -d "$helper/Contents/MacOS" ]]; then
    for bin in "$helper/Contents/MacOS"/*; do
      [[ -f "$bin" ]] && sign_item "$bin"
    done
  fi
  sign_item "$helper"
}

SPARKLE_FW="$OUT_PATH/Contents/Frameworks/Sparkle.framework"

echo "Signing helpers, Sparkle.framework, and Vapor.app inside-out..."
if [[ -d "$OUT_PATH/Contents/Helpers" ]]; then
  for helper_app in "$OUT_PATH/Contents/Helpers"/*.app; do
    [[ -d "$helper_app" ]] || continue
    if [[ "$PRESERVE_BROWSER_SIGNATURE" -eq 1 && "$(basename "$helper_app")" == "VaporBrowser.app" ]]; then
      echo "Preserving the admitted VaporBrowser signature..."
      codesign --verify --deep --strict "$helper_app"
    else
      sign_helper_app "$helper_app"
    fi
  done
fi
sign_sparkle_framework "$SPARKLE_FW"
for runtime in "$OUT_PATH/Contents/Frameworks"/libswift*.dylib; do
  [[ ! -f "$runtime" ]] || sign_item "$runtime"
done
bash "$ROOT_DIR/scripts/bundle-speech-service.sh" sign "$OUT_PATH"
# Seal each renderer slice's code identity in the parent before signing it.
sign_item "$PDF_BIN"
renderer_hashes="$(python3 "$ROOT_DIR/scripts/verify-app-linkage.py" --pdf-hashes "$PDF_BIN")"
plutil -replace VaporPDFRendererHashes -string "$renderer_hashes" "$OUT_PATH/Contents/Info.plist"
sign_item "$EXEC_BIN"
if [[ -n "${APPLE_DEVELOPER_ID:-}" ]]; then
  # The profile grants the restricted entitlements (time-sensitive notifications) to this
  # Developer ID certificate. It is sealed into the signature, so it goes in before the outer sign.
  cp "$ROOT_DIR/Resources/Vapor.provisionprofile" "$OUT_PATH/Contents/embedded.provisionprofile"
  sign_item "$OUT_PATH" --entitlements "$ROOT_DIR/Resources/Vapor.entitlements"
else
  sign_item "$OUT_PATH"
fi

echo "Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$OUT_PATH"
python3 "$ROOT_DIR/scripts/verify-app-linkage.py" "$OUT_PATH"
python3 "$ROOT_DIR/scripts/check-apple-sqlite.py" "$OUT_PATH" macosx
python3 "$ROOT_DIR/scripts/check-speech-service-bundle.py" bundle "$OUT_PATH"
if [[ "$PRESERVE_BROWSER_SIGNATURE" -eq 1 ]]; then
  python3 "$ROOT_DIR/scripts/verify-embedded-browser.py" "$BROWSER_APP" "$OUT_PATH/Contents/Helpers/VaporBrowser.app"
fi
# macOS kills an app at exec when its profile does not grant a restricted entitlement for its
# certificate. Check the profile, then exec the signed binary, before anything is published.
if [[ -n "${APPLE_DEVELOPER_ID:-}" ]]; then
  python3 "$ROOT_DIR/scripts/verify-provisioning.py" app "$OUT_PATH"
else
  python3 "$ROOT_DIR/scripts/verify-provisioning.py" unsigned "$OUT_PATH"
fi
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  # Check the private socket location during PR packaging. Only an official
  # release probes the signed helper, using that same fresh directory.
  (
    target=--check-home
    if [[ "${VAPOR_OFFICIAL_BUILD:-0}" == 1 ]]; then
      test -n "${APPLE_DEVELOPER_ID:-}"
      target="$OUT_PATH"
    fi
    unset GH_TOKEN GITHUB_TOKEN APPLE_DEVELOPER_ID SIGNING_KEYCHAIN_PATH
    xcrun swiftc -swift-version 6 -parse-as-library -j 2 -whole-module-optimization \
      -target "$(uname -m)-apple-macos14.0" -module-name VaporAgents \
      "$ROOT_DIR"/.build/checkouts/vapor/swift/VaporAgents/*.swift \
      "$ROOT_DIR/scripts/check-signed-agent.swift" -o "$STAGE/check-signed-agent"
    home="$(mktemp -d /private/tmp/vapor-agent.XXXXXX)"
    trap 'rm -rf "$home"' EXIT
    CFFIXED_USER_HOME="$home" "$STAGE/check-signed-agent" "$target"
  )
fi
# Both bundle paths are on the destination volume. An interrupted replacement
# leaves either the previous complete app or the validated candidate installed.
python3 "$ROOT_DIR/scripts/publish-app-bundle.py" "$OUT_PATH" "$FINAL_PATH"
echo "Successfully bundled $FINAL_PATH"
