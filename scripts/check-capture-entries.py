#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""The ways into a recording listed below, pinned: a tripwire for review, not a proof.

Run with no arguments, it reads every .swift, .m, .mm, .c, and .h file under Sources, Vendor,
and ios, and the app's Info.plist sources. Each family below lists the files that use any word
of the family; a new file, or a file gone, fails until the list is changed here, in review,
with the person's action that guards the new use. Words match at a word start, so a longer
name in the same family (AudioQueueNewInputWithDispatchQueue) is caught, and a word inside a
string literal counts, so a class name built from pieces still names its first piece.
Comments are not removed, so a comment cannot hide a pinned word.

Run with --binary PATH (the built app bundle, or one file), it lists the audio capture symbols
that every Mach-O file under PATH imports (`nm -u`) and compares them, file by file, with the
pinned lists, which do not depend on how the source spells them. In every file but the app's
main executable, the run-time lookups (`dlopen`, `dlsym`, `NSClassFromString`,
`NSSelectorFromString`, `NSProtocolFromString`, `objc_getClass`, `objc_getRequiredClass`,
`objc_getMetaClass`, `objc_lookUpClass`) count as capture symbols too, since a bundled helper could reach a capture
class through them without importing it. The speech service's executable,
Contents/XPCServices/VaporSpeech.xpc, imports none of them: it cannot record in this build.

