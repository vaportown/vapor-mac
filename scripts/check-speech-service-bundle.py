#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Check the speech service's place in Vapor.app, and its committed sources.

  repo        The committed files: Resources/SpeechService/ (Info.plist, entitlements, launch
              constraints) and Resources/Vapor.entitlements. Runs on Linux.
  bundle APP  A built Vapor.app, ad hoc or Developer ID signed: everything `repo` checks, as
              built and signed into Contents/XPCServices/VaporSpeech.xpc.

What it checks:
- The service is Contents/XPCServices/VaporSpeech.xpc, the bundle's only XPC service, with the
  Info.plist keys of Resources/SpeechService/Info.plist and nothing else: bundle id
  town.vapor.mac.speech, package type XPC!, ServiceType Application, JoinExistingSession, and
  the app's versions, minimum system, and microphone usage string.
- Its executable hands the process to xpc_main, keeps no build path, links only libraries of
  LIBRARIES (the system's, plus the capture set: AVFAudio for the microphone, CoreAudio for its
  device, IOKit for sleep, SystemConfiguration for the console user, and the Swift overlays seen
  linked; no speech or screen capture framework), imports exactly
  the capture symbols pinned for it in check-capture-entries.py and no run-time lookup, and
  names no selector that loads a bundle or looks a class up in one.
- It is signed with the hardened runtime, exactly the entitlements of
  Resources/SpeechService/VaporSpeech.entitlements, and two launch constraints: its parent is
  launchd (is-init-proc), and its responsible process is Vapor (team and signing identifier in
  a Developer ID build; the signing identifier alone ad hoc, which has no team).
- A helper other than the app or the speech service cannot claim the speech session Keychain
  group, including through a wildcard. Inspect the signed entitlements of each architecture.
- No com.apple.security.cs.* entitlement, in the committed files or in any signed Mach-O file of
  the bundle.
- The service is signed the way the app is: both ad hoc, or both Developer ID by the team. A
  Developer ID signed bundle holds none of the debug builds' requirement strings, and holds the
  release ones: the service requires the app's, the app requires the service's.

