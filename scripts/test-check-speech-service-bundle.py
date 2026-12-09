#!/usr/bin/env python3
"""Tests for check-speech-service-bundle.py: the committed files pass, and planted faults in
them or in a built bundle fail. codesign, nm, and otool are stood in for, so this runs on Linux;
the macOS CI job runs the real check over the bundle it builds."""

import importlib.util
import pathlib
import plistlib
import shutil
import tempfile
import unittest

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
NM = "_xpc_main\n_xpc_connection_set_peer_code_signing_requirement\n_objc_msgSend\n"
OTOOL = """Load command 12
          cmd LC_LOAD_DYLIB
         name /usr/lib/libSystem.B.dylib (offset 24)
Load command 13
          cmd LC_LOAD_DYLIB
         name /System/Library/Frameworks/Foundation.framework/Versions/C/Foundation (offset 24)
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
        self.entitlements = {str(service): check.load(ROOT / "Resources/SpeechService/VaporSpeech.entitlements")}
        self.nm, self.otool = NM, OTOOL

    def write_info(self):
        (self.app / check.SERVICE_PATH / "Contents/Info.plist").write_bytes(plistlib.dumps(self.info))

    def problems(self):
        return check.check_bundle(self.app, display=lambda _: self.display,
                                  entitlements_of=lambda path: self.entitlements.get(str(path), {}),
                                  nm=lambda _: self.nm, otool=lambda _: self.otool)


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
        self.bundle.display = DEVELOPER_ID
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

    def test_other_entitlements_fail(self):
        service = str(self.bundle.app / check.SERVICE_PATH)
        self.bundle.entitlements[service] = {"com.apple.security.device.audio-input": True}
        self.assertTrue(any("signed entitlements" in problem for problem in self.bundle.problems()))

    def test_a_debug_requirement_in_a_developer_id_build_fails(self):
        self.bundle.display = DEVELOPER_ID
        (self.bundle.app / check.EXECUTABLE).write_bytes(b"\xcf\xfa\xed\xfe" + bytes(28) + b'identifier "x" ' + check.DEBUG_MARKER)
        self.assertEqual(self.bundle.problems(), [f"{check.EXECUTABLE} holds a debug build's requirement in a Developer ID build"])
        self.bundle.display = ADHOC
        self.assertEqual(self.bundle.problems(), [])

    def test_the_executable_is_checked(self):
        for nm, otool, problem in [
            ("_objc_msgSend\n", OTOOL, "the service's executable does not call xpc_main"),
            (NM + "_dlsym\n", OTOOL, "the service's executable imports capture symbols or run-time lookups: ['_dlsym']"),
            (NM + "_OBJC_CLASS_$_AVAudioEngine\n", OTOOL,
             "the service's executable imports capture symbols or run-time lookups: ['_OBJC_CLASS_$_AVAudioEngine']"),
            (NM, OTOOL + "Load command 14\n          cmd LC_RPATH\n         path /work/.build/out/Products/Release (offset 12)\n",
             "the service's executable keeps the build path /work/.build/out/Products/Release"),
            (NM, OTOOL + "Load command 14\n          cmd LC_LOAD_DYLIB\n         name @rpath/libAppCore.dylib (offset 24)\n",
             "the service's executable links @rpath/libAppCore.dylib, which is not a system library"),
        ]:
            with self.subTest(problem):
                self.bundle.nm, self.bundle.otool = nm, otool
                self.assertEqual(self.bundle.problems(), [problem])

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


if __name__ == "__main__":
    unittest.main()