What it cannot see: a new use of a class or function a pinned file or binary already uses; a
capture API in no family's word list or symbol pattern; a name assembled so that no piece of it
is a pinned word, reached through a way to look names up that is not pinned; a flag kept in a
constant in a file that does not read the arguments; code loaded at run time from outside the
bundle; and what a web page does inside a web view (the one web view, its UI delegate, and its
media-capture answer are pinned token by token; its pages are not read). The operating system's own checks, not this scan, are what can prove which
process opens the microphone.
"""

import functools
import hashlib
import pathlib
import plistlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE_FOLDERS = ("Sources", "Vendor", "ios")
SOURCE_SUFFIXES = {".swift", ".m", ".mm", ".c", ".h"}

APPLE_SPEECH = "Sources/VaporML/RealtimeDictationEngine.swift"
CHUNKED_MAC = "Sources/VaporSpeech/ChunkedCaptureMac.swift"
SPEECH_CAPTURE = "Sources/VaporApp/SpeechCapture.swift"
TERMINAL = "Sources/VaporML/TerminalDictation.swift"
PHONE = "Sources/VaporIOS/IOSSessionsView.swift"
# A tap in the open conversation asks permission for this draft only.
PHONE_REPLY = "Sources/VaporIOS/PhoneSessionReader.swift"
# Attach a photo or choose Scan pairing code in a Mac's Vapor Browser sheet.
# Each asks only for camera access after the person chooses the action.
PHONE_CAMERAS = ("Sources/VaporIOS/IOSCapture.swift", "Sources/VaporIOS/Tab/IOSTabScanner.swift")
PERMISSIONS = "Sources/VaporApp/PermissionCenter.swift"
DELEGATE = "Sources/VaporApp/AppDelegate.swift"
SESSION_VIEWPORT = "Sources/VaporApp/SessionSummaryViewport.swift"
MARKS = "Sources/VaporApp/MainWindow/SessionMarksStore.swift"
DISPATCH = "Sources/VaporApp/PendingDispatchStore.swift"
APPS = "Sources/VaporMacCore/NativeAppsClient.swift"
SPEECH_SERVICE = "Sources/VaporSpeech/SpeechXPCService.swift"
SPEECH_CLIENT = "Sources/VaporSpeechXPC/SpeechXPCClient.swift"
SPEECH_PROCESS = "Sources/VaporSpeech/SpeechServiceProcess.swift"
SPEECH_REQUIREMENT = "Sources/VaporSpeechXPC/SpeechServiceRequirement.swift"
SPEECH_MAIN = "Sources/VaporSpeech/main.swift"
# The service's recorder, chosen by the switch: the microphone only when it is on.
SPEECH_RECORDERS = "Sources/VaporSpeech/SpeechServiceRecorders.swift"
# The app's route to the speech service, which connects only while the switch is on.
SPEECH_LINK = "Sources/VaporApp/SpeechServiceLink.swift"
SERVICE_PLIST = "Resources/SpeechService/Info.plist"

# Each family: the words (matched at a word start) and the files that may hold any of them.
FAMILIES = {
    # Opening an audio input, in any framework. Today's engine and the three places that
    # start it (the dictation key or button in the Mac app, the hold in the phone app, and
    # the terminal after F2 or a confirmed meeting), chunked capture's Mac source (switched off), and permission
    # prompts asked at the person's first press.
    "audio capture": (
        ["AVCapture", "AVAudioEngine", "AVAudioInputNode", "inputNode", "AVAudioSinkNode", "installTap", "AVAudioRecorder",
         "AVAudioSession", "AVAudioApplication", "requestRecordPermission", "recordPermission", "setVoiceProcessingEnabled",
         "AudioQueueNewInput", "AudioDeviceCreateIOProc", "AudioDeviceAddIOProc", "AudioDeviceStart",
         "kAudioOutputUnitProperty_EnableIO", "kAudioUnitSubType_HALOutput", "kAudioUnitSubType_VoiceProcessingIO",
         "kAudioUnitSubType_RemoteIO", "kAudioHardwarePropertyDefaultInputDevice", "AudioComponentInstanceNew", "AUAudioUnit",
         "isInputEnabled", "AudioHardwareCreateProcessTap", "CATapDescription", "AudioHardwareCreateAggregateDevice",
         "ScreenCaptureKit", "SCStream", "SCShareableContent", "SCContentFilter", "captureMicrophone", "capturesAudio",
         "SFSpeech", "startMicrophoneCapture", "NSSpeechRecognizer", "ShazamKit", "SHManagedSession"],
        # The media coordinator sets the playback category and yields to the recorder.
        {APPLE_SPEECH, CHUNKED_MAC, SPEECH_CAPTURE, TERMINAL, PHONE, PHONE_REPLY, PERMISSIONS,
         *PHONE_CAMERAS, "Sources/VaporML/MediaAudioSession.swift"},
    ),
    # XPC: the speech service's two ends and its process, which start nothing while capture is
    # off. Its executable's C main is pinned too: it hands the process to xpc_main.
    "XPC connections": (
        ["xpc_connection", "xpc_main", "xpc_listener", "xpc_session", "xpc_endpoint", "xpc_transaction", "NSXPCConnection",
         "XPCSession", "XPCListener", "XPCPeerRequirement"],
        {SPEECH_SERVICE, SPEECH_CLIENT, SPEECH_PROCESS, SPEECH_REQUIREMENT, SPEECH_MAIN},
    ),
    # Shortcuts may change foreground alerts or request a preapproved Mission command. Neither starts recording.
    "intents, scripting, and services": (
        ["AppIntent", "AudioRecordingIntent", "AppShortcut", "INIntent", "INExtension", "NSScriptCommand", "NSScriptObjectSpecifier",
         "servicesProvider", "NSUserActivity", "userActivity", "continueUserActivity", "NSXPCListener"],
        {"Sources/VaporIOS/IOSAvailability.swift", "Sources/VaporIOS/IOSMissionAutomations.swift"},
    ),
    # The app's own wrappers around audio capture and its permission prompts: a new caller of
    # any of them fails like a new use of the APIs they wrap.
    "capture wrappers": (
        ["RealtimeDictationEngine", "MicrophoneCaptureSource", "MicrophoneDelivery", "TerminalDictation", "EngineSpeechCapture",
         "SpeechServices", "SpeechCapture", "PermissionCenter"],
        {"Sources/VaporApp/AppDelegate.swift", "Sources/VaporApp/OnboardingWindow.swift", PERMISSIONS, "Sources/VaporApp/PoolStore.swift",
         "Sources/VaporApp/SettingsView.swift", "Sources/VaporApp/SnapshotRenderer.swift", SPEECH_CAPTURE,
         "Sources/VaporIOS/IOSSpeechFinalization.swift", PHONE, PHONE_REPLY, CHUNKED_MAC, APPLE_SPEECH, TERMINAL, SPEECH_LINK, SPEECH_RECORDERS},
    ),
    # Web views, whose pages could ask for the microphone through WebKit. Today: the plugin
    # slot renderer and the model it reads. Any import of WebKit counts too (`WEBKIT_IMPORT`),
    # so SwiftUI's `WebView` and `WebPage`, which need it, are caught in a new file.
    "web views": (
        ["WKWebView", "WKUIDelegate", "getUserMedia", "mediaDevices", "requestMediaCapturePermission", "WKMediaCapture"],
        {"Sources/VaporMacCore/VaporSurfaceModels.swift", "Sources/VaporUI/VaporSlotRenderer.swift"},
    ),
    # Names looked up at run time, which a source scan cannot read through: the symbol check
    # covers what they could reach. Today: test detection and the bundled core's loader.
    "names built at run time": (
        ["NSClassFromString", "NSSelectorFromString", "objc_getClass", "objc_lookUpClass", "objc_getRequiredClass", "objc_msgSend",
         "dlsym", "dlopen", "classNamed", "principalClass", "CFBundleGetFunctionPointerForName", "CFBundleGetDataPointerForName"],
        {"Sources/VaporApp/LaunchCheck.swift", MARKS, DISPATCH, "Sources/VaporMacCore/VaporAppCoreBridge.swift",
         # Telemetry's official-build check looks for XCTest, so tests never send.
         "Sources/VaporMacCore/Telemetry/OfficialBuild.swift"},
    ),
    # The delegate reads app flags. The PDF worker accepts only the internal
    # page flag and a size. Two stores read a render or journey file location.
    # Apps refuses the personal library on a render, a journey, or a test.
    "launch arguments": (
        ["CommandLine", "_NSGetArgv", "NSProcessInfo", "argv", "argc", "NSArgumentDomain"],
        {DELEGATE, MARKS, DISPATCH, APPS, "Sources/VaporPDFRenderer/main.swift"},
    ),
    # Environment variables: the C calls, and `ProcessInfo` with `.environment` in one file.
    # Each reader picks a file location, a test window, or a server address; the names are
    # pinned in ENVIRONMENT_NAMES.
    "environment": (
        ["getenv", "setenv", "unsetenv", "environ$", "_NSGetEnviron"],
        {DELEGATE, "Sources/VaporApp/CloudHostLinker.swift", "Sources/VaporApp/HarnessLoginRunner.swift", MARKS, "Sources/VaporApp/MenuBarJourney.swift", "Sources/VaporApp/SpeechServiceJourney.swift", DISPATCH, APPS,
         # Only the presence of CloudHostLinker's session markers can block the private text service.
         "Sources/VaporApp/OnDeviceHost.swift",
         # Only after picking a folder and choosing Share folder. Preserve the local actor.
         "Sources/VaporApp/FolderVisitCommand.swift",
         "Sources/VaporApp/PoolStore.swift", "Sources/VaporApp/SnapshotRenderer.swift",
         # Pick a text renderer for a visible window. No capture or persistence.
         "Sources/VaporApp/Engine/Mac/SceneMetalDisplay.swift",
         "Sources/VaporIOS/IOSMissionAutomations.swift", "Sources/VaporIOS/IOSPreview.swift", "Sources/VaporIOS/VaporIOSApp.swift", "ios/UITests/VaporDriver.swift", "Sources/VaporML/LocalLLMRouter.swift",
         "ios/UITests/ReviewedSessionsTests.swift",  # Explicitly staged Files journey on the disposable simulator.
         "ios/UITests/QuestionFrame.swift",  # UI tests only, with the simulator identity checked on both sides.
         "Sources/VaporML/ModelArtifactStore.swift",
         # Telemetry opt-outs (C1) and the consent file's folder: each can only turn sending off.
         "Sources/VaporMacCore/Telemetry/OfficialBuild.swift", "Sources/VaporMacCore/Telemetry/TelemetryConsent.swift",
         "Sources/VaporUI/TelemetryController.swift"},
    ),
    # Defaults, which a `-key value` launch argument sets for one run. No reader starts a
    # recording: they hold window, onboarding, shortcut, permission, and model settings.
    "defaults": (
        ["UserDefaults", "NSUserDefaults", "AppStorage", "CFPreferences"],
        {DELEGATE, "Sources/VaporApp/MainWindow/MainWindowModel.swift", "Sources/VaporApp/MainWindow/WindowDragArea.swift",
         "Sources/VaporApp/NotificationLaunch.swift", "Sources/VaporApp/OnboardingWindow.swift",
         "Sources/VaporApp/IntelligenceSettings.swift",
         # The hidden scene fixture uses a fresh UUID suite for identity and alerts only.
         "Sources/VaporApp/SnapshotRenderer+SceneFixture.swift",
         "Sources/VaporApp/PanelShortcutController.swift", PERMISSIONS, "Sources/VaporApp/PoolStore+Identity.swift",
         "Sources/VaporApp/PoolStore.swift", "Sources/VaporMacCore/KeychainTokenStore.swift", "Sources/VaporUI/LocalModelSettings.swift",
         "Sources/VaporUI/PanelSizes.swift",
         "Sources/VaporIOS/IOSAvailability.swift", "Sources/VaporIOS/IOSPlaceSettings.swift", "Sources/VaporIOS/IOSMissionAutomations.swift",
         "Sources/VaporIOS/IOSPoolStore.swift", "Sources/VaporIOS/IOSReviewedSessions.swift",
         # The iOS touch feedback preference controls UIKit haptic output only.
         "Sources/VaporIOS/IOSSettingsView.swift", "Sources/VaporUI/VaporHaptics.swift",
         # The update channel, telemetry bookkeeping, iOS consent, and the managed opt-out.
         "Sources/VaporApp/UpdaterDelegate.swift", "Sources/VaporMacCore/Telemetry/TelemetryClient.swift",
         "Sources/VaporMacCore/Telemetry/TelemetryConsent.swift", "Sources/VaporUI/TelemetryController.swift",
         # Composer model and Ultra are device preferences only.
         "Sources/VaporMacCore/SessionModelChoice.swift", "Sources/VaporMacCore/NotificationForm.swift",
         # The menu bar switches control only the Mac idle-system and idle-display sleep assertions.
         "Sources/VaporApp/KeepAwakeController.swift",
         # Device-local space favorites and view choice use only IDs for the current membership.
         "Sources/VaporUI/SpacesModel.swift",
         # Device-local appearance and typography.
         "Sources/VaporMacCore/VaporAppearance.swift", "Sources/VaporUI/VaporAppearanceModel.swift",
         "Sources/VaporUI/VaporComposerHistory.swift"},
    ),
    # The `vapor:` URL handler: it opens a workspace page and nothing else.
    "URL handler": (
        ["onOpenURL", "kInternetEventClass", "kAEGetURL", "openURLContexts", "handlesExternalEvents"],
        {"Sources/VaporIOS/VaporIOSApp.swift"},
    ),
    # Key presses and one local drag boundary monitor in the session grid.
    # The grid only releases recycled rows. It cannot register a key monitor.
    "key monitors": (
        ["RegisterEventHotKey", "addGlobalMonitorForEvents", "addLocalMonitorForEvents", "tapCreate", "CGEventTap"],
        {DELEGATE, SESSION_VIEWPORT, "Sources/VaporApp/GlobalHotkey.swift", "Sources/VaporApp/MainWindow/MainWindowController.swift",
         "Sources/VaporApp/ShortcutSettingsSection.swift", "Sources/VaporMacCore/PanelShortcut.swift"},
    ),
}

# The Mac app's URL handler, matched as text: `application(_:open:)` in the delegate only.
URL_OPEN = re.compile(rb"func\s+application\s*\(\s*_\s+\w+\s*:\s*NSApplication\s*,\s*open\b")
URL_OPEN_FILES = {DELEGATE}

# The app's launch flags: every string literal starting with `-` in a file that reads the
# launch arguments. Such a file may not join a string literal with `+`, so a flag cannot be
# built from pieces there.
# --transcribe-meeting requires a foreground person terminal and a separate start line.
# --workflow enters the offline public-reference window before the owner workspace starts.
# --serve-local-agent accepts no payload or audio. It starts the private text service without AppKit.
LAUNCH_FLAGS = {"--install-search-model", "--launch-check", "--dictate-prompt", "--transcribe-meeting", "--render-marketing", "--render-snapshots", "--workflow", "--serve-local-agent"}
JOINED_LITERAL = re.compile(rb'"(?:[^"\\\n]|\\.)*"\s*\+|\+\s*"(?:[^"\\\n]|\\.)*"')
# Nor may it spell a character of a literal as a Unicode escape, or start a literal with an
# interpolated literal, so a flag cannot be hidden from LAUNCH_FLAGS that way.
ESCAPED_LITERAL = re.compile(
    rb'\\#*u\{'                          # a Unicode escape, raw (`\#u{6F}`) or not
    rb'|"\\#*\(\s*"'                    # a literal starting with an interpolated literal
    rb'|\\#+\('                          # any raw-string interpolation
    rb'|"\\\([^)\n]*\)[A-Za-z0-9-]'     # a literal starting with an interpolation joined to letters
    rb'|"-[A-Za-z0-9-]*\\\(')             # a flag-like literal continued by an interpolation

# Web views. Each file whose code names `WKWebView` is pinned token by token (comments
# removed; string contents count, since they can hold interpolated code): how many times each
# listed word appears, the one place a web view is made, and the exact tokens of that maker, of
# the media-capture decision, and of the delegate method that answers with it, so a second web
# view, a web view made with `.init`, a nil or other UI delegate, or an answer other than the
# pinned `.deny` fails. A change to these lines is a change to the pins below, in review.
RENDERER = "Sources/VaporUI/VaporSlotRenderer.swift"
WEB_VIEW_PINS = {
    RENDERER: {
        "counts": {"WKWebView": 16, "uiDelegate": 1, "WKUIDelegate": 1, "decideMediaCapturePermissionsFor": 1,
                   "requestMediaCapturePermissionFor": 0, "mediaCaptureDecision": 2, "WKPermissionDecision": 2,
                   "grant": 0, "prompt": 0, "deny": 1, ".init": 4},
        "makers": 1,
        "sequences": [
            "private func isolatedPluginView ( _ handler : VaporPluginSchemeHandler ) -> WKWebView {"
            " let config = WKWebViewConfiguration ( ) config . websiteDataStore = . nonPersistent ( )"
            " config . preferences . javaScriptCanOpenWindowsAutomatically = false"
            " config . setURLSchemeHandler ( handler , forURLScheme : VaporPluginSchemeHandler . scheme )"
            " let webView = WKWebView ( frame : . zero , configuration : config )"
            " webView . navigationDelegate = handler webView . uiDelegate = handler return webView }",
            "public static let mediaCaptureDecision : WKPermissionDecision = . deny",
            "public func webView ( _ webView : WKWebView , decideMediaCapturePermissionsFor origin : WKSecurityOrigin ,"
            " initiatedBy frame : WKFrameInfo , type : WKMediaCaptureType ) async -> WKPermissionDecision {"
            " Self . mediaCaptureDecision }",
        ],
    },
}


SWIFT_WORD = re.compile(r'[A-Za-z_][A-Za-z0-9_]*|[0-9][0-9A-Za-z_.]*')
STRING_OPEN = re.compile(r'(#*)"')


def swift_tokens(text):
    """Swift tokens with comments removed. The words inside string literals are tokens too, and
    an interpolation's code is read as code, so neither a string nor a comment can hide code."""
    out = []
    i = 0
    n = len(text)

    def code(i, depth_stop):
        depth = 0
        while i < n:
            c = text[i]
            if text.startswith('//', i):
                j = text.find('\n', i)
                i = n if j < 0 else j
                continue
            if text.startswith('/*', i):
                level, i = 1, i + 2
                while i < n and level:
                    if text.startswith('/*', i):
                        level, i = level + 1, i + 2
                    elif text.startswith('*/', i):
                        level, i = level - 1, i + 2
                    else:
                        i += 1
                continue
            m = STRING_OPEN.match(text, i)
            if m:
                i = string(m.end(), len(m.group(1)), text.startswith('"""', m.end() - 1))
                continue
            if c.isspace():
                i += 1
                continue
            if text.startswith('->', i):
                out.append('->')
                i += 2
                continue
            m = SWIFT_WORD.match(text, i)
            if m:
                out.append(m.group())
                i = m.end()
                continue
            if depth_stop:
                if c == '(':
                    depth += 1
                elif c == ')':
                    if depth == 0:
                        return i + 1
                    depth -= 1
            out.append(c)
            i += 1
        return i

    def string(i, hashes, multi):
        if multi:
            i += 2
        close = ('"""' if multi else '"') + '#' * hashes
        escape = '\\' + '#' * hashes
        start = i
        while i < n:
            if text.startswith(close, i):
                out.extend(SWIFT_WORD.findall(text[start:i]))
                return i + len(close)
            if text.startswith(escape + '(', i):
                out.extend(SWIFT_WORD.findall(text[start:i]))
                i = code(i + len(escape) + 1, True)
                start = i
                continue
            if text.startswith(escape, i):
                i += len(escape) + 1
                continue
            if not multi and text[i] == '\n':
                break
            i += 1
        out.extend(SWIFT_WORD.findall(text[start:i]))
        return i

    while i < n:
        i = code(i, False)
    return out


