#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

# Code-enforced repo hygiene, supply-chain pinning, and VaporMacCore purity gate.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ $# -gt 1 || ( $# -eq 1 && $1 != --preflight ) ]]; then
  echo 'Usage: bash scripts/verify-repo.sh [--preflight]' >&2
  exit 2
fi

python3 - <<'PY'
import hashlib, json, pathlib, re, sys

root = pathlib.Path(".")
errors = []

# The previous license also included a future MIT grant. Check the title and the grant.
license_text = (root / "LICENSE").read_text(encoding="utf-8")
if (not license_text.startswith("MIT License\n\nCopyright (c) ")
        or "Permission is hereby granted, free of charge," not in license_text
        or "copies or substantial portions of the Software." not in license_text):
    errors.append("LICENSE: include the MIT license for the Apple app sources")

# Dependency notices and the generated SDK files keep the upstream terms.
def check_header(path):
    with path.open("rb") as source:
        header = source.read(256)
    if b"XTE Industries LLC" in header and not re.search(rb"(?m)SPDX-License-Identifier: MIT(?: -->)?$", header):
        errors.append(f"{path}: use the MIT identifier for the app's source")

for manifest in root.glob("Package*.swift"):
    check_header(manifest)
for directory in ("Sources", "Tests", "ios", "scripts"):
    for path in (root / directory).rglob("*"):
        if path.suffix in {".swift", ".sh", ".py", ".m", ".mjs", ".html"} and path.is_file():
            check_header(path)

whistle = root / "Vendor/WhistleEngine/Resources/whistle.cact"
if not whistle.is_file() or hashlib.sha256(whistle.read_bytes()).hexdigest() != "b6e02f048568ac5d01a2042556c658061e699acbc0aa2a1439f52f3d461dffeb":
    errors.append("bundled Whistle does not match the pinned Cactus Compute model")

# Verify the checked-in compiler output and its runtime headers on every platform.
# Reproduce from pinned releases on Apple silicon with scripts/vendor-whistle-runtime.py --check.
generated = root / "Vendor/WhistleRuntime/generated"
runtime_digest = hashlib.sha256()
for file in sorted(generated.rglob("*")):
    if file.is_file():
        runtime_digest.update(str(file.relative_to(generated)).encode() + b"\0" + hashlib.sha256(file.read_bytes()).digest())
if runtime_digest.hexdigest() != "ca5d39c77ca3fcc0721c43a6c103b84c7eafdbd2f71cbc03ae6d1abaa19d2367":
    errors.append("vendored Whistle runtime differs from its pinned generated tree")

# 1. All GitHub Actions workflows must declare permissions and SHA-pin all external uses:
for wf in sorted(root.glob(".github/workflows/*.y*ml")):
    text = wf.read_text(encoding="utf-8")
    if not re.search(r"(?m)^permissions:\s*$", text):
        errors.append(f"{wf}: missing top-level `permissions:` block")
    for idx, line in enumerate(text.splitlines(), 1):
        m = re.match(r"^\s*-?\s*uses:\s*([^\s#]+)", line)
        if m:
            ref = m.group(1)
            if ref.startswith("./"):
                continue
            if ref.startswith("hraness/"):
                errors.append(f"{wf}:{idx}: action `{ref}` uses pre-transfer `hraness/` owner; use `vaportown/`")
            if not re.search(r"@[0-9a-f]{40}$", ref):
                errors.append(f"{wf}:{idx}: action `{ref}` is not pinned to a 40-char commit SHA")

