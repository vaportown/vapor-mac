#!/usr/bin/env python3
"""Tests for check-capture-entries.py: the repository passes, and planted ways in fail."""

import importlib.util
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("check_capture_entries", ROOT / "scripts" / "check-capture-entries.py")
entries = importlib.util.module_from_spec(spec)
spec.loader.exec_module(entries)

SOURCES = entries.sources()


def problems_with(path, text):
    files = dict(SOURCES)
    files[path] = files.get(path, b"") + text.encode()
    return entries.scan_sources(files)


class CaptureEntryTests(unittest.TestCase):
    def test_the_repository_matches_its_pins(self):
        self.assertGreater(len(SOURCES), 150)
        self.assertEqual(entries.scan_sources(SOURCES), [])
        self.assertEqual(entries.scan_plists(), [])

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

    # Other ways in.

    def test_a_new_flag_in_the_delegate_is_caught(self):
        found = problems_with(entries.DELEGATE, '\nlet planted = CommandLine.arguments.contains("--record-now")\n')
        self.assertEqual(found, ["launch flags: --record-now is not listed"])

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
        for planted in ["_AudioQueueNewInputWithDispatchQueue", "_OBJC_CLASS_$_AVAudioSinkNode", "_OBJC_CLASS_$_AVCaptureSession",
                        "_AudioHardwareCreateProcessTap", "_OBJC_CLASS_$_SCStream", "_OBJC_CLASS_$_SFSpeechAudioBufferRecognitionRequest"]:
            with self.subTest(planted):
                self.assertIn(f"capture symbols: {planted} is not listed", entries.scan_symbols(listing + planted + "\n"))
        self.assertIn("capture symbols: _OBJC_CLASS_$_AVCaptureDevice is listed but no longer found",
                      entries.scan_symbols(listing.replace("_OBJC_CLASS_$_AVCaptureDevice\n", "")))

    def test_capture_symbols_are_read_from_nm(self):
        listing = "_OBJC_CLASS_$_AVAudioEngine\n_OBJC_CLASS_$_NSView\n_AudioQueueNewInput\n_objc_msgSend\n"
        self.assertEqual(entries.capture_symbols(listing), {"_OBJC_CLASS_$_AVAudioEngine", "_AudioQueueNewInput"})


if __name__ == "__main__":
    unittest.main()