def count_sequence(tokens, sequence):
    width = len(sequence)
    return sum(1 for at in range(len(tokens) - width + 1) if tokens[at:at + width] == sequence)


@functools.lru_cache(maxsize=None)
def web_view_tokens(data):
    # count_sequence compares list slices. Treat the cached list as read-only.
    if b"WKWebView" not in data:
        return []
    return swift_tokens(data.decode("utf-8", "replace"))


def scan_web_views(files):
    problems = []
    for path in sorted(files):
        tokens = web_view_tokens(files[path])
        if "WKWebView" not in tokens:
            continue
        pins = WEB_VIEW_PINS.get(path)
        if pins is None:
            problems.append(f"web views: {path} names WKWebView and is not pinned")
            continue
        for word, expected in pins["counts"].items():
            found = count_sequence(tokens, [".", "init"]) if word == ".init" else tokens.count(word)
            if found != expected:
                problems.append(f"web views: {path} has {word} {found} times, pinned {expected}")
        makers = count_sequence(tokens, ["WKWebView", "("]) + count_sequence(tokens, ["WKWebView", ".", "init"])
        if makers != pins["makers"]:
            problems.append(f"web views: {path} makes a web view {makers} times, pinned {pins['makers']}")
        for sequence in pins["sequences"]:
            if count_sequence(tokens, sequence.split()) != 1:
                problems.append(f"web views: {path} no longer holds, once, the pinned `{sequence[:60]}...`")
    return problems