# 2. VaporMacCore must stay pure (no SwiftUI, AppKit, or Sparkle imports — must build on Linux)
forbidden_imports = re.compile(r"(?m)^\s*import\s+(SwiftUI|AppKit|Sparkle|Cocoa)\b")
for swift_file in sorted((root / "Sources" / "VaporMacCore").rglob("*.swift")):
    text = swift_file.read_text(encoding="utf-8")
    m = forbidden_imports.search(text)
    if m:
        errors.append(f"{swift_file}: forbidden UI/macOS import `{m.group(1)}` in pure VaporMacCore")
    # Swift 6.0 can parse @concurrent inside an inactive platform branch
    # even when it contains a nested compiler check. Gate the syntax first.
    lines = text.splitlines()
    # URLRequest construction is portable. Only the Apple transport defines
    # executeRaw, even when FoundationNetworking supplies URLRequest on Linux.
    apple = []
    for number, line in enumerate(lines, 1):
        code = line.partition("//")[0].strip()
        if re.match(r"#(?:else|elseif|endif)\b", code) and apple:
            apple.pop()
        if re.match(r"#(?:if|else|elseif)\b", code):
            apple.append(bool(re.fullmatch(r"#(?:if|elseif)\s+os\((?:macOS|iOS)\)(?:\s*\|\|\s*os\((?:macOS|iOS)\))?", code)))
        if re.search(r"\bexecuteRaw\s*\(", code) and not any(apple):
            errors.append(f"{swift_file}:{number}: put executeRaw in an Apple-only #if branch and keep request builders portable")
        depth = len(apple)
        if not re.match(r"^\s*@concurrent\b", line):
            continue
        previous = lines[number - 2].strip() if number > 1 else ""
        guard = re.fullmatch(r"#if\s+compiler\(\s*>=\s*(\d+)\.(\d+)\s*\)", previous)
        if depth != 1 or not guard or tuple(map(int, guard.groups())) < (6, 2):
            errors.append(f"{swift_file}:{number}: put an outer #if compiler(>=6.2) on the line before @concurrent for Linux")

# 3. No hardcoded personal macOS home paths in Sources/
for swift_file in sorted((root / "Sources").rglob("*.swift")):
    text = swift_file.read_text(encoding="utf-8")
    if "/Users/" in text:
        errors.append(f"{swift_file}: contains hardcoded `/Users/` path")

# 4. The iOS companion ships the same version and build as the Mac app.
models = (root / "Sources" / "VaporMacCore" / "Models.swift").read_text(encoding="utf-8")
ios_project = (root / "ios" / "project.yml").read_text(encoding="utf-8")
mac_version = re.search(r'static let current = "([^"]+)"', models)
mac_build = re.search(r'static let buildNumber = "([^"]+)"', models)
ios_version = re.search(r'MARKETING_VERSION: "([^"]+)"', ios_project)
ios_build = re.search(r'CURRENT_PROJECT_VERSION: "([^"]+)"', ios_project)
if not all((mac_version, mac_build, ios_version, ios_build)):
    errors.append("could not read app versions from Models.swift and ios/project.yml")
elif (mac_version[1], mac_build[1]) != (ios_version[1], ios_build[1]):
    errors.append(f"ios/project.yml is {ios_version[1]} ({ios_build[1]}) but VaporMacVersion is {mac_version[1]} ({mac_build[1]})")

# 5. Install commands use immutable release tags, and the browser one matches the bundled pin.
helpers = (root / "Sources" / "VaporMacCore" / "AccountHelpers.swift").read_text(encoding="utf-8")
pin = json.loads((root / "Resources" / "Builtins" / "browser-release.json").read_text(encoding="utf-8"))
browser_installer = re.search(r'pinnedVersion = "([^"]+)"', helpers)
if not browser_installer or browser_installer[1] != pin["version"]:
    errors.append(f"LocalBrowserDiscovery.pinnedVersion must equal browser-release.json version {pin['version']}")
daemon_pin = re.search(r'pinnedRelease = "([^"]+)"', helpers)
script_pin = re.search(r'VAPOR_PINNED_RELEASE="([^"]+)"', (root / "scripts" / "install.sh").read_text(encoding="utf-8"))
if not daemon_pin or not script_pin or daemon_pin[1] != script_pin[1]:
    errors.append("scripts/install.sh VAPOR_PINNED_RELEASE must equal LocalDaemonDiscovery.pinnedRelease")
