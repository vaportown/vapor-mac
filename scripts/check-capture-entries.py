#!/usr/bin/env python3
"""Every way into a recording, pinned.

Run with no arguments, it reads every .swift, .m, .mm, .c, and .h file under Sources, Vendor,
and ios, and the app's Info.plist sources. Each family below lists the files that use any word
of the family; a new file, or a file gone, fails until the list is changed here, in review,
with the person's action that guards the new use. Words match at a word start, so a longer
name in the same family (AudioQueueNewInputWithDispatchQueue) is caught, and a word inside a
string literal counts, so a class name built from pieces still names its first piece.
Comments are not removed: a mention in a comment is pinned like a use. That keeps the scan
free of a parser that a crafted file could confuse.

Run with --binary PATH, it lists the audio capture symbols PATH imports (`nm -u`) and compares
them with the pinned list, which does not depend on how the source spells them.
"""

import functools
import pathlib
import plistlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE_FOLDERS = ("Sources", "Vendor", "ios")
SOURCE_SUFFIXES = {".swift", ".m", ".mm", ".c", ".h"}

APPLE_SPEECH = "Sources/VaporML/RealtimeDictationEngine.swift"
CHUNKED_MAC = "Sources/VaporML/ChunkedCaptureMac.swift"
SPEECH_CAPTURE = "Sources/VaporApp/SpeechCapture.swift"
TERMINAL = "Sources/VaporML/TerminalDictation.swift"
PHONE = "Sources/VaporIOS/IOSTasksView.swift"
PERMISSIONS = "Sources/VaporApp/PermissionCenter.swift"
DELEGATE = "Sources/VaporApp/AppDelegate.swift"
MARKS = "Sources/VaporApp/MainWindow/SessionMarksStore.swift"
DISPATCH = "Sources/VaporApp/PendingDispatchStore.swift"
LAUNCH_PLAN = "Sources/VaporMacCore/Speech/Capture/Service/SpeechServiceCapability.swift"

