#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Tests for check-capture-entries.py: the repository passes, and planted ways in fail."""

import hashlib
import pathlib
import runpy
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCANNER = str(ROOT / "scripts" / "check-capture-entries.py")
entries = types.SimpleNamespace(**runpy.run_path(SCANNER))

# Read the scanner from source and run its normal repository check first.
# The tests read the tree again. Only identical bytes reuse the scanner's
# process-local token and fact caches across the two passes.
if __name__ == "__main__" and sys.argv[1:2] == ["--check"]:
    del sys.argv[1]
    status = entries.main([SCANNER])
    if status:
        sys.exit(status)

# The speech service's pinned capture symbols, as `nm -u -j` lists them.
SERVICE = "_AVAudioEngineConfigurationChangeNotification\n_OBJC_CLASS_$_AVAudioEngine\n"
SOURCES = entries.sources()


def problems_with(path, text):
    files = dict(SOURCES)
    files[path] = files.get(path, b"") + text.encode()
    return entries.scan_sources(files)


class CaptureEntryTests(unittest.TestCase):
    def test_preflight_stops_at_a_failed_repository_scan(self):
        command = "python3 scripts/test-check-capture-entries.py --check"
        self.assertIn(command, (ROOT / "scripts/verify-repo.sh").read_text().splitlines())
        with tempfile.TemporaryDirectory() as directory:
            scripts = pathlib.Path(directory) / "scripts"
            scripts.mkdir()
            (scripts / pathlib.Path(__file__).name).write_bytes(pathlib.Path(__file__).read_bytes())
            # A known exit code distinguishes a scanner failure from an import
            # error. --help keeps a broken runner from recursively running tests.
            (scripts / pathlib.Path(SCANNER).name).write_text(
                "def main(argv):\n    return 73 if argv == [__file__] else 74\n"
                "def sources():\n    return {}\n"
            )
            run = subprocess.run([sys.executable, *command.split()[1:], "--help"], cwd=directory,
                                 capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 73, run.stderr)

    def test_the_repository_matches_its_pins(self):
        self.assertGreater(len(SOURCES), 150)
        self.assertEqual(entries.scan_sources(SOURCES), [])
        self.assertEqual(entries.scan_plists(), [])

    def test_session_grid_observes_only_local_mouse_button_boundaries(self):
        path = "Sources/VaporApp/SessionSummaryViewport.swift"
        error = "session grid: expected one local left mouse monitor and no other event monitor"
        for extra in ("NSEvent.addLocalMonitorForEvents(matching: .keyDown)",
                      "NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp)",
                      "NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp])"):
            self.assertIn(error, problems_with(path, extra))
        changed = SOURCES[path].replace(b".leftMouseDown", b".keyDown")
        self.assertIn(error, entries.scan_sources({**SOURCES, path: changed}))

    def test_camera_permission_cannot_expand_to_audio(self):
        for path in ("Sources/VaporIOS/IOSCapture.swift", "Sources/VaporIOS/Tab/IOSTabScanner.swift"):
            for extra in ["AVCaptureDevice.requestAccess(for: .audio)", "AVAudioEngine()",
                          "AVCaptureDevice.requestAccess(for: .video)"]:
                with self.subTest(path=path, extra=extra):
                    self.assertIn("phone camera: expected one video permission request and no audio capture",
                                  problems_with(path, extra))

    def test_phone_reply_requires_one_foreground_permission_check(self):
        path = entries.PHONE_REPLY
        error = "phone reply: expected a foreground gesture and one microphone start"
        for extra in ["AVAudioEngine()", "try recorder.startMicrophoneCapture()"]:
            self.assertIn(error, problems_with(path, extra))
        for guard in [b"requestOnGesture", b"guard allowed", b"applicationState == .active"]:
            replaced = SOURCES[path].replace(guard, b"")
            self.assertIn(error, entries.scan_sources({**SOURCES, path: replaced}))

    # The security review's three plants.

    def test_a_longer_audio_queue_input_name_is_caught(self):
        found = problems_with("Sources/VaporApp/Planted.swift",
                              "import AudioToolbox\nfunc go() { AudioQueueNewInputWithDispatchQueue(&queue, &format, 0, q) { _, _, _, _, _ in } }\n")
        self.assertIn("audio capture: Sources/VaporApp/Planted.swift is not listed", found)

    def test_a_sink_node_on_the_input_node_is_caught(self):
        found = problems_with("Sources/VaporApp/Planted.swift",
                              "let engine = AVAudioEngine()\nlet sink = AVAudioSinkNode { _, _, _ in noErr }\n"
                              "engine.attach(sink); engine.connect(engine.inputNode, to: sink, format: nil)\n")
        self.assertIn("audio capture: Sources/VaporApp/Planted.swift is not listed", found)

    def test_a_flag_read_outside_the_delegate_with_a_built_class_name_is_caught(self):
        found = problems_with("Sources/VaporApp/Planted.swift",
                              'if CommandLine.arguments.contains("--record-now") {\n'
                              '    let session = (NSClassFromString("AVCapture" + "Session") as! NSObject.Type).init()\n}\n')
        self.assertIn("launch arguments: Sources/VaporApp/Planted.swift is not listed", found)
        self.assertIn("names built at run time: Sources/VaporApp/Planted.swift is not listed", found)
        self.assertIn("audio capture: Sources/VaporApp/Planted.swift is not listed", found)
        self.assertIn("launch flags: --record-now is not listed", found)

    # The second review's plants.

    def test_a_new_caller_of_a_capture_wrapper_is_caught(self):
        for word in ["TerminalDictation.run()", "EngineSpeechCapture(services: services)", "RealtimeDictationEngine()", "MicrophoneCaptureSource()"]:
            with self.subTest(word):
                self.assertIn("capture wrappers: Sources/VaporApp/Planted.swift is not listed",
                              problems_with("Sources/VaporApp/Planted.swift", f"func go() {{ _ = {word} }}\n"))

    def test_more_run_time_lookups_are_caught(self):
        for text in ['let c = Bundle.main.classNamed("Recorder")\n', 'let p = Bundle.main.principalClass\n',
                     'let f = CFBundleGetFunctionPointerForName(bundle, "Start" as CFString)\n', 'let c: AnyClass = objc_getRequiredClass("R")\n']:
            with self.subTest(text):
                self.assertIn("names built at run time: Sources/VaporApp/Planted.swift is not listed", problems_with("Sources/VaporApp/Planted.swift", text))

    def test_a_new_defaults_key_in_a_pinned_reader_is_caught(self):
        found = problems_with("Sources/VaporApp/PoolStore.swift", '\nlet planted = UserDefaults.standard.bool(forKey: "vapor.recordNow")\n')
        self.assertEqual(found, ['defaults keys: Sources/VaporApp/PoolStore.swift: "vapor.recordNow" is not listed'])
        found = problems_with("Sources/VaporApp/PoolStore.swift", "\nlet planted = UserDefaults.standard.bool(forKey: Self.recordNowKey)\n")
        self.assertEqual(found, ["defaults keys: Sources/VaporApp/PoolStore.swift: Self.recordNowKey is not listed"])

    def test_a_flag_built_from_pieces_in_the_delegate_is_caught(self):
        found = problems_with(entries.DELEGATE, '\nlet planted = CommandLine.arguments.contains("--record" + "-now")\n')
        self.assertIn(f"launch flags: {entries.DELEGATE} joins a string literal with +", found)
        found = problems_with(entries.DELEGATE, '\nlet planted = CommandLine.arguments.contains("-recordNow")\n')
        self.assertEqual(found, ["launch flags: -recordNow is not listed"])

    def test_a_new_web_view_is_caught(self):
        for text in ["let view = WKWebView(frame: .zero)\n", 'let js = "navigator.mediaDevices.getUserMedia({audio: true})"\n',
                     "import SwiftUI\nimport WebKit\nlet page = WebPage()\nlet view = WebView(page)\n",
                     "@preconcurrency import WebKit\n", "import struct WebKit.WebPage\n"]:
            with self.subTest(text):
                self.assertIn("web views: Sources/VaporUI/Planted.swift is not listed", problems_with("Sources/VaporUI/Planted.swift", text))

    # Other ways in.

    def test_a_new_flag_in_the_delegate_is_caught(self):
        found = problems_with(entries.DELEGATE, '\nlet planted = CommandLine.arguments.contains("--record-now")\n')
        self.assertEqual(found, ["launch flags: --record-now is not listed"])

    def test_apps_reads_only_the_named_test_and_render_controls(self):
        extra = '\nlet recording = CommandLine.arguments.contains("--record-now")\n'
        extra += 'let path = ProcessInfo.processInfo.environment["VAPOR_RECORD"]\n'
        self.assertCountEqual(problems_with(entries.APPS, extra),
                              ["launch flags: --record-now is not listed", "environment names: VAPOR_RECORD is not listed"])

    def test_arguments_and_environment_through_process_info_are_caught(self):
        found = problems_with("Sources/VaporML/Planted.swift", 'let a = ProcessInfo.processInfo.arguments\n')
        self.assertIn("launch arguments: Sources/VaporML/Planted.swift is not listed", found)
        found = problems_with("Sources/VaporML/Planted.swift", 'let info = ProcessInfo.processInfo\nlet e = info.environment["VAPOR_RECORD"]\n')
        self.assertIn("environment: Sources/VaporML/Planted.swift is not listed", found)
        self.assertIn("launch arguments: Sources/VaporML/Planted.swift is not listed", found)
        self.assertIn("environment names: VAPOR_RECORD is not listed", found)

    def test_c_and_vendored_capture_is_caught(self):
        for path, text in [("Vendor/Planted/tap.c", "AudioDeviceCreateIOProcID(device, proc, 0, &id);\n"),
                           ("Vendor/Planted/hal.h", "#define ON kAudioOutputUnitProperty_EnableIO\n"),
                           ("Sources/VaporApp/Planted.m", "[SCStreamConfiguration new].captureMicrophone = YES;\n"),
                           ("ios/Planted.mm", "auto r = [SFSpeechAudioBufferRecognitionRequest new];\n"),
                           ("Sources/VaporApp/Tap.swift", "let tap = CATapDescription(stereoMixdownOfProcesses: [])\n")]:
            with self.subTest(path):
                self.assertIn(f"audio capture: {path} is not listed", problems_with(path, text))

    def test_intents_url_handlers_and_key_monitors_are_caught(self):
        self.assertIn("intents, scripting, and services: Sources/VaporApp/Planted.swift is not listed",
                      problems_with("Sources/VaporApp/Planted.swift", "struct Record: AudioRecordingIntent {}\n"))
        self.assertIn("URL handler: Sources/VaporApp/Planted.swift is not listed",
                      problems_with("Sources/VaporApp/Planted.swift", "WindowGroup {}.onOpenURL { url in record(url) }\n"))
        self.assertIn("URL handler: Sources/VaporApp/Planted.swift is not listed",
                      problems_with("Sources/VaporApp/Planted.swift", "func application(_ app: NSApplication, open urls: [URL]) {}\n"))
        self.assertIn("key monitors: Sources/VaporApp/Planted.swift is not listed",
                      problems_with("Sources/VaporApp/Planted.swift", "NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { _ in }\n"))
        self.assertIn("defaults: Sources/VaporApp/Planted.swift is not listed",
                      problems_with("Sources/VaporApp/Planted.swift", 'if UserDefaults.standard.bool(forKey: "recordNow") {}\n'))

    def test_a_word_inside_another_word_is_not_a_use(self):
        self.assertEqual(problems_with("Sources/VaporApp/Planted.swift", "let myAVCaptureLikeName = 1\nlet environment = 2\n"), [])

    def test_the_ci_built_apps_imports_match_the_pins(self):
        # The capture symbols `nm -u -j` listed for the app CI built from this branch, among others.
        listing = ("_AVAudioEngineConfigurationChangeNotification\n_OBJC_CLASS_$_AVAudioEngine\n"
                   "_OBJC_CLASS_$_AVCaptureDevice\n_OBJC_CLASS_$_NSView\n_objc_msgSend\n")
        self.assertEqual(entries.scan_symbols(listing), [])
        main = f"capture symbols in {entries.MAIN_EXECUTABLE}"
        for planted in ["_AudioQueueNewInputWithDispatchQueue", "_OBJC_CLASS_$_AVAudioSinkNode", "_OBJC_CLASS_$_AVCaptureSession",
                        "_AudioHardwareCreateProcessTap", "_OBJC_CLASS_$_SCStream", "_OBJC_CLASS_$_SFSpeechAudioBufferRecognitionRequest",
                        "_AudioComponentInstantiate", "_NewAUGraph", "_CFBundleGetFunctionPointerForName", "_MTAudioProcessingTapCreate",
                        "_CMIOObjectGetPropertyData", "_AudioUnitSetProperty"]:
            with self.subTest(planted):
                self.assertIn(f"{main}: {planted} is not listed", entries.scan_symbols(listing + planted + "\n"))
        self.assertIn(f"{main}: _OBJC_CLASS_$_AVCaptureDevice is listed but no longer found",
                      entries.scan_symbols(listing.replace("_OBJC_CLASS_$_AVCaptureDevice\n", "")))

    def test_every_mach_o_file_in_the_bundle_is_read(self):
        sparkle = "Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
        self.assertEqual(entries.scan_symbols({entries.MAIN_EXECUTABLE: "_OBJC_CLASS_$_AVAudioEngine\n_AVAudioEngineConfigurationChangeNotification\n"
                                                                     "_OBJC_CLASS_$_AVCaptureDevice\n", entries.SPEECH_EXECUTABLE: SERVICE, entries.PDF_EXECUTABLE: "",
                                               sparkle: "_objc_msgSend\n_dlsym\n_NSClassFromString\n"}), [])
        self.assertIn(f"capture symbols in {sparkle}: _AudioQueueNewInput is not listed",
                      entries.scan_symbols({entries.MAIN_EXECUTABLE: "_OBJC_CLASS_$_AVAudioEngine\n_AVAudioEngineConfigurationChangeNotification\n"
                                                                     "_OBJC_CLASS_$_AVCaptureDevice\n", sparkle: "_AudioQueueNewInput\n"}))
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder) / "Vapor.app"
            (root / "Contents/MacOS").mkdir(parents=True)
            (root / "Contents/Helpers/Tool.app/Contents/MacOS").mkdir(parents=True)
            (root / entries.MAIN_EXECUTABLE).write_bytes(b"\xcf\xfa\xed\xfe" + bytes(28))
            (root / "Contents/Helpers/Tool.app/Contents/MacOS/Tool").write_bytes(b"\xca\xfe\xba\xbe" + bytes(28))
            (root / "Contents/Info.plist").write_bytes(b"<plist/>")
            (root / "Contents/MacOS/link").symlink_to(root / entries.MAIN_EXECUTABLE)
            self.assertEqual(sorted(entries.mach_o_files(root)), ["Contents/Helpers/Tool.app/Contents/MacOS/Tool", entries.MAIN_EXECUTABLE])

    def test_only_the_admitted_browser_binary_can_read_camera_status(self):
        path = "Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-browser"
        digest = "13d9d97442bf45f8d78869607cd499b36567ebee4e978aa7f24e5fb23b0341b4"
        symbols = ["_CMIOObjectGetPropertyData", "_CMIOObjectGetPropertyDataSize", "_dlsym"]
        listing = "\n".join(symbols)
        bundle = {entries.MAIN_EXECUTABLE: SERVICE + "_OBJC_CLASS_$_AVCaptureDevice\n",
                  entries.SPEECH_EXECUTABLE: SERVICE, entries.PDF_EXECUTABLE: ""}
        self.assertFalse(entries.scan_symbols(bundle))
        self.assertEqual(entries.scan_symbols({**bundle, path: listing}, browser_digest=digest), [])
        for changed in [None, "0" + digest[1:], digest[:-1]]:
            with self.subTest(changed=changed):
                failures = entries.scan_symbols({**bundle, path: listing}, browser_digest=changed)
                for symbol in symbols:
                    self.assertIn(f"capture symbols in {path}: {symbol} is not listed", failures)
        for symbol in symbols:
            reduced = "\n".join(item for item in symbols if item != symbol)
            failures = entries.scan_symbols({**bundle, path: reduced}, browser_digest=digest)
            self.assertIn(f"capture symbols in {path}: {symbol} is listed but no longer found", failures)
        for symbol in ["_CMIOStreamDeckPlay", "_CMIOObjectSetPropertyData", "_dlopen", "_AudioQueueNewInput",
                       "_OBJC_CLASS_$_AVCaptureDevice", "_OBJC_CLASS_$_AVAudioEngine"]:
            failures = entries.scan_symbols({**bundle, path: listing + "\n" + symbol}, browser_digest=digest)
            self.assertIn(f"capture symbols in {path}: {symbol} is not listed", failures)
        sibling = path + "-other"
        failures = entries.scan_symbols({**bundle, sibling: listing}, browser_digest=digest)
        for symbol in symbols:
            self.assertIn(f"capture symbols in {sibling}: {symbol} is not listed", failures)

    def test_browser_import_approval_follows_the_executable_bytes(self):
        listings = {entries.MAIN_EXECUTABLE: SERVICE + "_OBJC_CLASS_$_AVCaptureDevice\n",
                    entries.SPEECH_EXECUTABLE: SERVICE, entries.PDF_EXECUTABLE: "",
                    entries.BROWSER_EXECUTABLE: "_CMIOObjectGetPropertyData\n_CMIOObjectGetPropertyDataSize\n_dlsym"}
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            initial = b"\xcf\xfa\xed\xfe" + bytes(28)
            for name in listings:
                target = root / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(initial)

            def nm(command, **options):
                self.assertEqual(command[:-1], ["nm", "-u", "-j", "-arch", "all"])
                name = pathlib.Path(command[-1]).relative_to(root).as_posix()
                return subprocess.CompletedProcess(command, 0, stdout=listings[name])

            synthetic = {"BROWSER_PRESENCE_SHA256": hashlib.sha256(initial).hexdigest()}
            with mock.patch.object(subprocess, "run", side_effect=nm), mock.patch.dict(entries.scan_binary.__globals__, synthetic):
                self.assertEqual(entries.scan_binary(root), [])
                (root / entries.BROWSER_EXECUTABLE).write_bytes(initial + b"changed")
                self.assertIn(f"capture symbols in {entries.BROWSER_EXECUTABLE}: _dlsym is not listed",
                              entries.scan_binary(root))

    def test_only_the_bundled_phone_passkey_helper_can_use_its_three_lookups(self):
        path = "Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-phone-passkey"
        main = "_OBJC_CLASS_$_AVAudioEngine\n_AVAudioEngineConfigurationChangeNotification\n_OBJC_CLASS_$_AVCaptureDevice\n"
        bundle = {entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: SERVICE, entries.PDF_EXECUTABLE: ""}
        lookups = "_dlopen\n_dlsym\n_objc_getClass\n"
        self.assertEqual(entries.scan_symbols(bundle), [])
        self.assertEqual(entries.scan_symbols({**bundle, path: lookups}), [])
        for symbol in ["_NSClassFromString", "_OBJC_CLASS_$_AVCaptureDevice", "_OBJC_CLASS_$_AVAudioEngine", "_AudioQueueNewInput"]:
            with self.subTest(symbol=symbol):
                self.assertIn(f"capture symbols in {path}: {symbol} is not listed",
                              entries.scan_symbols({**bundle, path: lookups + symbol + "\n"}))
        self.assertIn(f"capture symbols in {path}: _dlsym is listed but no longer found",
                      entries.scan_symbols({**bundle, path: lookups.replace("_dlsym\n", "")}))
        sibling = path + "-other"
        self.assertIn(f"capture symbols in {sibling}: _dlopen is not listed",
                      entries.scan_symbols({**bundle, sibling: lookups}))

    def test_run_time_lookups_count_outside_the_main_executable(self):
        main = "_OBJC_CLASS_$_AVAudioEngine\n_AVAudioEngineConfigurationChangeNotification\n_OBJC_CLASS_$_AVCaptureDevice\n"
        sparkle = "Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
        browser = "Contents/Helpers/VaporBrowser.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
        self.assertEqual(entries.scan_symbols({entries.MAIN_EXECUTABLE: main + "_dlsym\n_NSClassFromString\n", entries.SPEECH_EXECUTABLE: SERVICE, entries.PDF_EXECUTABLE: "",
                                               sparkle: "_dlsym\n_NSClassFromString\n", browser: "_dlsym\n"}), [])
        for path, planted in [(entries.SPEECH_EXECUTABLE, "_dlsym"), (entries.SPEECH_EXECUTABLE, "_objc_getClass"),
                              (browser, "_NSClassFromString"), ("Contents/Frameworks/libswift_Planted.dylib", "_objc_lookUpClass"),
                              (entries.SPEECH_EXECUTABLE, "_OBJC_CLASS_$_NSSpeechRecognizer"),
                              (entries.SPEECH_EXECUTABLE, "_OBJC_CLASS_$_SHManagedSession"),
                              (entries.SPEECH_EXECUTABLE, "_OBJC_CLASS_$_AVCaptureDevice")]:
            with self.subTest(planted):
                self.assertIn(f"capture symbols in {path}: {planted} is not listed",
                              entries.scan_symbols({entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: SERVICE, path: SERVICE + planted + "\n"}
                                                   if path == entries.SPEECH_EXECUTABLE else
                                                   {entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: SERVICE, path: planted + "\n"}))

    # Other recognizers, defaults reads, escaped flags, and the speech service.

    def test_other_recognizers_are_caught(self):
        for text in ["let r = NSSpeechRecognizer()\n", "import ShazamKit\n", "let s = SHManagedSession()\n"]:
            with self.subTest(text):
                self.assertIn("audio capture: Sources/VaporApp/Planted.swift is not listed", problems_with("Sources/VaporApp/Planted.swift", text))

    def test_more_ways_to_read_a_defaults_key_are_caught(self):
        for text, key in [('\nlet planted = UserDefaults.standard.value(forKeyPath: "vapor.recordNow")\n', '"vapor.recordNow"'),
                          ('\nlet planted = UserDefaults.standard.dictionaryWithValues(forKeys: ["recordNow"])\n', '["recordNow"]'),
                          ('\nlet planted = CFPreferencesCopyAppValue("recordNow" as CFString, kCFPreferencesCurrentApplication)\n', '"recordNow"')]:
            with self.subTest(text):
                self.assertIn(f"defaults keys: Sources/VaporApp/PoolStore.swift: {key} is not listed",
                              problems_with("Sources/VaporApp/PoolStore.swift", text))

    def test_an_escaped_flag_in_a_file_that_reads_the_arguments_is_caught(self):
        for text in ['\nlet planted = CommandLine.arguments.contains("--rec\\u{6F}rd")\n',
                     '\nlet planted = CommandLine.arguments.contains("\\("--rec")ord")\n']:
            with self.subTest(text):
                self.assertIn(f"launch flags: {entries.DELEGATE} escapes a character of a string literal", problems_with(entries.DELEGATE, text))

    def test_raw_escapes_and_interpolated_flags_are_caught(self):
        for text in ['\nlet planted = CommandLine.arguments.contains(#"--rec\\#u{6F}rd"#)\n',
                     '\nlet planted = CommandLine.arguments.contains(#"--rec\\#(tail)"#)\n',
                     '\nlet planted = CommandLine.arguments.contains("\\(prefix)ord")\n',
                     '\nlet planted = CommandLine.arguments.contains("--rec\\(tail)")\n']:
            with self.subTest(text):
                self.assertIn(f"launch flags: {entries.DELEGATE} escapes a character of a string literal", problems_with(entries.DELEGATE, text))
        # An ordinary interpolation is not a flag.
        self.assertEqual(problems_with(entries.DELEGATE, '\nlet planted = "\\(count), recording"\n'), [])

    def test_whole_domain_and_other_preferences_reads_are_caught(self):
        for text, key in [('\nlet planted = CFPreferencesGetAppBooleanValue("recordNow" as CFString, app, nil)\n', '"recordNow"'),
                          ('\nlet planted = CFPreferencesGetAppIntegerValue("recordNow" as CFString, app, nil)\n', '"recordNow"'),
                          ('\nlet planted = CFPreferencesCopyValue(key, app, user, host)\n', "key"),
                          ('\nlet planted = CFPreferencesCopyMultiple(nil, app, user, host)\n', "nil"),
                          ('\nlet planted = UserDefaults.standard.persistentDomain(forName: "town.vapor.mac")\n', "persistentDomain"),
                          ('\nlet planted = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)\n', "volatileDomain")]:
            with self.subTest(text):
                self.assertIn(f"defaults keys: Sources/VaporApp/PoolStore.swift: {key} is not listed",
                              problems_with("Sources/VaporApp/PoolStore.swift", text))

    def test_the_one_web_view_must_deny_media_capture(self):
        renderer = entries.RENDERER
        text = SOURCES[renderer].decode()
        maker = "let webView = WKWebView(frame: .zero, configuration: config)"
        answer = "                        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {\n        Self.mediaCaptureDecision\n"
        for old, new in [
            # The decision, the method, or the delegate changed.
            ("public static let mediaCaptureDecision: WKPermissionDecision = .deny",
             "public static let mediaCaptureDecision: WKPermissionDecision = .grant"),
            ("decideMediaCapturePermissionsFor origin", "decideOtherPermissionsFor origin"),
            ("webView.uiDelegate = handler", "_ = handler"),
            # A second web view in the same file, with no delegate.
            (maker, maker + "\n    let spare = WKWebView(frame: .zero, configuration: config)\n    _ = spare"),
            # A web view made with `.init`, beside or instead of the pinned one.
            (maker, maker + "\n    _ = WKWebView.init(frame: .zero, configuration: config)"),
            (maker, "let webView = WKWebView.init(frame: .zero, configuration: config)"),
            ("func makeNSView(context: Context) -> WKWebView {", "func makeNSView(context: Context) -> WKWebView {\n        _ = WKWebView .init(frame: .zero)"),
            # The delegate taken away after it is set, here or in an update.
            ("webView.uiDelegate = handler", "webView.uiDelegate = handler\n    webView.uiDelegate = nil"),
            ("func updateNSView(_ view: WKWebView, context: Context) {", "func updateNSView(_ view: WKWebView, context: Context) {\n        view.uiDelegate = nil"),
            # The method answering grant while the constant stays `.deny`.
            (answer, answer.replace("Self.mediaCaptureDecision", ".grant")),
            (answer, answer.replace("Self.mediaCaptureDecision", "Self.mediaCaptureDecision == .deny ? .grant : .deny")),
            # A web view hidden in a comment-looking string or behind an interpolation.
            (maker, maker + '\n    _ = "//\\(WKWebView(frame: .zero))"'),
        ]:
            with self.subTest(new):
                self.assertIn(old, text)
                files = dict(SOURCES)
                files[renderer] = text.replace(old, new, 1).encode()
                problems = [p for p in entries.scan_sources(files) if p.startswith("web views:")]
                self.assertTrue(problems, "the change passes the web view pins")
        # Comments change nothing.
        files = dict(SOURCES)
        files[renderer] = text.replace(maker, maker + "\n    // WKWebView(frame: .zero) .grant uiDelegate = nil\n    /* WKWebView.init( */").encode()
        self.assertEqual([p for p in entries.scan_sources(files) if p.startswith("web views:")], [])

    def test_a_file_naming_a_web_view_must_be_pinned(self):
        files = dict(SOURCES)
        files["Sources/VaporUI/Planted.swift"] = b"import WebKit\nlet planted = WKWebView(frame: .zero)\n"
        self.assertIn("web views: Sources/VaporUI/Planted.swift names WKWebView and is not pinned", entries.scan_sources(files))

    def test_the_swift_tokens_follow_strings_comments_and_interpolation(self):
        self.assertEqual(entries.swift_tokens('let a = "x // y" // gone\nlet b = 1 /* gone /* nested */ gone */ -> c'),
                         ["let", "a", "=", "x", "y", "let", "b", "=", "1", "->", "c"])
        self.assertEqual(entries.swift_tokens('"a\\("//")b" ; d'), ["a", "b", ";", "d"])
        self.assertEqual(entries.swift_tokens('#"raw \\#(f(x)) \\(y)"# z'), ["raw", "f", "(", "x", ")", "y", "z"])
        self.assertEqual(entries.swift_tokens('"""\nmulti " // still \\(q)\n""" w'), ["multi", "still", "q", "w"])

    def test_pdf_renderer_is_required_and_cannot_import_capture_symbols(self):
        renderer = "Contents/MacOS/VaporPDFRenderer"
        main = "\n".join(entries.CAPTURE_SYMBOLS[entries.MAIN_EXECUTABLE])
        siblings = {entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: SERVICE}
        self.assertIn(f"capture symbols: {renderer} is not in the bundle", entries.scan_symbols(siblings))
        self.assertEqual(entries.scan_symbols({**siblings, renderer: "_CGPDFDocumentCreateWithProvider"}), [])
        for symbol in ["_dlsym", "_OBJC_CLASS_$_AVCaptureDevice"]:
            self.assertIn(f"capture symbols in {renderer}: {symbol} is not listed",
                          entries.scan_symbols({**siblings, renderer: symbol}))

    def test_every_executable_of_the_app_is_listed_and_the_service_holds_its_pinned_set(self):
        main = "_OBJC_CLASS_$_AVAudioEngine\n_AVAudioEngineConfigurationChangeNotification\n_OBJC_CLASS_$_AVCaptureDevice\n"
        self.assertEqual(entries.CAPTURE_SYMBOLS[entries.SPEECH_EXECUTABLE],
                         {"_AVAudioEngineConfigurationChangeNotification", "_OBJC_CLASS_$_AVAudioEngine"})
        self.assertEqual(entries.scan_symbols({entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: "_xpc_main\n" + SERVICE, entries.PDF_EXECUTABLE: ""}), [])
        self.assertIn(f"capture symbols in {entries.SPEECH_EXECUTABLE}: _OBJC_CLASS_$_AVAudioEngine is listed but no longer found",
                      entries.scan_symbols({entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: "_xpc_main\n"}))
        self.assertIn(f"capture symbols: {entries.SPEECH_EXECUTABLE} is not in the bundle",
                      entries.scan_symbols({entries.MAIN_EXECUTABLE: main}))
        self.assertIn(f"capture symbols in {entries.SPEECH_EXECUTABLE}: _OBJC_CLASS_$_AVCaptureDevice is not listed",
                      entries.scan_symbols({entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: SERVICE + "_OBJC_CLASS_$_AVCaptureDevice\n"}))
        for unlisted in ["Contents/MacOS/VaporHelper", "Contents/XPCServices/Other.xpc/Contents/MacOS/Other"]:
            with self.subTest(unlisted):
                self.assertIn(f"capture symbols: {unlisted} is an executable with no pinned list",
                              entries.scan_symbols({entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: SERVICE, unlisted: "_objc_msgSend\n"}))

    def test_the_speech_service_is_pinned(self):
        self.assertIn("XPC connections: Sources/VaporApp/Planted.swift is not listed",
                      problems_with("Sources/VaporApp/Planted.swift", "let c = xpc_connection_create(nil, nil)\n"))
        self.assertIn("XPC connections: Sources/VaporApp/Planted.swift is not listed",
                      problems_with("Sources/VaporApp/Planted.swift", "let c = NSXPCConnection(serviceName: \"x\")\n"))
        self.assertIn("launch arguments: Sources/VaporSpeech/SpeechServiceProcess.swift is not listed",
                      problems_with(entries.SPEECH_PROCESS, "\nlet planted = CommandLine.arguments\n"))
        self.assertIn("environment: Sources/VaporSpeech/SpeechServiceProcess.swift is not listed",
                      problems_with(entries.SPEECH_PROCESS, '\nlet planted = ProcessInfo.processInfo.environment["X"]\n'))

    def test_the_service_turns_core_dumps_off_before_xpc_main(self):
        process = SOURCES[entries.SPEECH_PROCESS].decode()
        for label, text in [
            ("a call before", process.replace("    guard disableCoreDumps()", "    planted()\n    guard disableCoreDumps()")),
            ("no call", process.replace("    guard disableCoreDumps() else { _exit(71) }\n", "")),
            ("a call between", process.replace(" else { _exit(71) }\n", " else { _exit(71) }\n    planted()\n")),
            ("the result ignored", process.replace("    guard disableCoreDumps() else { _exit(71) }\n", "    _ = disableCoreDumps()\n")),
            ("no exit on failure", process.replace("else { _exit(71) }", "else { return planted() }")),
            ("a soft limit only", process.replace("rlimit(rlim_cur: 0, rlim_max: 0)", "rlimit(rlim_cur: 0, rlim_max: RLIM_INFINITY)")),
            ("a second xpc_main", process + "\nfunc planted() { xpc_main { _ in } }\n"),
        ]:
            with self.subTest(label):
                self.assertNotEqual(text, process)
                files = dict(SOURCES)
                files[entries.SPEECH_PROCESS] = text.encode()
                self.assertTrue([p for p in entries.scan_sources(files) if p.startswith("service start-up:")], label)

    def test_the_new_run_time_lookups_are_caught(self):
        main = "_OBJC_CLASS_$_AVAudioEngine\n_AVAudioEngineConfigurationChangeNotification\n_OBJC_CLASS_$_AVCaptureDevice\n"
        for planted in ["_dlopen", "_NSSelectorFromString", "_NSProtocolFromString", "_objc_getRequiredClass", "_objc_getMetaClass"]:
            with self.subTest(planted):
                self.assertIn(f"capture symbols in {entries.SPEECH_EXECUTABLE}: {planted} is not listed",
                              entries.scan_symbols({entries.MAIN_EXECUTABLE: main, entries.SPEECH_EXECUTABLE: SERVICE + planted + "\n"}))

    def test_a_bundle_listing_without_the_main_executable_fails(self):
        sparkle = "Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
        found = entries.scan_symbols({sparkle: "_dlsym\n_NSClassFromString\n"})
        self.assertIn(f"capture symbols in {entries.MAIN_EXECUTABLE}: _OBJC_CLASS_$_AVAudioEngine is listed but no longer found", found)

    def test_schedule_discovery_does_not_accept_missing_or_other_services(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            for name in ["scripts/bundle-app.sh", "ios/Info.plist", "ios/Share/Info.plist", entries.SERVICE_PLIST]:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_bytes((ROOT / name).read_bytes())
            self.assertEqual(entries.scan_plists(root), [])
            phone = root / "ios/Info.plist"
            info = entries.plistlib.loads(phone.read_bytes())
            expected = ["_vapor-tab._tcp", "_vapor-reads._tcp", "_vapor-edit._tcp", "_vapor-phone._tcp"]
            self.assertEqual(info["NSBonjourServices"], expected)
            for services in [expected[:-1], [*expected, "_extra._tcp"], [*expected, "_vapor-edit._tcp"]]:
                info["NSBonjourServices"] = services
                phone.write_bytes(entries.plistlib.dumps(info))
                self.assertIn("phone discovery: expected only the tab, sharing, Mission schedule, and phone services",
                              entries.scan_plists(root))
            phone.write_bytes((ROOT / "ios/Info.plist").read_bytes())
            bundle = root / "scripts/bundle-app.sh"
            source = bundle.read_text()
            service = "<string>_vapor-edit._tcp</string>"
            self.assertEqual(source.count(service), 1)
            for mutation in ["", service * 2, service + "<string>_extra._tcp</string>"]:
                bundle.write_text(source.replace(service, mutation))
                self.assertIn("Mac discovery: expected only the sharing, Mission schedule, and phone services",
                              entries.scan_plists(root))

    def test_url_types_in_the_service_info_plist_are_caught(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            for name in ["scripts/bundle-app.sh", "ios/Info.plist", "ios/Share/Info.plist", entries.SERVICE_PLIST]:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_bytes((ROOT / name).read_bytes())
            self.assertEqual(entries.scan_plists(root), [])
            phone = root / "ios/Info.plist"
            info = entries.plistlib.loads(phone.read_bytes())
            info["NSBonjourServices"].append("_other._tcp")
            phone.write_bytes(entries.plistlib.dumps(info))
            self.assertIn("phone discovery: expected only the tab, sharing, Mission schedule, and phone services", entries.scan_plists(root))
            phone.write_bytes((ROOT / "ios/Info.plist").read_bytes())
            share = root / "ios/Share/Info.plist"
            info = entries.plistlib.loads(share.read_bytes())
            rules = info["NSExtension"]["NSExtensionAttributes"]
            rules["NSExtensionActivationRule"] = "TRUEPREDICATE"
            share.write_bytes(entries.plistlib.dumps(info))
            self.assertIn("share extension: expected the explicit text, web link, image, and file share rules", entries.scan_plists(root))
            share.write_bytes((ROOT / "ios/Share/Info.plist").read_bytes())
            bundle = root / "scripts/bundle-app.sh"
            source = bundle.read_text()
            exported = "<key>UTExportedTypeDeclarations</key><array/>"
            bundle.write_text(source.replace("<key>CFBundleName</key>", exported + "<key>CFBundleName</key>"))
            self.assertIn("Mac Info.plist keys: UTExportedTypeDeclarations is not listed", entries.scan_plists(root))
            bundle.write_text(source)
            service = entries.plistlib.loads((root / entries.SERVICE_PLIST).read_bytes())
            service["CFBundleURLTypes"] = [{"CFBundleURLSchemes": ["vapor-speech"]}]
            (root / entries.SERVICE_PLIST).write_bytes(entries.plistlib.dumps(service))
            found = entries.scan_plists(root)
            self.assertIn("speech service Info.plist keys: CFBundleURLTypes is not listed", found)

    def test_capture_symbols_are_read_from_nm(self):
        listing = "_OBJC_CLASS_$_AVAudioEngine\n_OBJC_CLASS_$_NSView\n_AudioQueueNewInput\n_objc_msgSend\n"
        self.assertEqual(entries.capture_symbols(listing), {"_OBJC_CLASS_$_AVAudioEngine", "_AudioQueueNewInput"})


if __name__ == "__main__":
    unittest.main()