# The keys each defaults reader reads: the expression after every `forKey:`, `forKeyPath:`, or
# `forKeys:` (or in `AppStorage(` or the first argument of a `CFPreferences` read), and
# `dictionaryRepresentation`, `persistentDomain`, and `volatileDomain`, which read whole
# domains. A `-key value` launch argument sets any key
# for one run, so a new key read is a new way in.
DEFAULTS_KEY = re.compile(rb'(?:forKey(?:Path)?\s*:|forKeys\s*:|AppStorage\(|CFPreferences(?:CopyAppValue|GetAppBooleanValue'
                          rb'|GetAppIntegerValue|CopyValue|CopyMultiple|CopyKeyList)\s*\()\s*'
                          rb'("[^"\n]*"|\[[^\]\n]*\]|[A-Za-z_][A-Za-z0-9_.]*)'
                          rb'|(dictionaryRepresentation|persistentDomain|volatileDomain)')
DEFAULTS_KEYS = {
    "Sources/VaporApp/AppDelegate.swift": {"OnboardingPolicy.completedKey", "dictionaryRepresentation"},
    "Sources/VaporApp/MainWindow/MainWindowModel.swift": {"Self.densityKey", "Self.gridWidthKey"},
    "Sources/VaporApp/MainWindow/WindowDragArea.swift": {'"AppleActionOnDoubleClick"'},
    "Sources/VaporApp/NotificationLaunch.swift": {"key"},
    "Sources/VaporApp/OnboardingWindow.swift": {"OnboardingPolicy.completedKey"},
    # One host identifier hides the invitation. No permissions, input, or model choice.
    "Sources/VaporApp/IntelligenceSettings.swift": {"Self.hostKey"},
    "Sources/VaporApp/KeepAwakeController.swift": {"preferenceKey", "keepUnlockedPreferenceKey"},
    "Sources/VaporApp/PanelShortcutController.swift": {"PanelShortcutSetting.defaultsKey"},
    PERMISSIONS: {"Self.automationKey"},
    "Sources/VaporApp/PoolStore+Identity.swift": {"Self.rememberedEmailsKey"},
    "Sources/VaporApp/PoolStore.swift": {"Self.cloudRelayURLKey", "Self.daemonURLKey", "Self.setupHiddenKey",
                                         "Self.useCloudRelayKey", "discoveryDefaultsKey"},
    "Sources/VaporUI/LocalModelSettings.swift": {"internalFlag"},
    "Sources/VaporUI/PanelSizes.swift": {"Self.preference"},
    # Personal ranking preference. Preparing the local index requires a separate button press.
    "Sources/VaporUI/SpacesModel.swift": {"preferencesKey"},
    "Sources/VaporUI/VaporComposerHistory.swift": {'"vapor.composer.search.similar-meaning"'},
    # The cached vapor.town update policy: minSupported.
    "Sources/VaporIOS/IOSPoolStore.swift": {"IOSPoolStore.minSupportedKey", "Self.minSupportedKey"},
    "Sources/VaporIOS/IOSAvailability.swift": {"quietKey", "drivingKey"},
    "Sources/VaporIOS/IOSMissionAutomations.swift": {"IOSPoolStore.minSupportedKey"},
    "Sources/VaporIOS/IOSPlaceSettings.swift": {'"vapor.place.reminders"', "key"},
    # Chooses the restricted root before any workspace store starts. It grants no capture or data access.
    "Sources/VaporIOS/IOSReviewedSessions.swift": {"Self.modeKey"},
    "Sources/VaporIOS/IOSSettingsView.swift": {"VaporHaptics.preferenceKey"},
    "Sources/VaporUI/VaporHaptics.swift": {"preferenceKey"},
    "Sources/VaporApp/UpdaterDelegate.swift": {"Self.betaChannelKey", "Self.receiptKey"},
    "Sources/VaporMacCore/Telemetry/TelemetryClient.swift": {"stateKey"},
    "Sources/VaporMacCore/Telemetry/TelemetryConsent.swift": {"Self.key"},
    "Sources/VaporUI/TelemetryController.swift": {'"DisableTelemetry"'},
    "Sources/VaporMacCore/SessionModelChoice.swift": {"Self.deviceKey"},
    "Sources/VaporMacCore/NotificationForm.swift": {"Self.receiptSaltKey"},
    # The palette and light/dark mode, which only change colors.
    "Sources/VaporMacCore/VaporAppearance.swift": {"defaultsKey", "Self.defaultsKey"},
    "Sources/VaporUI/VaporAppearanceModel.swift": {"role.defaultsKey"},
}