What it cannot check without Apple's systems or a run: that the kernel refuses a direct launch
(scripts/speech-service-real-mac-checks.sh does, on a signed build), notarization, and the
provisioning profile the service will need for its keychain access group.
"""
import pathlib
import plistlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SERVICE = ROOT / "Resources/SpeechService"
APP_ENTITLEMENTS = ROOT / "Resources/Vapor.entitlements"
SERVICE_PATH = "Contents/XPCServices/VaporSpeech.xpc"
EXECUTABLE = f"{SERVICE_PATH}/Contents/MacOS/VaporSpeech"
SERVICE_ID = "town.vapor.mac.speech"
APP_ID = "town.vapor.mac"
TEAM = "8AAP53VTW3"
SESSION_GROUP = TEAM + ".town.vapor.mac.speech-session"
DEBUG_MARKER = b"/* debug build, signed ad hoc */"
EXCEPTION = "com.apple.security.cs."
# The keys the template sets, and the ones bundle-app.sh copies from the app's Info.plist.
COPIED = ("CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion", "NSMicrophoneUsageDescription")
SERVICE_ENTITLEMENTS = {"com.apple.security.device.audio-input", "com.apple.security.application-groups"}
# The Swift overlays AVFAudio's interface pulls in, only those seen linked: CoreAudio, CoreMIDI,
# Metal, and simd with the local SDK, and CoreMedia's and UniformTypeIdentifiers' too with CI's.
# Any other fails.
SWIFT_OVERLAYS = ("CoreAudio", "CoreMedia", "CoreMIDI", "Metal", "simd", "UniformTypeIdentifiers")
# The libraries the service links today, exactly: libSystem, libobjc, Foundation and CryptoKit,
# and the Swift runtime. A build may link fewer (CoreFoundation is a release-only link).
LIBRARIES = {
    "/usr/lib/libSystem.B.dylib", "/usr/lib/libobjc.A.dylib",
    "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation",
    "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation",
    "/System/Library/Frameworks/CryptoKit.framework/Versions/A/CryptoKit",
    # The capture set: the microphone through AVAudioEngine, its device's UID and name through
    # CoreAudio, sleep through IOKit, and the console user through SystemConfiguration.
    "/System/Library/Frameworks/AVFAudio.framework/Versions/A/AVFAudio",
    "/System/Library/Frameworks/CoreAudio.framework/Versions/A/CoreAudio",
    "/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit",
    "/System/Library/Frameworks/SystemConfiguration.framework/Versions/A/SystemConfiguration",
} | {f"/usr/lib/swift/libswift{name}.dylib" for name in ("Core", "CoreFoundation", "Darwin", "Dispatch", "IOKit", "ObjectiveC", "XPC", "os")} \
  | {f"/usr/lib/swift/libswift{name}.dylib" for name in SWIFT_OVERLAYS}
# Selectors that load a bundle's code or look a class up in one: with `NSBundle`, which the
# service imports for its own Info.plist, they would reach a capture framework by path.
BUNDLE_LOADING = {"load", "loadAndReturnError:", "preflightAndReturnError:", "classNamed:", "principalClass", "bundleWithPath:",
                  "bundleWithURL:", "bundleWithIdentifier:", "initWithPath:", "initWithURL:", "allBundles", "allFrameworks"}
REQUIREMENTS = ROOT / "Sources/VaporSpeechXPC/SpeechServiceRequirement.swift"
MACH_O_MAGIC = {b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
                b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}


def load(path):
    with open(path, "rb") as source:
        return plistlib.load(source)


def exceptions(entitlements, where):
    return [f"{where} claims {key}" for key in sorted(entitlements) if key.startswith(EXCEPTION)]


def check_repo(root=ROOT):
    """Problems with the committed files."""
    service = root / "Resources/SpeechService"
    problems = []
    info = load(service / "Info.plist")
    expected = {"CFBundleIdentifier": SERVICE_ID, "CFBundlePackageType": "XPC!", "CFBundleExecutable": "VaporSpeech",
                "XPCService": {"ServiceType": "Application", "JoinExistingSession": True}}
    for key, value in expected.items():
        if info.get(key) != value:
            problems.append(f"Info.plist {key} is {info.get(key)!r}, expected {value!r}")
    if "CFBundleURLTypes" in info or "CFBundleDocumentTypes" in info:
        problems.append("Info.plist names URL or document types")
    entitlements = load(service / "VaporSpeech.entitlements")
    app = load(root / "Resources/Vapor.entitlements")
    problems += exceptions(entitlements, "VaporSpeech.entitlements") + exceptions(app, "Vapor.entitlements")
    if set(entitlements) != SERVICE_ENTITLEMENTS:
        problems.append(f"VaporSpeech.entitlements claims {sorted(entitlements)}, expected {sorted(SERVICE_ENTITLEMENTS)}")
    if entitlements.get("com.apple.security.device.audio-input") is not True:
        problems.append("VaporSpeech.entitlements lacks the audio input entitlement")
    if entitlements.get("com.apple.security.application-groups") != app.get("com.apple.security.application-groups"):
        problems.append("VaporSpeech.entitlements' app groups differ from the app's")
    for name, value in constraints(root).items():
        if load(service / name) != value:
            problems.append(f"{name} is not {value!r}")
    return problems


def constraints(root=ROOT):
    return {"launch-parent.plist": {"is-init-proc": True},
            "launch-responsible.plist": {"team-identifier": TEAM, "signing-identifier": APP_ID},
            "launch-responsible-adhoc.plist": {"signing-identifier": APP_ID}}


# MARK: The built bundle

def mach_o_files(app):
    out = {}
    for path in sorted(pathlib.Path(app).rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as handle:
            if handle.read(4) in MACH_O_MAGIC:
                out[path.relative_to(app).as_posix()] = path
    return out


def run(command):
    return subprocess.run(command, capture_output=True, text=True)


def parse_display(text):
    """From `codesign -d --verbose=4` output: identifier, flags, signature kind, team, and the
    launch constraints by kind (parent, responsible, self, library) in the order displayed."""
    facts = {"identifier": None, "runtime": False, "adhoc": False, "team": None, "authorities": [], "constraints": {}}
    kinds = []
    for line in text.splitlines():
        if line.startswith("Identifier="):
            facts["identifier"] = line.split("=", 1)[1]
        elif line.startswith("CodeDirectory ") and "flags=" in line:
            flags = re.search(r"flags=\S+\(([^)]*)\)", line)
            names = flags.group(1).split(",") if flags else []
            facts["runtime"] = "runtime" in names
            facts["adhoc"] = facts["adhoc"] or "adhoc" in names
        elif line == "Signature=adhoc":
            facts["adhoc"] = True
        elif line.startswith("TeamIdentifier="):
            value = line.split("=", 1)[1]
            facts["team"] = None if value == "not set" else value
        elif line.startswith("Authority="):
            facts["authorities"].append(line.split("=", 1)[1])
        else:
            match = re.match(r"\s+Has (\w+) Launch Constraints?$", line)
            if match:
                kinds.append(match.group(1).lower())
            match = re.match(r"\s+Has Library Constraints?$", line)
            if match:
                kinds.append("library")
    requirements = parse_constraint_dicts(text)
    if len(requirements) == len(kinds):
        facts["constraints"] = dict(zip(kinds, requirements))
    else:
        facts["constraints"] = {"unreadable": (kinds, requirements)}
    return facts


def parse_constraint_dicts(text):
    """The `reqs` dictionary codesign prints for each constraint, in order. Values are read
    flat: a nested operator (`$or`, `$and`) reads as a key with no value, which no expected
    constraint matches."""
    out = []
    lines = text.splitlines()

    def indent(line):
        return len(line) - len(line.lstrip("\t"))

    for index, line in enumerate(lines):
        if line.strip() != "[Key] reqs":
            continue
        base, entries, key = indent(line), {}, None
        for inner in lines[index + 1:]:
            if indent(inner) <= base and inner.strip() != "[Value]":
                break
            stripped = inner.strip()
            if stripped.startswith("[Key] "):
                if key is not None:
                    entries[key] = None
                key = stripped[len("[Key] "):]
            elif key is not None and re.match(r"\[(Bool|String|Int)\] ", stripped):
                kind, value = stripped[1:].split("] ", 1)
                entries[key] = {"Bool": lambda v: v == "true", "String": str, "Int": int}[kind](value)
                key = None
        if key is not None:
            entries[key] = None
        out.append(entries)
    return out


def codesign_display(path):
    """`codesign -d --verbose=4`: the facts go to standard error, the constraints' dictionaries
    to standard output."""
    result = run(["codesign", "-d", "--verbose=4", str(path)])
    return result.stderr + result.stdout


def signed_entitlements(path, arch=None):
    command = ["codesign", "-d", "--entitlements", "-", "--xml"]
    if arch:
        command += ["--arch", arch]
    result = subprocess.run(command + [str(path)], check=True, capture_output=True)
    return plistlib.loads(result.stdout) if result.stdout.strip() else {}


def architectures(path):
    slices = subprocess.check_output(["lipo", "-archs", str(path)], text=True).split()
    if not slices:
        raise ValueError(f"cannot inspect the architectures of {path}")
    return slices


def helper_session_group(entitlements, where):
    groups = entitlements.get("keychain-access-groups", [])
    if not isinstance(groups, list) or not all(isinstance(group, str) for group in groups):
        return [f"{where} has malformed keychain-access-groups"]
    for group in groups:
        if group == SESSION_GROUP or (group.endswith("*") and SESSION_GROUP.startswith(group[:-1])):
            return [f"{where} claims the speech session Keychain group"]
    return []


def signing_mode(facts):
    """"developer-id", "adhoc", or None for anything else."""
    if facts["adhoc"] and facts["team"] is None:
        return "adhoc"
    if facts["team"] == TEAM and any(name.startswith("Developer ID Application:") for name in facts["authorities"]):
        return "developer-id"
    return None


def release_requirements(source=REQUIREMENTS):
    """The Developer ID requirement strings, as the Swift source spells them: (app's, service's)."""
    text = pathlib.Path(source).read_text(encoding="utf-8")
    found = {}
    for name in ("appDeveloperID", "serviceDeveloperID"):
        match = re.search(r"static let " + name + r' = "((?:[^"\\]|\\.)*)"', text)
        if not match:
            raise ValueError(f"{name} is not a plain string literal in {source}")
        found[name] = match.group(1).replace('\\"', '"').encode()
    return found["appDeveloperID"], found["serviceDeveloperID"]


def selectors(text):
    """The selector names in `otool -v -s __TEXT __objc_methname` output."""
    out = set()
    for line in text.splitlines():
        fields = line.split(None, 1)
        if len(fields) == 2 and re.fullmatch(r"[0-9a-fA-F]{8,16}", fields[0]):
            out.add(fields[1].strip())
    return out


def check_bundle(app, root=ROOT, display=None, entitlements_of=None, nm=None, otool=None, methnames=None, architectures_of=architectures):
    """Problems with a built app. The callables stand in for codesign, nm, and otool in tests."""
    display = display or codesign_display
    entitlements_of = entitlements_of or signed_entitlements
    nm = nm or (lambda path: run(["nm", "-u", "-j", "-arch", "all", str(path)]).stdout)
    otool = otool or (lambda path: run(["otool", "-l", str(path)]).stdout)
    methnames = methnames or (lambda path: run(["otool", "-v", "-s", "__TEXT", "__objc_methname", str(path)]).stdout)
    app = pathlib.Path(app)
    service = app / SERVICE_PATH
    problems = []
    services = sorted(path.name for path in (app / "Contents/XPCServices").glob("*")) if (app / "Contents/XPCServices").is_dir() else []
    if services != ["VaporSpeech.xpc"]:
        return [f"Contents/XPCServices holds {services}, expected ['VaporSpeech.xpc']"]
    app_info = load(app / "Contents/Info.plist")
    info = load(service / "Contents/Info.plist")
    template = load(root / "Resources/SpeechService/Info.plist")
    if set(info) != set(template):
        problems.append(f"the service's Info.plist keys are {sorted(info)}, expected {sorted(template)}")
    for key, value in template.items():
        expected = app_info.get(key) if key in COPIED else value
        if info.get(key) != expected:
            problems.append(f"the service's {key} is {info.get(key)!r}, expected {expected!r}")
    executable = app / EXECUTABLE
    if not executable.is_file():
        return problems + [f"{EXECUTABLE} is missing"]

    # The executable: xpc_main, its libraries only, no build path, its pinned capture symbols.
    imports = {line.strip() for line in nm(executable).splitlines() if line.strip()}
    if "_xpc_main" not in imports:
        problems.append("the service's executable does not call xpc_main")
    capture = load_capture_scan()
    found = capture.capture_symbols("\n".join(sorted(imports)), lookups=True)
    pinned = capture.CAPTURE_SYMBOLS[capture.SPEECH_EXECUTABLE]
    if found != pinned:
        problems.append(f"the service's executable imports capture symbols or run-time lookups {sorted(found)}, pinned {sorted(pinned)}")
    for kind, value in load_commands(otool(executable)):
        if kind == "LC_RPATH" and (".build/" in value or ".xctoolchain/" in value):
            problems.append(f"the service's executable keeps the build path {value}")
        if kind != "LC_RPATH" and value not in LIBRARIES:
            problems.append(f"the service's executable links {value}, which is not one of its libraries")
    loading = selectors(methnames(executable)) & BUNDLE_LOADING
    if loading:
        problems.append(f"the service's executable names selectors that load bundles or look classes up: {sorted(loading)}")

    # The signature.
    facts = parse_display(display(service))
    mode = signing_mode(facts)
    if mode is None:
        problems.append(f"the service is neither ad hoc nor Developer ID signed by {TEAM}")
    app_mode = signing_mode(parse_display(display(app)))
    if app_mode != mode:
        problems.append(f"the service is signed {mode or 'otherwise'} in an app signed {app_mode or 'otherwise'}")
    if facts["identifier"] != SERVICE_ID:
        problems.append(f"the service is signed as {facts['identifier']!r}, expected {SERVICE_ID!r}")
    if not facts["runtime"]:
        problems.append("the service is not signed with the hardened runtime")
    signed = entitlements_of(service)
    committed = load(root / "Resources/SpeechService/VaporSpeech.entitlements")
    problems += exceptions(signed, "VaporSpeech.xpc")
    if signed != committed:
        problems.append(f"the service's signed entitlements {sorted(signed)} differ from VaporSpeech.entitlements")
    responsible = "launch-responsible.plist" if mode == "developer-id" else "launch-responsible-adhoc.plist"
    expected_constraints = {"parent": load(root / "Resources/SpeechService/launch-parent.plist"),
                            "responsible": load(root / "Resources/SpeechService" / responsible)}
    if facts["constraints"] != expected_constraints:
        problems.append(f"the service's launch constraints are {facts['constraints']!r}, expected {expected_constraints!r}")

    # Every signed Mach-O file: no exception entitlement. A Developer ID build: no debug
    # requirement anywhere, and the release requirement each end checks the other with.
    files = mach_o_files(app)
    for name, path in files.items():
        # A universal helper can carry different signed entitlements on Intel and Apple silicon.
        exception_problems = set()
        for arch in architectures_of(path):
            entitlements = entitlements_of(path, arch)
            exception_problems.update(exceptions(entitlements, name))
            if name not in ("Contents/MacOS/Vapor", EXECUTABLE):
                problems += helper_session_group(entitlements, f"{name} ({arch})")
        problems += sorted(exception_problems)
        if "developer-id" in (mode, app_mode) and DEBUG_MARKER in path.read_bytes():
            problems.append(f"{name} holds a debug build's requirement in a Developer ID build")
    if "developer-id" in (mode, app_mode):
        app_requirement, service_requirement = release_requirements(root / "Sources/VaporSpeechXPC/SpeechServiceRequirement.swift")
        for name, requirement, what in [(EXECUTABLE, app_requirement, "the app's"), ("Contents/MacOS/Vapor", service_requirement, "the service's")]:
            if name not in files or requirement not in files[name].read_bytes():
                problems.append(f"{name} lacks {what} release requirement in a Developer ID build")
    problems += exceptions(entitlements_of(app), "Vapor.app")
    return problems


def load_commands(text):
    kind = None
    for line in text.splitlines():
        fields = line.strip().split(maxsplit=1)
        if len(fields) != 2:
            continue
        key, value = fields
        if key == "cmd":
            kind = value
        elif (key == "name" and kind in {"LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_LOAD_UPWARD_DYLIB", "LC_REEXPORT_DYLIB"}) \
                or (key == "path" and kind == "LC_RPATH"):
            yield kind, value.rsplit(" (offset ", 1)[0]


def load_capture_scan():
    import importlib.util
    spec = importlib.util.spec_from_file_location("check_capture_entries", ROOT / "scripts/check-capture-entries.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main(argv):
    if len(argv) == 2 and argv[1] == "repo":
        problems = check_repo()
    elif len(argv) == 3 and argv[1] == "bundle":
        problems = check_repo() + check_bundle(argv[2])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    for problem in problems:
        print(f"speech service: {problem}", file=sys.stderr)
    if problems:
        return 1
    print("speech service: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