# Each family: the words (matched at a word start) and the files that may hold any of them.
FAMILIES = {
    # Opening an audio input, in any framework. Today's engine and the three places that
    # start it (the dictation key or button in the Mac app, the hold in the phone app, and
    # `--dictate-prompt`), chunked capture's Mac source (switched off), and the permission
    # prompts asked at the person's first press.
    "audio capture": (
        ["AVCapture", "AVAudioEngine", "AVAudioInputNode", "inputNode", "AVAudioSinkNode", "installTap", "AVAudioRecorder",
         "AVAudioSession", "AVAudioApplication", "requestRecordPermission", "recordPermission", "setVoiceProcessingEnabled",
         "AudioQueueNewInput", "AudioDeviceCreateIOProc", "AudioDeviceAddIOProc", "AudioDeviceStart",
         "kAudioOutputUnitProperty_EnableIO", "kAudioUnitSubType_HALOutput", "kAudioUnitSubType_VoiceProcessingIO",
         "kAudioUnitSubType_RemoteIO", "kAudioHardwarePropertyDefaultInputDevice", "AudioComponentInstanceNew", "AUAudioUnit",
         "isInputEnabled", "AudioHardwareCreateProcessTap", "CATapDescription", "AudioHardwareCreateAggregateDevice",
         "ScreenCaptureKit", "SCStream", "SCShareableContent", "SCContentFilter", "captureMicrophone", "capturesAudio",
         "SFSpeech", "startMicrophoneCapture"],
        {APPLE_SPEECH, CHUNKED_MAC, SPEECH_CAPTURE, TERMINAL, PHONE, PERMISSIONS},
    ),
    # Ways another program can ask the app to act: none exist.
    "intents, scripting, and services": (
        ["AppIntent", "AudioRecordingIntent", "AppShortcut", "INIntent", "INExtension", "NSScriptCommand", "NSScriptObjectSpecifier",
         "servicesProvider", "NSUserActivity", "userActivity", "continueUserActivity", "NSXPCListener"],
        set(),
    ),
    # Names looked up at run time, which a source scan cannot read through: the symbol check
    # covers what they could reach. Today: test detection and the bundled core's loader.
    "names built at run time": (
        ["NSClassFromString", "NSSelectorFromString", "objc_getClass", "objc_lookUpClass", "objc_msgSend", "dlsym", "dlopen"],
        {"Sources/VaporApp/LaunchCheck.swift", MARKS, DISPATCH, "Sources/VaporMacCore/VaporAppCoreBridge.swift"},
    ),
    # Launch arguments. The app's four flags are read in the delegate; two stores read the
    # arguments for a render or journey's file location; the service's launch plan builds argv.
    "launch arguments": (
        ["CommandLine", "_NSGetArgv", "NSProcessInfo", "argv", "argc", "NSArgumentDomain"],
        {DELEGATE, MARKS, DISPATCH, LAUNCH_PLAN},
    ),
    # Environment variables: the C calls, and `ProcessInfo` with `.environment` in one file.
    # Each reader picks a file location, a test window, or a server address; the names are
    # pinned in ENVIRONMENT_NAMES.
    "environment": (
        ["getenv", "setenv", "unsetenv", "environ$", "_NSGetEnviron"],
        {DELEGATE, "Sources/VaporApp/CloudHostLinker.swift", MARKS, "Sources/VaporApp/MenuBarJourney.swift", DISPATCH,
         "Sources/VaporApp/PoolStore.swift", "Sources/VaporApp/RexInstaller.swift", "Sources/VaporApp/SnapshotRenderer.swift",
         "Sources/VaporIOS/IOSPreview.swift", "Sources/VaporIOS/VaporIOSApp.swift", "Sources/VaporML/LocalLLMRouter.swift",
         "Sources/VaporML/ModelArtifactStore.swift", "Vendor/BonsaiEngine/VAE.swift"},
    ),
    # Defaults, which a `-key value` launch argument sets for one run. No reader starts a
    # recording: they hold window, onboarding, shortcut, permission, and model settings.
    "defaults": (
        ["UserDefaults", "NSUserDefaults", "AppStorage", "CFPreferences"],
        {DELEGATE, "Sources/VaporApp/MainWindow/MainWindowModel.swift", "Sources/VaporApp/MainWindow/WindowDragArea.swift",
         "Sources/VaporApp/NotificationLaunch.swift", "Sources/VaporApp/OnboardingWindow.swift",
         "Sources/VaporApp/PanelShortcutController.swift", PERMISSIONS, "Sources/VaporApp/PoolStore+Identity.swift",
         "Sources/VaporApp/PoolStore.swift", "Sources/VaporMacCore/KeychainTokenStore.swift", "Sources/VaporUI/LocalModelSettings.swift"},
    ),
    # The `vapor:` URL handler: it opens a workspace page and nothing else.
    "URL handler": (
        ["onOpenURL", "kInternetEventClass", "kAEGetURL", "openURLContexts", "handlesExternalEvents"],
        {"Sources/VaporIOS/VaporIOSApp.swift"},
    ),
    # Global and local key monitors: the person's own key presses.
    "key monitors": (
        ["RegisterEventHotKey", "addGlobalMonitorForEvents", "addLocalMonitorForEvents", "tapCreate", "CGEventTap"],
        {DELEGATE, "Sources/VaporApp/GlobalHotkey.swift", "Sources/VaporApp/MainWindow/MainWindowController.swift",
         "Sources/VaporApp/ShortcutSettingsSection.swift", "Sources/VaporMacCore/PanelShortcut.swift"},
    ),
}

# The Mac app's URL handler, matched as text: `application(_:open:)` in the delegate only.
URL_OPEN = re.compile(rb"func\s+application\s*\(\s*_\s+\w+\s*:\s*NSApplication\s*,\s*open\b")
URL_OPEN_FILES = {DELEGATE}

# The app's launch flags: every string literal starting with `--` in a file that reads the
# launch arguments.
LAUNCH_FLAGS = {"--launch-check", "--dictate-prompt", "--render-marketing", "--render-snapshots", "--speech-service"}

# Every environment name the readers above name.
ENVIRONMENT_NAMES = {
    "BONSAI_GEMM_CONV", "VAPOR_BLOBS_DIR", "VAPOR_BROWSER_URL", "VAPOR_DAEMON_URL", "VAPOR_IOS_PREVIEW_SCENARIO",
    "VAPOR_LOCAL_MLX_URL", "VAPOR_MAC_LOG_PATH", "VAPOR_MAC_MAIN_WINDOW", "VAPOR_MAC_MAIN_WINDOW_SCRIPT", "VAPOR_MAC_MAIN_WINDOW_SHOT",
    "VAPOR_MAC_MARKS_PATH", "VAPOR_MAC_MENU_BAR_JOURNEY", "VAPOR_MAC_PENDING_DISPATCHES_PATH", "VAPOR_MAC_STATE_PATH", "VAPOR_MAC_WINDOW_MODE", "VAPOR_MODELS_DIR", "VAPOR_SNAPSHOT_APPEARANCE",
}