if "vaportown/vapor/main/scripts" in (root / "scripts" / "install.sh").read_text(encoding="utf-8"):
    errors.append("scripts/install.sh installs vapor from the mutable main branch; use a release tag")
# Swift 6.0 discovers every Linux test target, even for a single-suite run.
# Its generated wrappers transfer the test case to each isolated async method.
linux_manifest = (root / "Package@swift-6.0.swift").read_text(encoding="utf-8")
test_targets = re.findall(r'\.testTarget\(\s*name:\s*"(\w+)"', linux_manifest)
test_case = re.compile(r"(?m)^(@MainActor\s+)?(?:final\s+)?class\s+(\w+)\s*:\s*XCTestCase\b([^{]*)\{")
test_method = re.compile(r"(@MainActor\s+)?func\s+(test\w+)\s*\(\s*\)\s*(async\s*)?(?:throws\s*)?\{")
for target in test_targets:
    for swift_file in sorted((root / "Tests" / target).rglob("*.swift")):
        # Skip the Apple-only declarations in these shared targets.
        source = []
        skipped = [False]
        for line in swift_file.read_text(encoding="utf-8").splitlines():
            directive = line.strip()
            if directive.startswith("#if "):
                skipped.append(bool(re.fullmatch(
                    r"#if (?:os\(macOS\)(?: \|\| os\(iOS\))?(?: && canImport\(VaporCoreBindings\))?"
                    r"|canImport\((?:CryptoKit|ObjectiveC|VaporCoreBindings)\))", directive)))
            elif directive.startswith(("#else", "#elseif")):
                skipped[-1] = False
            elif directive.startswith("#endif"):
                skipped.pop()
            elif not any(skipped):
                source.append(line.split("//", 1)[0])
        text = "\n".join(source)
        cases = list(test_case.finditer(text))
        for index, case in enumerate(cases):
            end = cases[index + 1].start() if index + 1 < len(cases) else len(text)
            for method in test_method.finditer(text, case.end(), end):
                if not (case[1] or method[1]):
                    continue
                if not method[3]:
                    errors.append(f"{swift_file}: mark @MainActor {method[2]} async for Linux test discovery")
                elif not re.search(r"\bSendable\b", case[3]):
                    errors.append(f"{swift_file}: Linux discovery sends {case[2]} to @MainActor {method[2]}. "
                                  "Use a Sendable test case or isolate a static helper.")
                    break

# Swift 6.3.3 crashes in IRGen when it converts a method directly into an
# isolated setter, including a text field's editor method. Typechecking passes.
binding_method = re.compile(
    r"\bBinding(?:<(?:Bool|String)>)?\s*\(\s*get:\s*\{[^{}]*\}"
    r"\s*,\s*set:\s*(?:\w+\.)*\w+\s*\)"
)
for swift_file in sorted((root / "Sources").rglob("*.swift")):
    source = swift_file.read_text(encoding="utf-8")
    if "raw.githubusercontent.com/vaportown/" in source and "/main/scripts/" in source:
        errors.append(f"{swift_file}: installs from the mutable main branch; use a release tag")
    if binding_method.search(source):
        errors.append(f"{swift_file}: wrap a binding setter in a closure for Swift 6.3.3")