# Every environment name the readers above name.
ENVIRONMENT_NAMES = {
    # Opt into the Metal text pass on the Sessions grid and reader.
    "VAPOR_METAL_SCENE",
    # The question replay accepts a temporary folder only for the test runner's own simulator.
    "VAPOR_QUESTION_FRAMES", "SIMULATOR_UDID",
    # Remote terminals cannot request a long recording on this Mac.
    "SSH_CONNECTION", "SSH_TTY",
    # Folder visits pin the chosen host and directory for the life of the reader.
    "VAPOR_DIRECTORY_HOST_ID", "VAPOR_DIRECTORY_ROOT_ID",
    # CloudHostLinker refuses inherited session markers for personal prompts and
    # for keeping, prompting or checking a session. It never reads their values.
    "VAPOR_ACCOUNT_ID", "VAPOR_SESSION_ID", "VAPOR_SESSION_TOKEN", "VAPOR_TASK_ID",
    "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL",
    # After the person chooses Keep or Prompt, bind the CLI and receipt to this Mac.
    "VAPOR_HOST_ID",
    # The project review passes only the selected folder's device and inode to the host.
    "VAPOR_OPENCODE_PROJECT_ID",
    "VAPOR_BLOBS_DIR", "VAPOR_BROWSER_URL", "VAPOR_DAEMON_URL", "VAPOR_DRIVE_DIR", "VAPOR_REVIEWED_FILES", "VAPOR_IOS_DRAFT_TEST_ID", "VAPOR_IOS_PREVIEW_SCENARIO",
    # The disposable iPhone journey enables a synthetic link in its own composer.
    "VAPOR_IOS_SAMPLE_SHARE",
    # Debug simulator only. The signed-out preview accepts taps for the offline
    # desktop help check. IOSPoolStore still refuses sign-in in every preview.
    "VAPOR_IOS_TEST_DESKTOP_HELP",
    # Only the Debug simulator can advance the synthetic session-row-actions fixture.
    "VAPOR_IOS_ACTIVITY_UPDATES",
    # The Debug simulator shows the launch UUID to XCTest only on the session alert fixture.
    "VAPOR_IOS_ALERT_LAUNCH",
    # After the synthetic answer in that simulator, reopen its receipt by UUID without scanning.
    "VAPOR_IOS_QUESTION_TEST_ID",
    # Debug simulator only, in the session-row-actions fixture with a draft test ID.
    "VAPOR_IOS_DRAFT_MALFORMED_REPLY",
    # Only the Debug simulator can insert the two-line prompt at either width in a disposable draft.
    "VAPOR_IOS_COMPACT_BURST",
    "VAPOR_LOCAL_MLX_URL", "VAPOR_MAC_LOG_PATH", "VAPOR_MAC_MAIN_WINDOW", "VAPOR_MAC_MAIN_WINDOW_SCRIPT", "VAPOR_MAC_MAIN_WINDOW_SHOT",
    "VAPOR_MAC_MARKS_PATH", "VAPOR_MAC_MENU_BAR_JOURNEY", "VAPOR_MAC_PENDING_DISPATCHES_PATH", "VAPOR_MAC_SPEECH_SERVICE_JOURNEY", "VAPOR_MAC_STATE_PATH", "VAPOR_MAC_WINDOW_MODE", "VAPOR_MODELS_DIR", "VAPOR_SNAPSHOT_APPEARANCE",
    "DO_NOT_TRACK", "VAPOR_TELEMETRY_DEBUG", "VAPOR_TELEMETRY_DISABLED", "XDG_CONFIG_HOME",
}