# Info.plist keys of the Mac app (written by scripts/bundle-app.sh) and the phone app. A key
# that adds a way in (services, scripting, user activities, document types, extensions)
# fails until it is listed here.
MAC_PLIST_KEYS = {
    "ATSApplicationFontsPath", "CFBundleDevelopmentRegion", "CFBundleDisplayName", "CFBundleExecutable", "CFBundleIconFile",
    "CFBundleIdentifier", "CFBundleInfoDictionaryVersion", "CFBundleName", "CFBundlePackageType", "CFBundleShortVersionString",
    "CFBundleTypeRole", "CFBundleURLName", "CFBundleURLSchemes", "CFBundleURLTypes", "CFBundleVersion", "LSMinimumSystemVersion",
    "LSUIElement", "NSAppleEventsUsageDescription", "NSHighResolutionCapable", "NSMicrophoneUsageDescription",
    "SUEnableAutomaticChecks", "SUFeedURL", "SUPublicEDKey", "VaporTerminalDictationProtocol",
}
PHONE_PLIST_KEYS = {
    "BGTaskSchedulerPermittedIdentifiers", "CFBundleDevelopmentRegion", "CFBundleExecutable", "CFBundleIdentifier",
    "CFBundleInfoDictionaryVersion", "CFBundleName", "CFBundlePackageType", "CFBundleShortVersionString", "CFBundleTypeRole",
    "CFBundleURLName", "CFBundleURLSchemes", "CFBundleURLTypes", "CFBundleVersion", "NSMicrophoneUsageDescription",
    "UIAppFonts", "UIBackgroundModes", "UILaunchScreen", "UISupportedInterfaceOrientations~ipad", "VaporAPNSEnvironment",
}
URL_SCHEMES = {"vapor"}

# Audio capture symbols the built app imports, from `nm -u`. A symbol here is an import, not
# a call: each is reached only through the files in the "audio capture" family. Any symbol of
# a capture family counts, not only those that open an input: the engine's configuration
# notification is listed because the two engines observe it.
CAPTURE_SYMBOL = re.compile(
    r"AVCapture|AVAudioEngine|AVAudioInputNode|AVAudioSinkNode|AVAudioRecorder|AVAudioSession|AVAudioApplication"
    r"|AudioQueueNewInput|AudioDeviceCreateIOProc|AudioDeviceAddIOProc|AudioDeviceStart|AudioOutputUnitStart"
    r"|AudioComponentInstanceNew|AUAudioUnit|AudioHardwareCreateProcessTap|CATapDescription|AudioHardwareCreateAggregateDevice"
    r"|SCStream|SCShareableContent|SCContentFilter|SFSpeech")
CAPTURE_SYMBOLS = {
    "_AVAudioEngineConfigurationChangeNotification",
    "_OBJC_CLASS_$_AVAudioEngine",
    "_OBJC_CLASS_$_AVCaptureDevice",
}

WORD_BYTE = re.compile(rb"[A-Za-z0-9_]")

# `ProcessInfo.processInfo.arguments` or `.environment`, and an alias of the shared
# `ProcessInfo` held in a variable, which could read either later.
def process_info(member):
    direct = re.compile(rb"(?<![A-Za-z0-9_])(?:ProcessInfo|processInfo)\s*(?:\.\s*processInfo\s*)?\.\s*" + member + rb"(?![A-Za-z0-9_])")
    alias = re.compile(rb"=\s*(?:ProcessInfo\s*\.\s*)?processInfo(?!\s*\.)(?![A-Za-z0-9_])")
    return lambda data: direct.search(data) is not None or alias.search(data) is not None


EXTRA_MATCH = {"launch arguments": process_info(rb"arguments"), "environment": process_info(rb"environment")}


def sources(root=ROOT):
    """Every source file's bytes, by path relative to `root`."""
    out = {}
    for folder in SOURCE_FOLDERS:
        for path in sorted((root / folder).rglob("*")):
            if path.suffix in SOURCE_SUFFIXES and path.is_file():
                out[path.relative_to(root).as_posix()] = path.read_bytes()
    return out


def starts_word(data, token):
    """Whether `token` occurs in `data` at a word start; with a trailing `$`, as a whole word."""
    whole = token.endswith("$")
    token = token.rstrip("$").encode()
    at = data.find(token)
    while at >= 0:
        end = at + len(token)
        if (at == 0 or not WORD_BYTE.match(data[at - 1:at])) and not (whole and WORD_BYTE.match(data[end:end + 1])):
            return True
        at = data.find(token, at + 1)
    return False


