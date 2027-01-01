#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/scripts/apple-toolchain.sh"
CONFIGURATION="${1:-Debug}"
TARGET="${2:-simulator}"
BUILD_ACTION="build"
SIGNING_FLAGS=("CODE_SIGNING_ALLOWED=NO")
if [[ "${3:-}" == "--for-testing" ]]; then
  BUILD_ACTION="build-for-testing"
  SIGNING_FLAGS=("CODE_SIGN_IDENTITY=-" "CODE_SIGNING_REQUIRED=NO")
elif [[ -n "${3:-}" ]]; then
  echo "Unexpected third argument: ${3}" >&2
  exit 2
fi
case "$CONFIGURATION" in Debug|Release) ;; *) echo "Expected Debug or Release" >&2; exit 2 ;; esac
case "$TARGET" in
  # Every Mac that runs these journeys is arm64; a generic build also compiles x86_64.
  simulator) PLATFORM='iOS Simulator'; SDK=iphonesimulator; BUILD_DIR="$ROOT_DIR/dist/ios-$CONFIGURATION" ;;
  device) PLATFORM=iOS; SDK=iphoneos; BUILD_DIR="$ROOT_DIR/dist/ios-device-$CONFIGURATION" ;;
  *) echo "Expected simulator or device" >&2; exit 2 ;;
esac
PRODUCT="$BUILD_DIR/Build/Products/$CONFIGURATION-$SDK/Vapor.app"
cd "$ROOT_DIR/ios"
xcodegen generate --spec project.yml
python3 - <<'PY'
import plistlib
with open('VaporIOS.entitlements', 'rb') as f:
    signing = plistlib.load(f)
assert signing['aps-environment'] == '$(APNS_ENVIRONMENT)', 'XcodeGen dropped APNs entitlement'
assert signing['com.apple.security.application-groups'] == ['group.com.hraness.models', 'group.town.vapor.prompt-share']
with open('Share.entitlements', 'rb') as f:
    assert plistlib.load(f) == {'com.apple.security.application-groups': ['group.town.vapor.prompt-share']}
with open('Info.plist', 'rb') as f:
    info = plistlib.load(f)
assert info['CFBundleVersion'] == '$(CURRENT_PROJECT_VERSION)'
assert info['CFBundleShortVersionString'] == '$(MARKETING_VERSION)'
PY
# The generated app project consumes the same transitive pins as the Mac product.
mkdir -p VaporIOS.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
cp "$ROOT_DIR/Package.resolved" VaporIOS.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
xcodebuild -onlyUsePackageVersionsFromResolvedFile -quiet -project VaporIOS.xcodeproj -scheme VaporIOS \
  -configuration "$CONFIGURATION" -destination "generic/platform=$PLATFORM" \
  -derivedDataPath "$BUILD_DIR" ARCHS=arm64 "${SIGNING_FLAGS[@]}" "$BUILD_ACTION"
if [[ "$CONFIGURATION" == Release || "${GITHUB_ACTIONS:-}" == true ]]; then
  python3 "$ROOT_DIR/scripts/check-ios-sdk.py" "$PRODUCT" "$SDK"
fi
cmp "$ROOT_DIR/LICENSE" "$PRODUCT/LICENSE"
cmp "$ROOT_DIR/Resources/Builtins/VaporSwift-NOTICES.txt" "$PRODUCT/VaporSwift-NOTICES.txt"
cmp "$ROOT_DIR/Resources/Builtins/VaporAppCore-NOTICES.txt" "$PRODUCT/VaporAppCore-NOTICES.txt"
python3 "$ROOT_DIR/scripts/check-apple-sqlite.py" "$PRODUCT" "$SDK"
cmp "$ROOT_DIR/Vendor/WhistleEngine/Resources/whistle.cact" "$PRODUCT/VaporMac_WhistleEngine.bundle/whistle.cact"
cmp "$ROOT_DIR/Vendor/WhistleEngine/Resources/Whistle-NOTICES.txt" "$PRODUCT/VaporMac_WhistleEngine.bundle/Whistle-NOTICES.txt"
test -s "$PRODUCT/mlx-swift_Cmlx.bundle/default.metallib"
test -s "$PRODUCT/VaporMac_VaporML.bundle/model-catalog.json"
test -s "$PRODUCT/VaporMac_VaporUI.bundle/Assets.car"
for resource in IBMPlexSans-Regular.otf IBMPlexSerif-Regular.otf IBMPlexMono-Regular.otf LICENSE.txt; do
  test -s "$PRODUCT/VaporUITokens_VaporUITokens.bundle/Plex/$resource"
done
python3 - "$PRODUCT/Info.plist" "$CONFIGURATION" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    info = plistlib.load(f)
assert info['CFBundleIdentifier'] == 'town.vapor.ios'
from pathlib import Path
with (Path(sys.argv[1]).parent / 'PlugIns/Share.appex/Info.plist').open('rb') as f:
    share = plistlib.load(f)
assert share['CFBundleIdentifier'] == 'town.vapor.ios.share'
assert share['CFBundleVersion'] == info['CFBundleVersion']
assert share['CFBundleShortVersionString'] == info['CFBundleShortVersionString']
assert share['NSExtension']['NSExtensionPointIdentifier'] == 'com.apple.share-services'
with (Path(sys.argv[1]).parent / 'PlugIns/Share.appex/PrivacyInfo.xcprivacy').open('rb') as f:
    share_privacy = plistlib.load(f)
assert share_privacy['NSPrivacyAccessedAPITypes'] == [{'NSPrivacyAccessedAPIType': 'NSPrivacyAccessedAPICategoryFileTimestamp',
                                                       'NSPrivacyAccessedAPITypeReasons': ['C617.1', '3B52.1']}]
assert info['BGTaskSchedulerPermittedIdentifiers'] == ['town.vapor.ios.dictation.*']
assert info['UIBackgroundModes'] == ['processing', 'audio']
assert any('vapor' in item['CFBundleURLSchemes'] for item in info['CFBundleURLTypes'])
assert '$(' not in info['CFBundleVersion']
expected = 'development' if sys.argv[2] == 'Debug' else 'production'
assert info['VaporAPNSEnvironment'] == expected
# App Store readiness: export compliance answer and the privacy manifest ship in the bundle.
assert info['ITSAppUsesNonExemptEncryption'] is False
import os
with open(os.path.join(os.path.dirname(sys.argv[1]), 'PrivacyInfo.xcprivacy'), 'rb') as f:
    privacy = plistlib.load(f)
assert privacy['NSPrivacyTracking'] is False and privacy['NSPrivacyTrackingDomains'] == []
reasons = {t['NSPrivacyAccessedAPIType']: t['NSPrivacyAccessedAPITypeReasons'] for t in privacy['NSPrivacyAccessedAPITypes']}
# Model downloads in mlx-swift-lm and FluidAudio read volumeAvailableCapacity* before writing.
assert reasons.get('NSPrivacyAccessedAPICategoryUserDefaults') == ['CA92.1'], reasons
assert reasons.get('NSPrivacyAccessedAPICategoryFileTimestamp') == ['C617.1', '3B52.1'], reasons
assert reasons.get('NSPrivacyAccessedAPICategoryDiskSpace') == ['E174.1'], reasons
assert not any(t['NSPrivacyCollectedDataTypeTracking'] for t in privacy['NSPrivacyCollectedDataTypes'])
print(f"iOS {sys.argv[2]} build, bundled Metal and APNs configuration verified at {sys.argv[1]}.")
PY