# Core screens use the same Rex interaction primitives on every Apple surface.
screens = list((root / "Sources/VaporApp/MainWindow").glob("*View.swift"))
screens += list((root / "Sources/VaporIOS").glob("*.swift"))
screens += [root / "Sources/VaporUI" / name for name in ("VaporForumWorkspaceView.swift", "VaporMissionWorkspace.swift")]
stock_control = re.compile(r"\b(Menu|NSMenu|NSPopover|Picker|NSPopUpButton|TabView|List|Form|ScrollView)\s*[({]|\.contextMenu\b")
for swift_file in screens:
    source = swift_file.read_text().splitlines()
    for number, line in enumerate(source, 1):
        code = line.split("//", 1)[0]
        if stock_control.search(code):
            errors.append(f"{swift_file}:{number}: use the shared Vapor control or scroller")
        # Navigation stays in the responsive surface. The Debug simulator link
        # opens the system activity sheet, just as the text ShareLink does.
        session_actions = swift_file.name == "IOSSessionsView.swift" and code.strip() in {
            ".sheet(isPresented: $sharingLink) { SampleLinkSheet(id: id) }",
            ".sheet(item: $restoreMenu) { entry in",
            ".sheet(item: $rowMenu, onDismiss: performArchiveAfterMenu) { target in",
            ".sheet(item: Binding(get: { archive.stopOffer(in: store) }, set: { archive.stop = $0 })) { offer in",
        }
        system_document_picker = (
            swift_file.name == "IOSReviewedDocumentPicker.swift"
            and code.strip() == "sheet(item: selection) { selected in"
            and number < len(source) and source[number].lstrip().startswith("IOSReviewedDocumentPicker")
        )
        if (re.search(r"\bsheet\s*\(", code) and swift_file.name != "OnboardingSignInView.swift"
                and not session_actions and not system_document_picker):
            errors.append(f"{swift_file}:{number}: retain navigation in the responsive surface")

# The hardened app needs both to send Apple events; without them Open in Rex cannot pick a session.
if "com.apple.security.automation.apple-events" not in (root / "Resources/Vapor.entitlements").read_text():
    errors.append("Resources/Vapor.entitlements: missing the Apple events entitlement")
if "NSAppleEventsUsageDescription" not in (root / "scripts/bundle-app.sh").read_text():
    errors.append("scripts/bundle-app.sh: missing NSAppleEventsUsageDescription")

if errors:
    print("verify-repo FAILED:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

print("verify-repo OK (workflows SHA-pinned with permissions; VaporMacCore pure; no personal paths; iOS version matches).")
PY

# Run the actual interface scanner before building the app or test bundle.
(
    scratch="$(mktemp -d)"
    trap 'rm -f "$scratch/check-interface"; rmdir "$scratch"' EXIT
    swiftc -parse-as-library -D VAPOR_INTERFACE_PREFLIGHT \
        "$ROOT_DIR/Tests/VaporMacCoreTests/InterfaceWordsTests.swift" -o "$scratch/check-interface"
    "$scratch/check-interface"
)

python3 scripts/model-vendor-icons.py --check
python3 scripts/check-app-core-sdk.py
python3 -IB scripts/test-app-core-sdk.py
python3 scripts/test-codeql-coverage.py
python3 scripts/test-codeql-semantics.py
python3 scripts/test-codeql-database-publisher.py
python3 scripts/test-browser-helper.py
python3 scripts/test-pdf-renderer.py
python3 scripts/test-cut-release.py
python3 -IB scripts/test-desktop-channels.py
python3 -IB scripts/test-sign-vapor-music.py
python3 -IB scripts/test-sign-vapor-desktop.py
python3 -IB scripts/test-vapor-desktop-upgrade.py
python3 scripts/test-ci-scope.py
python3 -IB scripts/test-scroll-report.py
python3 -B -m unittest discover -s scripts/tests -p 'test_session_window*.py'
python3 scripts/test-host-install.py "$@"
python3 scripts/test-speech-model-release.py
python3 scripts/test-stage-browser-release.py
python3 scripts/test-check-budgets.py
python3 scripts/test-check-capture-entries.py --check
python3 scripts/check-shortcut-notation.py
python3 scripts/test-check-shortcut-notation.py
python3 scripts/check-speech-service-bundle.py repo
python3 scripts/test-check-speech-service-bundle.py
python3 scripts/test-bundle-speech-service.py
python3 scripts/test-verify-provisioning.py
python3 scripts/test-ios-share-profile.py
python3 -IB scripts/test-ios-sdk.py
python3 -IB scripts/test-export-ios-home.py
python3 -IB scripts/test-ios-beta-review.py
python3 scripts/verify-provisioning.py repo
python3 scripts/stage-browser-release.py --pin Resources/Builtins/browser-release.json --check-pin
