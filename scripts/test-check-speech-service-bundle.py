#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Tests for check-speech-service-bundle.py: the committed files pass, and planted faults in
them or in a built bundle fail. codesign, nm, and otool are stood in for, so this runs on Linux;
the macOS CI job runs the real check over the bundle it builds."""

import importlib.util
import pathlib
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("check_speech_service_bundle", ROOT / "scripts" / "check-speech-service-bundle.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

# `codesign -d --verbose=4` of an ad hoc build (standard error, then standard output), trimmed.
HEAD = """Identifier=town.vapor.mac.speech
Format=bundle with Mach-O thin (arm64)
CodeDirectory v=20500 size=5014 flags=0x10002(adhoc,runtime) hashes=143+10 location=embedded
Launch Constraints:
\tHas Parent Launch Constraints
\tHas Responsible Launch Constraints
Signature=adhoc
TeamIdentifier=not set
Runtime Version=14.0.0
"""
CONSTRAINT = """\t[Dict]
\t\t[Key] ccat
\t\t[Value]
\t\t\t[Int] 0
\t\t[Key] comp
\t\t[Value]
\t\t\t[Int] 1
\t\t[Key] reqs
\t\t[Value]
\t\t\t[Dict]
{entries}\t\t[Key] vers
\t\t[Value]
\t\t\t[Int] 1
"""


def entry(key, kind, value):
    return f"\t\t\t\t[Key] {key}\n\t\t\t\t[Value]\n\t\t\t\t\t[{kind}] {value}\n"


PARENT = CONSTRAINT.format(entries=entry("is-init-proc", "Bool", "true"))
ADHOC_RESPONSIBLE = CONSTRAINT.format(entries=entry("signing-identifier", "String", "town.vapor.mac"))
TEAM_RESPONSIBLE = CONSTRAINT.format(entries=entry("signing-identifier", "String", "town.vapor.mac") + entry("team-identifier", "String", "8AAP53VTW3"))
ADHOC = HEAD + PARENT + ADHOC_RESPONSIBLE
DEVELOPER_ID = (HEAD.replace("(adhoc,runtime)", "(runtime)").replace("Signature=adhoc\n", "")
                .replace("TeamIdentifier=not set", "Authority=Developer ID Application: Example (8AAP53VTW3)\n"
                         "Authority=Developer ID Certification Authority\nAuthority=Apple Root CA\nTeamIdentifier=8AAP53VTW3")
                + PARENT + TEAM_RESPONSIBLE)
# `otool -v -s __TEXT __objc_methname` of today's release service, trimmed.
METHNAMES = """VaporSpeech:
Contents of (__TEXT,__objc_methname) section
000000010009c5b6  class
000000010009c8f2  mainBundle
000000010009c9f9  path
000000010009ca27  performSelector:
000000010009cb44  respondsToSelector:
"""
NM = ("_xpc_main\n_xpc_connection_set_peer_code_signing_requirement\n_objc_msgSend\n"
      "_AVAudioEngineConfigurationChangeNotification\n_OBJC_CLASS_$_AVAudioEngine\n")
PINNED = "['_AVAudioEngineConfigurationChangeNotification', '_OBJC_CLASS_$_AVAudioEngine']"
OTOOL = """Load command 12
          cmd LC_LOAD_DYLIB
         name /usr/lib/libSystem.B.dylib (offset 24)
Load command 13
          cmd LC_LOAD_DYLIB
         name /System/Library/Frameworks/Foundation.framework/Versions/C/Foundation (offset 24)
Load command 14
          cmd LC_LOAD_DYLIB
         name /usr/lib/swift/libswiftXPC.dylib (offset 24)