# Info.plist keys of the Mac app (written by scripts/bundle-app.sh) and the phone app. A key
# that adds a way in (services, scripting, user activities, document types, extensions)
# fails until it is listed here.
MAC_PLIST_KEYS = {
    "ATSApplicationFontsPath", "CFBundleDevelopmentRegion", "CFBundleDisplayName", "CFBundleExecutable", "CFBundleIconFile",
    "CFBundleIdentifier", "CFBundleInfoDictionaryVersion", "CFBundleName", "CFBundlePackageType", "CFBundleShortVersionString",
    "CFBundleTypeRole", "CFBundleURLName", "CFBundleURLSchemes", "CFBundleURLTypes", "CFBundleVersion", "LSMinimumSystemVersion",
    "LSUIElement", "NSAppleEventsUsageDescription", "NSHighResolutionCapable", "NSHumanReadableCopyright", "NSMicrophoneUsageDescription",
    "SUEnableAutomaticChecks", "SUFeedURL", "SUPublicEDKey", "VaporOfficialBuild", "VaporTerminalDictationProtocol",
    "VaporTerminalMeetingProtocol", "VaporAgentsProtocolVersion", "VaporPDFRendererHashes", "NSBonjourServices", "NSLocalNetworkUsageDescription",
}
PHONE_PLIST_KEYS = {
    "BGTaskSchedulerPermittedIdentifiers", "CFBundleDevelopmentRegion", "CFBundleExecutable", "CFBundleIdentifier",
    "CFBundleInfoDictionaryVersion", "CFBundleName", "CFBundlePackageType", "CFBundleShortVersionString", "CFBundleTypeRole",
    "CFBundleURLName", "CFBundleURLSchemes", "CFBundleURLTypes", "CFBundleVersion", "ITSAppUsesNonExemptEncryption",
    "NSHumanReadableCopyright", "NSMicrophoneUsageDescription",
    # Local screen updates and session summaries each require explicit permission.
    # Discovery carries a fresh per-view name and accepts no audio or input.
    "NSBonjourServices", "NSLocalNetworkUsageDescription",
    # Pairing and opening a shared tab ask the device to verify the person.
    "NSFaceIDUsageDescription", "NSCameraUsageDescription", "NSLocationWhenInUseUsageDescription", "NSCalendarsFullAccessUsageDescription", "NSMotionUsageDescription",
    "UIAppFonts", "UIBackgroundModes", "UILaunchScreen", "UISupportedInterfaceOrientations~ipad", "VaporAPNSEnvironment",
    "VaporOfficialBuild",
}
# The speech service's Info.plist: no URL types, no document types, nothing but what launchd and
# the microphone prompt read.
SERVICE_PLIST_KEYS = {
    "CFBundleDevelopmentRegion", "CFBundleDisplayName", "CFBundleExecutable", "CFBundleIdentifier", "CFBundleInfoDictionaryVersion",
    "CFBundleName", "CFBundlePackageType", "CFBundleShortVersionString", "CFBundleVersion", "JoinExistingSession",
    "LSMinimumSystemVersion", "NSMicrophoneUsageDescription", "ServiceType", "XPCService",
}
URL_SCHEMES = {"vapor"}

# Audio capture symbols each Mach-O file of the built bundle imports, from `nm -u`, by path
# inside the bundle; a file not listed must import none. A symbol here is an import, not a
# call: in the app each is reached only through the files in the "audio capture" family. Any
# symbol of a capture family counts, not only those that open an input: the engine's
# configuration notification is listed because the two engines observe it. Run-time lookups
# of functions are listed too, since they reach a function without importing it.
CAPTURE_SYMBOL = re.compile(
    r"AVCapture|AVAudioEngine|AVAudioInputNode|AVAudioSinkNode|AVAudioRecorder|AVAudioSession|AVAudioApplication"
    r"|AudioQueueNewInput|AudioDeviceCreateIOProc|AudioDeviceAddIOProc|AudioDeviceStart|AudioOutputUnitStart"
    r"|AudioComponentInstanceNew|AudioComponentInstantiate|AudioUnitSetProperty|AUAudioUnit|AUGraph"
    r"|AudioHardwareCreateProcessTap|CATapDescription|AudioHardwareCreateAggregateDevice|MTAudioProcessingTap|CMIO"
    r"|SCStream|SCShareableContent|SCContentFilter|SFSpeech|CFBundleGetFunctionPointer|CFBundleGetDataPointer"
    r"|NSSpeechRecognizer|SHManagedSession")
# Run-time lookups, which count as capture symbols in every file but the main executable.
RUNTIME_LOOKUP = re.compile(r"^_(?:dlsym|dlopen|NSClassFromString|NSSelectorFromString|NSProtocolFromString|objc_getClass"
                            r"|objc_getRequiredClass|objc_getMetaClass|objc_lookUpClass)$")
MAIN_EXECUTABLE = "Contents/MacOS/Vapor"
PDF_EXECUTABLE = "Contents/MacOS/VaporPDFRenderer"
SPEECH_EXECUTABLE = "Contents/XPCServices/VaporSpeech.xpc/Contents/MacOS/VaporSpeech"
SYMBOL_LABEL = "capture symbols"
# The renderer imports no capture symbols. Until chunked capture
# is switched on, push-to-talk captures in the app (the main executable's list); the speech
# service holds the recorder that captures once the switch is on (`SpeechServiceRecorders`), so
# its executable imports the engine's two, and its list is checked against the service's own
# executable, which must be in the bundle. The change that switches capture on empties the main
# executable's list. Every executable the app's own `MacOS` and
# `XPCServices` folders hold must be listed here; an unlisted one fails. Other Mach-O files
# (frameworks, libraries, and the separately released helpers) are held to none unless listed.
CAPTURE_SYMBOLS = {
    PDF_EXECUTABLE: set(),
    SPEECH_EXECUTABLE: {"_AVAudioEngineConfigurationChangeNotification", "_OBJC_CLASS_$_AVAudioEngine"},
    MAIN_EXECUTABLE: {
        "_AVAudioEngineConfigurationChangeNotification",
        "_OBJC_CLASS_$_AVAudioEngine",
        "_OBJC_CLASS_$_AVCaptureDevice",
    },
}
# Vapor Browser 0.15.6 (100), 2cb35d4d, Sources/VaporBrowserUI/PresenceProbe.swift.
# cameraInUse (lines 357-379) reads the device list and running flags. responsiblePID
# (line 238) resolves responsibility_get_pid_responsible_for_pid to exclude Browser's
# own WebKit processes when checking microphone activity. Neither opens an input.
# Match the signed executable itself, in addition to the release ZIP and signature
# checks in stage-browser-release.py. A different build requires another review.
BROWSER_EXECUTABLE = "Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-browser"
BROWSER_PRESENCE_SHA256 = "5749cef63775c53fcff3679c2a0b0726ffde82cb0f6092cff2c777ad59dde7bc"
BROWSER_PRESENCE_IMPORTS = {"_CMIOObjectGetPropertyData", "_CMIOObjectGetPropertyDataSize", "_dlsym"}

# Browser starts this helper after the person chooses the phone for a passkey
# (WindowPhonePasskeys.present). OpenSSL uses dlopen and dlsym for its module
# loader, and objc2 resolves classes for CoreBluetooth. Pin the helper alone.
CAPTURE_SYMBOLS["Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-phone-passkey"] = {
    "_dlopen", "_dlsym", "_objc_getClass",
}
# Sparkle's run-time lookups, in the app's copy and in the bundled Browser's: it loads its own
# classes and system functions by name. Neither copy imports a capture symbol.
SPARKLE_LOOKUPS = {
    "Versions/B/Sparkle": {"_dlsym", "_NSClassFromString"},
    "Versions/B/Autoupdate": {"_dlsym"},
    "Versions/B/Updater.app/Contents/MacOS/Updater": {"_dlsym"},
    "Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer": {"_dlsym"},
}
for _framework in ("Contents/Frameworks/Sparkle.framework", "Contents/Helpers/VaporBrowser.app/Contents/Frameworks/Sparkle.framework"):
    for _file, _symbols in SPARKLE_LOOKUPS.items():
        CAPTURE_SYMBOLS[f"{_framework}/{_file}"] = _symbols