def string_literals(data):
    return [m.decode("utf-8", "replace") for m in re.findall(rb'"((?:[^"\\\n]|\\.)*)"', data)]


def compare(problems, label, found, expected):
    for path in sorted(found - expected):
        problems.append(f"{label}: {path} is not listed")
    for path in sorted(expected - found):
        problems.append(f"{label}: {path} is listed but no longer found")


@functools.lru_cache(maxsize=None)
def facts(data):
    """For one file's bytes: the families it uses, and its flag and environment-name literals."""
    families = frozenset(family for family, (words, _) in FAMILIES.items()
                         if any(starts_word(data, word) for word in words) or EXTRA_MATCH.get(family, lambda d: False)(data))
    literals = string_literals(data) if b'"' in data else []
    flags = frozenset(text for text in literals if re.fullmatch(r"--[a-z][a-z0-9-]*", text))
    names = frozenset(text for text in literals if re.fullmatch(r"[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+", text))
    hands_environment = re.search(rb"environment\s*(?:\[|:\s*\[String\s*:\s*String\])", data) is not None
    return families, flags, names, hands_environment, URL_OPEN.search(data) is not None


def scan_sources(files):
    """What differs from the pins in `files` (path to bytes)."""
    problems = []
    known = {path: facts(data) for path, data in files.items()}
    for family, (_, expected) in FAMILIES.items():
        compare(problems, family, {path for path, fact in known.items() if family in fact[0]}, expected)
    compare(problems, "URL handler", {path for path, fact in known.items() if fact[4]}, URL_OPEN_FILES)
    # Flags in every file that reads the launch arguments.
    flags = set().union(*(fact[1] for fact in known.values() if "launch arguments" in fact[0]))
    compare(problems, "launch flags", flags, LAUNCH_FLAGS)
    # Names in every file that reads the environment or subscripts or takes an environment
    # dictionary (a reader may hand its dictionary to a pure helper).
    names = set().union(*(fact[2] for fact in known.values() if "environment" in fact[0] or fact[3]))
    compare(problems, "environment names", names, ENVIRONMENT_NAMES)
    return problems


def scan_plists(root=ROOT):
    problems = []
    bundle = (root / "scripts/bundle-app.sh").read_text(encoding="utf-8")
    compare(problems, "Mac Info.plist keys", set(re.findall(r"<key>(\w+)</key>", bundle)), MAC_PLIST_KEYS)
    phone = plistlib.loads((root / "ios/Info.plist").read_bytes())
    keys, schemes = set(), set()

    def walk(value):
        if isinstance(value, dict):
            for key, inner in value.items():
                keys.add(key)
                if key == "CFBundleURLSchemes":
                    schemes.update(inner)
                walk(inner)
        elif isinstance(value, list):
            for inner in value:
                walk(inner)

    walk(phone)
    compare(problems, "phone Info.plist keys", keys, PHONE_PLIST_KEYS)
    for text in re.findall(r"CFBundleURLSchemes</key>\s*<array>(.*?)</array>", bundle, re.S):
        schemes.update(re.findall(r"<string>([^<]*)</string>", text))
    compare(problems, "URL schemes", schemes, URL_SCHEMES)
    return problems


def capture_symbols(nm_output):
    return {line.strip().split()[-1] for line in nm_output.splitlines() if line.strip() and CAPTURE_SYMBOL.search(line)}


def scan_binary(path):
    return scan_symbols(subprocess.run(["nm", "-u", "-j", path], capture_output=True, text=True, check=True).stdout)


def scan_symbols(listing):
    """What differs from the pinned capture symbols in an `nm -u -j` listing."""
    found = capture_symbols(listing)
    problems = []
    compare(problems, "capture symbols", found, CAPTURE_SYMBOLS)
    if problems:
        problems.append("capture symbols imported: " + ", ".join(sorted(found)))
    return problems


def main(argv):
    if len(argv) == 3 and argv[1] == "--binary":
        problems = scan_binary(argv[2])
    elif len(argv) == 1:
        problems = scan_sources(sources()) + scan_plists()
    else:
        print("usage: check-capture-entries.py [--binary PATH]", file=sys.stderr)
        return 2
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        print("A new way into a recording, or one gone: list it in scripts/check-capture-entries.py with its guard.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