"""


class Bundle:
    """A fake Vapor.app in a temporary folder, with the speech service built from the committed
    files, and stand-ins for codesign, nm, and otool."""

    def __init__(self, folder):
        self.app = pathlib.Path(folder) / "Vapor.app"
        service = self.app / check.SERVICE_PATH
        (self.app / "Contents/MacOS").mkdir(parents=True)
        (service / "Contents/MacOS").mkdir(parents=True)
        (self.app / "Contents/MacOS/Vapor").write_bytes(b"\xcf\xfa\xed\xfe" + bytes(28))
        (self.app / check.EXECUTABLE).write_bytes(b"\xcf\xfa\xed\xfe" + bytes(28))
        app_info = {"CFBundleIdentifier": "town.vapor.mac", "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45",
                    "LSMinimumSystemVersion": "14.0", "NSMicrophoneUsageDescription": "Speech becomes text on this Mac."}
        (self.app / "Contents/Info.plist").write_bytes(plistlib.dumps(app_info))
        info = check.load(ROOT / "Resources/SpeechService/Info.plist")
        info.update({key: app_info[key] for key in check.COPIED})
        self.info = info
        self.write_info()
        self.display = ADHOC
        self.app_display = None  # the service's, unless a test signs the app otherwise
        self.methnames = METHNAMES
        self.entitlements = {str(service): check.load(ROOT / "Resources/SpeechService/VaporSpeech.entitlements")}
        self.nm, self.otool = NM, OTOOL

    def sign_developer_id(self):
        """Developer ID: both displays, and each executable holding the requirement it checks."""
        self.display = DEVELOPER_ID
        app_requirement, service_requirement = check.release_requirements()
        (self.app / check.EXECUTABLE).write_bytes(b"\xcf\xfa\xed\xfe" + bytes(28) + app_requirement)
        (self.app / "Contents/MacOS/Vapor").write_bytes(b"\xcf\xfa\xed\xfe" + bytes(28) + service_requirement)

    def write_info(self):
        (self.app / check.SERVICE_PATH / "Contents/Info.plist").write_bytes(plistlib.dumps(self.info))

    def problems(self):
        return check.check_bundle(self.app, display=lambda path: self.app_display if path == self.app and self.app_display else self.display,
                                  entitlements_of=lambda path, arch=None: self.entitlements.get((str(path), arch), self.entitlements.get(str(path), {})),
                                  architectures_of=lambda _: ["arm64", "x86_64"],
                                  nm=lambda _: self.nm, otool=lambda _: self.otool, methnames=lambda _: self.methnames)


class SpeechServiceBundleTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.bundle = Bundle(self.folder.name)

    def tearDown(self):
        self.folder.cleanup()

    def test_the_committed_files_pass(self):
        self.assertEqual(check.check_repo(), [])

    def test_codesigns_display_is_read(self):
        facts = check.parse_display(ADHOC)
        self.assertEqual((facts["identifier"], facts["runtime"], check.signing_mode(facts)), ("town.vapor.mac.speech", True, "adhoc"))
        self.assertEqual(facts["constraints"], {"parent": {"is-init-proc": True}, "responsible": {"signing-identifier": "town.vapor.mac"}})
        facts = check.parse_display(DEVELOPER_ID)
        self.assertEqual(check.signing_mode(facts), "developer-id")
        self.assertEqual(facts["constraints"]["responsible"], {"signing-identifier": "town.vapor.mac", "team-identifier": "8AAP53VTW3"})

    def test_an_ad_hoc_and_a_developer_id_bundle_pass(self):
        self.assertEqual(self.bundle.problems(), [])
        self.bundle.sign_developer_id()
        self.assertEqual(self.bundle.problems(), [])

    def test_a_missing_or_wrong_constraint_fails(self):
        for display in [HEAD + PARENT, HEAD + ADHOC_RESPONSIBLE, HEAD.replace("\tHas Parent Launch Constraints\n", "") + ADHOC_RESPONSIBLE,
                        HEAD + PARENT + TEAM_RESPONSIBLE, DEVELOPER_ID.replace(TEAM_RESPONSIBLE, ADHOC_RESPONSIBLE),
                        HEAD + PARENT.replace("[Bool] true", "[Bool] false") + ADHOC_RESPONSIBLE]:
            with self.subTest(display):
                self.bundle.display = display
                self.assertTrue(any("launch constraints" in problem for problem in self.bundle.problems()))

    def test_no_runtime_another_identifier_or_another_team_fails(self):
        for display, problem in [(ADHOC.replace("(adhoc,runtime)", "(adhoc)"), "the service is not signed with the hardened runtime"),
                                 (ADHOC.replace("Identifier=town.vapor.mac.speech", "Identifier=VaporSpeech"),
                                  "the service is signed as 'VaporSpeech', expected 'town.vapor.mac.speech'"),
                                 (DEVELOPER_ID.replace("TeamIdentifier=8AAP53VTW3", "TeamIdentifier=ZZZZZZZZZZ"),
                                  "the service is neither ad hoc nor Developer ID signed by 8AAP53VTW3")]:
            with self.subTest(problem):
                self.bundle.display = display
                self.assertIn(problem, self.bundle.problems())

    def test_an_exception_entitlement_anywhere_fails(self):
        service = str(self.bundle.app / check.SERVICE_PATH)
        self.bundle.entitlements[service] = dict(self.bundle.entitlements[service], **{"com.apple.security.cs.disable-library-validation": True})
        problems = self.bundle.problems()
        self.assertIn("VaporSpeech.xpc claims com.apple.security.cs.disable-library-validation", problems)
        self.assertTrue(any("signed entitlements" in problem for problem in problems))
        self.bundle.entitlements = {service: self.bundle.entitlements[service] | {}}
        del self.bundle.entitlements[service]["com.apple.security.cs.disable-library-validation"]
        self.bundle.entitlements[str(self.bundle.app / "Contents/MacOS/Vapor")] = {"com.apple.security.cs.allow-jit": True}
        self.assertEqual(self.bundle.problems(), ["Contents/MacOS/Vapor claims com.apple.security.cs.allow-jit"])
        self.bundle.entitlements[str(self.bundle.app / "Contents/MacOS/Vapor")] = {}
        self.bundle.entitlements[str(self.bundle.app)] = {"com.apple.security.cs.allow-unsigned-executable-memory": True}
        self.assertEqual(self.bundle.problems(), ["Vapor.app claims com.apple.security.cs.allow-unsigned-executable-memory"])

    def test_only_the_app_and_speech_service_may_claim_the_session_group(self):
        group = "8AAP53VTW3.town.vapor.mac.speech-session"
        helper = self.bundle.app / "Contents/Helpers/VaporBrowser.app/Contents/MacOS/Vapor"
        helper.parent.mkdir(parents=True)
        helper.write_bytes(b"\xca\xfe\xba\xbf" + bytes(28))
        self.bundle.entitlements[str(self.bundle.app / "Contents/MacOS/Vapor")] = {"keychain-access-groups": [group]}
        self.bundle.entitlements[str(self.bundle.app / check.EXECUTABLE)] = {"keychain-access-groups": [group]}
        for claim in [group, "8AAP53VTW3.town.vapor.*", "*"]:
            with self.subTest(claim=claim):
                self.bundle.entitlements[(str(helper), "x86_64")] = {"keychain-access-groups": [claim]}
                self.assertEqual(self.bundle.problems(), [
                    "Contents/Helpers/VaporBrowser.app/Contents/MacOS/Vapor (x86_64) claims the speech session Keychain group"
                ])
        self.bundle.entitlements[(str(helper), "x86_64")] = {"keychain-access-groups": group}
        self.assertEqual(self.bundle.problems(), [
            "Contents/Helpers/VaporBrowser.app/Contents/MacOS/Vapor (x86_64) has malformed keychain-access-groups"
        ])
        self.bundle.entitlements[(str(helper), "x86_64")] = {"keychain-access-groups": [group + "-other"]}
        self.assertEqual(self.bundle.problems(), [])

    def test_unreadable_signature_stops_the_check(self):
        with patch.object(check.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "codesign")) as read:
            with self.assertRaises(subprocess.CalledProcessError):
                check.signed_entitlements("helper", "x86_64")
        command = read.call_args.args[0]
        self.assertEqual(command[command.index("--arch") + 1], "x86_64")
        self.assertTrue(read.call_args.kwargs["check"])

    def test_other_entitlements_fail(self):
        service = str(self.bundle.app / check.SERVICE_PATH)
        self.bundle.entitlements[service] = {"com.apple.security.device.audio-input": True}
        self.assertTrue(any("signed entitlements" in problem for problem in self.bundle.problems()))

    def test_a_debug_requirement_in_a_developer_id_build_fails(self):
        self.bundle.sign_developer_id()
        executable = self.bundle.app / check.EXECUTABLE
        executable.write_bytes(executable.read_bytes() + b' identifier "x" ' + check.DEBUG_MARKER)
        self.assertEqual(self.bundle.problems(), [f"{check.EXECUTABLE} holds a debug build's requirement in a Developer ID build"])
        self.bundle.display = ADHOC
        self.assertEqual(self.bundle.problems(), [])

    def test_a_developer_id_build_needs_the_release_requirements(self):
        app_requirement, service_requirement = check.release_requirements()
        for name, kept in [(check.EXECUTABLE, service_requirement), ("Contents/MacOS/Vapor", app_requirement)]:
            with self.subTest(name):
                self.bundle.sign_developer_id()
                # The other end's string alone, or an identifier-only requirement without the marker.
                (self.bundle.app / name).write_bytes(b"\xcf\xfa\xed\xfe" + bytes(28) + kept + b' identifier "town.vapor.mac"')
                what = "the app's" if name == check.EXECUTABLE else "the service's"
                self.assertEqual(self.bundle.problems(), [f"{name} lacks {what} release requirement in a Developer ID build"])

    def test_the_service_is_signed_the_way_the_app_is(self):
        self.bundle.sign_developer_id()
        self.bundle.display = ADHOC
        self.bundle.app_display = DEVELOPER_ID
        self.assertIn("the service is signed adhoc in an app signed developer-id", self.bundle.problems())
        self.bundle.display = DEVELOPER_ID
        self.bundle.app_display = ADHOC
        self.assertIn("the service is signed developer-id in an app signed adhoc", self.bundle.problems())
        self.bundle.app_display = ADHOC.replace("Signature=adhoc\n", "").replace("(adhoc,runtime)", "(runtime)")
        self.assertIn("the service is signed developer-id in an app signed otherwise", self.bundle.problems())

    def test_a_developer_id_team_without_a_developer_id_authority_fails(self):
        self.bundle.sign_developer_id()
        self.bundle.display = DEVELOPER_ID.replace("Authority=Developer ID Application: Example (8AAP53VTW3)",
                                                   "Authority=Apple Development: Example (8AAP53VTW3)")
        self.bundle.app_display = DEVELOPER_ID
        self.assertIn("the service is neither ad hoc nor Developer ID signed by 8AAP53VTW3", self.bundle.problems())

    def test_the_executable_is_checked(self):
        for nm, otool, problem in [
            (NM.replace("_xpc_main\n", ""), OTOOL, "the service's executable does not call xpc_main"),
            (NM + "_dlsym\n", OTOOL, "the service's executable imports capture symbols or run-time lookups "
             f"['_AVAudioEngineConfigurationChangeNotification', '_OBJC_CLASS_$_AVAudioEngine', '_dlsym'], pinned {PINNED}"),
            (NM + "_OBJC_CLASS_$_AVCaptureDevice\n", OTOOL, "the service's executable imports capture symbols or run-time lookups "
             f"['_AVAudioEngineConfigurationChangeNotification', '_OBJC_CLASS_$_AVAudioEngine', '_OBJC_CLASS_$_AVCaptureDevice'], pinned {PINNED}"),
            (NM.replace("_OBJC_CLASS_$_AVAudioEngine\n", ""), OTOOL, "the service's executable imports capture symbols or run-time lookups "
             f"['_AVAudioEngineConfigurationChangeNotification'], pinned {PINNED}"),
            (NM, OTOOL + "Load command 14\n          cmd LC_RPATH\n         path /work/.build/out/Products/Release (offset 12)\n",
             "the service's executable keeps the build path /work/.build/out/Products/Release"),
            (NM, OTOOL + "Load command 15\n          cmd LC_LOAD_DYLIB\n         name @rpath/libAppCore.dylib (offset 24)\n",
             "the service's executable links @rpath/libAppCore.dylib, which is not one of its libraries"),
            *[(NM, OTOOL + f"Load command 15\n          cmd LC_LOAD_DYLIB\n         name {framework} (offset 24)\n",
               f"the service's executable links {framework}, which is not one of its libraries")
              for framework in ["/System/Library/Frameworks/AVFoundation.framework/Versions/A/AVFoundation",
                                "/System/Library/Frameworks/AudioToolbox.framework/Versions/A/AudioToolbox",
                                "/System/Library/Frameworks/Speech.framework/Versions/A/Speech",
                                "/System/Library/Frameworks/ScreenCaptureKit.framework/Versions/A/ScreenCaptureKit",
                                "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
                                "/usr/lib/swift/libswiftScreenCaptureKit.dylib",
                                # Overlays the allowlist no longer holds, since no build links them.
                                "/usr/lib/swift/libswiftAVFoundation.dylib", "/usr/lib/swift/libswiftCoreImage.dylib",
                                "/usr/lib/swift/libswiftOSLog.dylib", "/usr/lib/swift/libswiftQuartzCore.dylib",
                                "/usr/lib/swift/libswiftSpatial.dylib"]],
            *[(NM + planted + "\n", OTOOL, "the service's executable imports capture symbols or run-time lookups "
               f"{sorted(['_AVAudioEngineConfigurationChangeNotification', '_OBJC_CLASS_$_AVAudioEngine', planted])}, pinned {PINNED}")
              for planted in ["_dlopen", "_NSSelectorFromString", "_NSProtocolFromString", "_objc_getRequiredClass", "_objc_getMetaClass"]],
            # The capture set links: the microphone's framework and its Swift overlay pass.
            (NM, OTOOL + "Load command 15\n          cmd LC_LOAD_DYLIB\n         name /System/Library/Frameworks/AVFAudio.framework/Versions/A/AVFAudio (offset 24)\n",
             None),
            *[(NM, OTOOL + f"Load command 15\n          cmd LC_LOAD_DYLIB\n         name {library} (offset 24)\n", None)
              for library in ["/System/Library/Frameworks/CoreAudio.framework/Versions/A/CoreAudio",
                              "/System/Library/Frameworks/SystemConfiguration.framework/Versions/A/SystemConfiguration",
                              *[f"/usr/lib/swift/libswift{name}.dylib" for name in check.SWIFT_OVERLAYS]]],
        ]:
            with self.subTest(problem):
                self.bundle.nm, self.bundle.otool = nm, otool
                self.assertEqual(self.bundle.problems(), [problem] if problem else [])

    def test_bundle_loading_selectors_fail(self):
        for selector in ["load", "loadAndReturnError:", "classNamed:", "principalClass", "bundleWithPath:", "initWithURL:"]:
            with self.subTest(selector):
                self.bundle.methnames = METHNAMES + f"000000010009cc18  {selector}\n"
                self.assertEqual(self.bundle.problems(),
                                 [f"the service's executable names selectors that load bundles or look classes up: ['{selector}']"])

    def test_the_release_requirements_are_read_from_the_source(self):
        app_requirement, service_requirement = check.release_requirements()
        self.assertTrue(app_requirement.startswith(b'anchor apple generic and identifier "town.vapor.mac" and '))
        self.assertTrue(service_requirement.startswith(b'anchor apple generic and identifier "town.vapor.mac.speech" and '))
        self.assertIn(b'certificate leaf[subject.OU] = "8AAP53VTW3"', app_requirement)
        self.assertIn(b'certificate leaf[subject.OU] = "8AAP53VTW3"', service_requirement)

    def test_the_layout_and_info_plist_are_checked(self):
        other = self.bundle.app / "Contents/XPCServices/Other.xpc"
        other.mkdir()
        self.assertEqual(self.bundle.problems(), ["Contents/XPCServices holds ['Other.xpc', 'VaporSpeech.xpc'], expected ['VaporSpeech.xpc']"])
        other.rmdir()
        for key, value in [("CFBundleIdentifier", "town.vapor.mac"), ("CFBundlePackageType", "APPL"), ("CFBundleVersion", "44"),
                           ("NSMicrophoneUsageDescription", "Something else."),
                           ("XPCService", {"ServiceType": "Application"}), ("XPCService", {"ServiceType": "User", "JoinExistingSession": True})]:
            with self.subTest(key=key, value=value):
                saved = self.bundle.info[key]
                self.bundle.info[key] = value
                self.bundle.write_info()
                self.assertTrue(any(problem.startswith(f"the service's {key} is") for problem in self.bundle.problems()))
                self.bundle.info[key] = saved
        self.bundle.info["CFBundleURLTypes"] = [{"CFBundleURLSchemes": ["vapor-speech"]}]
        self.bundle.write_info()
        self.assertTrue(any("Info.plist keys" in problem for problem in self.bundle.problems()))
        del self.bundle.info["CFBundleURLTypes"]
        self.bundle.write_info()
        (self.bundle.app / check.EXECUTABLE).unlink()
        self.assertEqual(self.bundle.problems(), [f"{check.EXECUTABLE} is missing"])

    def test_faults_in_the_committed_files_fail(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            shutil.copytree(ROOT / "Resources/SpeechService", root / "Resources/SpeechService")
            shutil.copy(ROOT / "Resources/Vapor.entitlements", root / "Resources/Vapor.entitlements")
            self.assertEqual(check.check_repo(root), [])

            def edit(name, change):
                path = root / "Resources" / name
                value = check.load(path)
                change(value)
                path.write_bytes(plistlib.dumps(value))

            edit("SpeechService/VaporSpeech.entitlements", lambda value: value.update({"com.apple.security.cs.allow-jit": True}))
            self.assertIn("VaporSpeech.entitlements claims com.apple.security.cs.allow-jit", check.check_repo(root))
            edit("SpeechService/VaporSpeech.entitlements", lambda value: value.pop("com.apple.security.cs.allow-jit"))
            edit("Vapor.entitlements", lambda value: value.update({"com.apple.security.cs.disable-library-validation": True}))
            self.assertEqual(check.check_repo(root), ["Vapor.entitlements claims com.apple.security.cs.disable-library-validation"])
            edit("Vapor.entitlements", lambda value: value.pop("com.apple.security.cs.disable-library-validation"))
            edit("SpeechService/launch-responsible.plist", lambda value: value.pop("team-identifier"))
            self.assertEqual(len(check.check_repo(root)), 1)
            edit("SpeechService/launch-responsible.plist", lambda value: value.update({"team-identifier": check.TEAM}))
            edit("SpeechService/Info.plist", lambda value: value["XPCService"].update({"JoinExistingSession": False}))
            self.assertEqual(len(check.check_repo(root)), 1)
            edit("SpeechService/Info.plist", lambda value: value["XPCService"].update({"JoinExistingSession": True}))
            edit("SpeechService/Info.plist", lambda value: value.update({"CFBundleURLTypes": [{"CFBundleURLSchemes": ["vapor-speech"]}]}))
            self.assertEqual(check.check_repo(root), ["Info.plist names URL or document types"])
            edit("SpeechService/Info.plist", lambda value: value.pop("CFBundleURLTypes"))
            edit("SpeechService/Info.plist", lambda value: value.update({"CFBundleDocumentTypes": []}))
            self.assertEqual(check.check_repo(root), ["Info.plist names URL or document types"])
            edit("SpeechService/Info.plist", lambda value: value.pop("CFBundleDocumentTypes"))
            # A non-exception entitlement the service does not need.
            edit("SpeechService/VaporSpeech.entitlements", lambda value: value.update({"com.apple.security.network.client": True}))
            self.assertEqual(len(check.check_repo(root)), 1)
            self.assertIn("com.apple.security.network.client", check.check_repo(root)[0])


if __name__ == "__main__":
    unittest.main()