# The executables that must be in every bundle, and the folders whose executables must be listed.
REQUIRED_EXECUTABLES = {MAIN_EXECUTABLE, SPEECH_EXECUTABLE, PDF_EXECUTABLE}
OWN_EXECUTABLE = re.compile(r"^Contents/(?:MacOS/[^/]+|XPCServices/[^/]+\.xpc/Contents/MacOS/[^/]+)$")

WORD_BYTE = re.compile(rb"[A-Za-z0-9_]")

# `ProcessInfo.processInfo.arguments` or `.environment`, and an alias of the shared
# `ProcessInfo` held in a variable, which could read either later.
def process_info(member):
    direct = re.compile(rb"(?<![A-Za-z0-9_])(?:ProcessInfo|processInfo)\s*(?:\.\s*processInfo\s*)?\.\s*" + member + rb"(?![A-Za-z0-9_])")
    alias = re.compile(rb"=\s*(?:ProcessInfo\s*\.\s*)?processInfo(?!\s*\.)(?![A-Za-z0-9_])")
    return lambda data: direct.search(data) is not None or alias.search(data) is not None


# An import of WebKit, whole or of one declaration, with or without attributes.
WEBKIT_IMPORT = re.compile(rb"(?<![A-Za-z0-9_])import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?WebKit(?![A-Za-z0-9_])")

EXTRA_MATCH = {"launch arguments": process_info(rb"arguments"), "environment": process_info(rb"environment"),
               "web views": lambda data: WEBKIT_IMPORT.search(data) is not None}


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
    flags = frozenset(text for text in literals if text.startswith("-"))
    names = frozenset(text for text in literals if re.fullmatch(r"[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+", text))
    hands_environment = re.search(rb"environment\s*(?:\[|:\s*\[String\s*:\s*String\])", data) is not None
    return families, flags, names, hands_environment, URL_OPEN.search(data) is not None


@functools.lru_cache(maxsize=None)
def defaults_keys(data):
    return frozenset(a.decode() or b.decode() for a, b in DEFAULTS_KEY.findall(data))


# The speech service's start-up: core dumps off, then `xpc_main`, and nothing else first. A core
# file would hold the recording key and plain audio.
SERVICE_MAIN = re.compile(rb"func vaporSpeechServiceMain\(\) -> Never \{\s*guard disableCoreDumps\(\) else \{ _exit\(71\) \}\s*xpc_main \{")


def scan_service_main(files):
    """The service's main turns core dumps off before `xpc_main`, as its only earlier call, and
    exits when it cannot."""
    data = files.get(SPEECH_PROCESS)
    if data is None:
        return [f"service start-up: {SPEECH_PROCESS} is missing"]
    problems = []
    if not SERVICE_MAIN.search(data):
        problems.append(f"service start-up: {SPEECH_PROCESS} must exit unless disableCoreDumps() succeeds, then call xpc_main, with nothing between or before")
    code = b"\n".join(line for line in data.splitlines() if not line.lstrip().startswith(b"//"))
    calls = len(re.findall(rb"(?<![A-Za-z0-9_])xpc_main(?![A-Za-z0-9_])", code))
    if calls != 1:
        problems.append(f"service start-up: {SPEECH_PROCESS} names xpc_main {calls} times outside comments, pinned 1")
    if not re.search(rb"setrlimit\(RLIMIT_CORE, &limit\)", data) or b"rlimit(rlim_cur: 0, rlim_max: 0)" not in data:
        problems.append(f"service start-up: {SPEECH_PROCESS} must set RLIMIT_CORE to 0, soft and hard")
    return problems


def scan_sources(files):
    """What differs from the pins in `files` (path to bytes)."""
    problems = []
    known = {path: facts(data) for path, data in files.items()}
    for family, (_, expected) in FAMILIES.items():
        compare(problems, family, {path for path, fact in known.items() if family in fact[0]}, expected)
    compare(problems, "URL handler", {path for path, fact in known.items() if fact[4]}, URL_OPEN_FILES)
    grid = files.get(SESSION_VIEWPORT, b"")
    drag = b"NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp])"
    if grid.count(drag) != 1 or any(starts_word(grid.replace(drag, b""), word)
                                    for word in FAMILIES["key monitors"][0]):
        problems.append("session grid: expected one local left mouse monitor and no other event monitor")
    # Keep all other AVCapture, microphone, and recording APIs out of each camera view.
    video = b"AVCaptureDevice.requestAccess(for: .video)"
    for path in PHONE_CAMERAS:
        camera = files.get(path, b"")
        if camera.count(video) != 1 or any(starts_word(camera.replace(video, b""), word)
                                           for word in FAMILIES["audio capture"][0]):
            problems.append("phone camera: expected one video permission request and no audio capture")
    # A reply uses the same on-device engine and foreground permission prompt
    # as the new session editor. Pin the two entry points separately.
    reply = files.get(PHONE_REPLY, b"")
    permission = b"store.microphone.requestOnGesture { await AVAudioApplication.requestRecordPermission() }"
    recording = b"try recorder.startMicrophoneCapture()"
    active = b"guard allowed, UIApplication.shared.applicationState == .active else"
    other = reply.replace(permission, b"").replace(recording, b"")
    if (any(reply.count(call) != 1 for call in (permission, active, recording))
            or not reply.find(permission) < reply.find(active) < reply.find(recording)
            or any(starts_word(other, word) for word in FAMILIES["audio capture"][0])):
        problems.append("phone reply: expected a foreground gesture and one microphone start")
    # Flags in every file that reads the launch arguments, and no literal joined there.
    flags = set().union(*(fact[1] for fact in known.values() if "launch arguments" in fact[0]))
    compare(problems, "launch flags", flags, LAUNCH_FLAGS)
    for path in sorted(path for path, fact in known.items() if "launch arguments" in fact[0]):
        if JOINED_LITERAL.search(files[path]):
            problems.append(f"launch flags: {path} joins a string literal with +")
        if ESCAPED_LITERAL.search(files[path]):
            problems.append(f"launch flags: {path} escapes a character of a string literal")
    # The one web view, its UI delegate, and its media-capture answer, pinned token by token.
    problems += scan_web_views(files)
    problems += scan_service_main(files)
    # The keys each defaults reader reads.
    keys = {f"{path}: {key}" for path, fact in known.items() if "defaults" in fact[0]
            for key in defaults_keys(files[path])}
    compare(problems, "defaults keys", keys, {f"{path}: {key}" for path, pinned in DEFAULTS_KEYS.items() for key in pinned})
    # Names in every file that reads the environment or subscripts or takes an environment
    # dictionary (a reader may hand its dictionary to a pure helper).
    names = set().union(*(fact[2] for fact in known.values() if "environment" in fact[0] or fact[3]))
    compare(problems, "environment names", names, ENVIRONMENT_NAMES)
    return problems


PHONE_SERVICES = ["_vapor-tab._tcp", "_vapor-reads._tcp", "_vapor-edit._tcp", "_vapor-phone._tcp"]


def scan_plists(root=ROOT):
    problems = []
    bundle = (root / "scripts/bundle-app.sh").read_text(encoding="utf-8")
    compare(problems, "Mac Info.plist keys", set(re.findall(r"<key>(\w+)</key>", bundle)), MAC_PLIST_KEYS)
    template = bundle[bundle.index("<plist "):bundle.index("</plist>") + len("</plist>")]
    mac = plistlib.loads(template.replace("${OFFICIAL_BUILD_KEY}", "").encode())
    if mac.get("NSBonjourServices") != ["_vapor-reads._tcp", "_vapor-edit._tcp", "_vapor-phone._tcp"]:
        problems.append("Mac discovery: expected only the sharing, Mission schedule, and phone services")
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
    if phone.get("NSBonjourServices") != PHONE_SERVICES:
        problems.append("phone discovery: expected only the tab, sharing, Mission schedule, and phone services")
    share = plistlib.loads((root / "ios/Share/Info.plist").read_bytes())
    expected = {"NSExtensionPointIdentifier": "com.apple.share-services",
                "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).ShareViewController",
                "NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsText": True,
                                                                       "NSExtensionActivationSupportsImageWithMaxCount": 1,
                                                                       "NSExtensionActivationSupportsFileWithMaxCount": 1,
                                                                       "NSExtensionActivationSupportsWebURLWithMaxCount": 16}}}
    compare(problems, "share extension Info.plist keys", set(share),
            {"CFBundleDevelopmentRegion", "CFBundleDisplayName", "CFBundleExecutable", "CFBundleIdentifier",
             "CFBundleInfoDictionaryVersion", "CFBundleName", "CFBundlePackageType",
             "CFBundleShortVersionString", "CFBundleVersion", "NSExtension"})
    if share.get("NSExtension") != expected:
        problems.append("share extension: expected the explicit text, web link, image, and file share rules")
    service, keys = plistlib.loads((root / SERVICE_PLIST).read_bytes()), set()
    walk(service)
    compare(problems, "speech service Info.plist keys", keys, SERVICE_PLIST_KEYS)
    for text in re.findall(r"CFBundleURLSchemes</key>\s*<array>(.*?)</array>", bundle, re.S):
        schemes.update(re.findall(r"<string>([^<]*)</string>", text))
    compare(problems, "URL schemes", schemes, URL_SCHEMES)
    return problems


def capture_symbols(nm_output, lookups=False):
    """The capture symbols in an `nm -u -j` listing; with `lookups`, the run-time lookups too."""
    names = {line.strip().split()[-1] for line in nm_output.splitlines() if line.strip()}
    return {name for name in names if CAPTURE_SYMBOL.search(name) or (lookups and RUNTIME_LOOKUP.match(name))}


MACH_O_MAGIC = {b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}


def mach_o_files(root):
    """Every Mach-O file under `root` (or `root` itself), by path relative to the bundle; links skipped."""
    root = pathlib.Path(root)
    if root.is_file():
        return {MAIN_EXECUTABLE: root}
    out = {}
    for path in sorted(root.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as handle:
            if handle.read(4) in MACH_O_MAGIC:
                out[path.relative_to(root).as_posix()] = path
    return out


def scan_binary(root):
    files = mach_o_files(root)
    if MAIN_EXECUTABLE not in files:
        return [f"{SYMBOL_LABEL}: {MAIN_EXECUTABLE} is not in {root}"]
    listings = {name: subprocess.run(["nm", "-u", "-j", "-arch", "all", str(path)], capture_output=True, text=True, check=True).stdout
                for name, path in files.items()}
    browser_digest = None
    if BROWSER_EXECUTABLE in files:
        digest = hashlib.sha256()
        with files[BROWSER_EXECUTABLE].open("rb") as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(chunk)
        browser_digest = digest.hexdigest()
    return scan_symbols(listings, browser_digest=browser_digest)


def scan_symbols(listings, *, browser_digest=None):
    """What differs from the pinned capture symbols in `nm -u -j` listings, by file."""
    if isinstance(listings, str):
        # The main executable's listing, beside a speech service that imports its pinned set.
        listings = {MAIN_EXECUTABLE: listings, PDF_EXECUTABLE: "", SPEECH_EXECUTABLE: "\n".join(sorted(CAPTURE_SYMBOLS[SPEECH_EXECUTABLE]))}
    problems = []
    for name in sorted(REQUIRED_EXECUTABLES - set(listings)):
        problems.append(f"{SYMBOL_LABEL}: {name} is not in the bundle")
    for name in sorted(name for name in listings if OWN_EXECUTABLE.match(name) and name not in CAPTURE_SYMBOLS):
        problems.append(f"{SYMBOL_LABEL}: {name} is an executable with no pinned list")
    # Every file read, and the main executable even when it is missing. A pinned helper file the
    # bundle does not hold (an app built without the Browser) is not a problem.
    for name in sorted(set(listings) | {MAIN_EXECUTABLE}):
        found = capture_symbols(listings.get(name, ""), lookups=name != MAIN_EXECUTABLE)
        before = len(problems)
        expected = CAPTURE_SYMBOLS.get(name, set())
        if name == BROWSER_EXECUTABLE and browser_digest == BROWSER_PRESENCE_SHA256:
            expected = BROWSER_PRESENCE_IMPORTS
        compare(problems, f"{SYMBOL_LABEL} in {name}", found, expected)
        if len(problems) > before:
            problems.append(f"{SYMBOL_LABEL} imported by {name}: " + (", ".join(sorted(found)) or "none"))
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
