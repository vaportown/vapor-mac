#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

import importlib.util
import os
from pathlib import Path
import plistlib
import tarfile
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("music", Path(__file__).with_name("sign-vapor-music.py"))
music = importlib.util.module_from_spec(spec)
spec.loader.exec_module(music)


class MusicSigningTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def test_archives_cannot_escape_or_extend_the_signing_job(self):
        for name, link in [
            ("../scripts/sign-vapor-music.py", ""),
            ("other.app/Info.plist", ""),
            (music.APP + "/../other.app", ""),
            (music.APP + "/Contents/Resources/pty", "/bin/bash"),
            (music.APP + "/Contents/Frameworks/Mantle.framework/Versions/Current", "../../.."),
        ]:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as scratch:
                archive = self.root / "candidate.tar.gz"
                with tarfile.open(archive, "w:gz") as out:
                    member = tarfile.TarInfo(name)
                    if link:
                        member.type = tarfile.SYMTYPE
                        member.linkname = link
                    out.addfile(member)
                with self.assertRaises(ValueError):
                    music.unpack(archive, Path(scratch) / "stage")

    def test_only_the_expected_bundle_version_and_executables_pass(self):
        app = self.root / music.APP
        contents = app / "Contents"
        for relative in music.EXECUTABLES:
            file = contents / relative
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(bytes.fromhex("cffaedfe0c000001"))
            file.chmod(0o755)
        (contents / "Resources/app.asar").touch()
        info = {
            "CFBundleIdentifier": music.BUNDLE, "CFBundleExecutable": "Vapor Music",
            "CFBundleShortVersionString": "1", "CFBundleVersion": "1",
            "ElectronAsarIntegrity": {"Resources/app.asar": {"algorithm": "SHA256"}},
        }
        plist = contents / "Info.plist"
        plist.write_bytes(plistlib.dumps(info))
        with patch.object(music, "run") as command:
            music.inspect_bundle(app, "1")
            command.assert_called_once_with("codesign", "--verify", "--deep", "--strict", app)
        with self.assertRaisesRegex(ValueError, "version"):
            music.inspect_bundle(app, "2")
        (contents / "Resources/pty").unlink()
        with self.assertRaisesRegex(ValueError, "layout"):
            music.inspect_bundle(app, "1")
        plist.write_bytes(plistlib.dumps(dict(info, CFBundleIdentifier="other")))
        with self.assertRaisesRegex(ValueError, "Wrong app"):
            music.inspect_bundle(app, "1")

    def test_signing_failure_and_notary_rejection_stop_the_release(self):
        with patch.object(music, "run", side_effect=InterruptedError) as command:
            with self.assertRaises(InterruptedError):
                music.sign_bundle(self.root / music.APP, ("codesign",), self.root)
            self.assertEqual(command.call_count, 1)
        with patch.object(music, "run", return_value='{"status":"Invalid","id":"fixture"}') as submit:
            with self.assertRaisesRegex(ValueError, "rejected"):
                music.notarize("archive", self.root / music.APP, "key", "fixture")
            self.assertEqual(submit.call_count, 1)

    def test_codesign_searches_the_imported_identity_and_restores_the_list_on_failure(self):
        keychain = self.root / "signing.keychain-db"
        original = ("/tmp/first chain", "/tmp/second")
        fingerprint = "A" * 40
        commands = []

        def capture(*args, **kwargs):
            commands.append(args)
            if args == ("security", "list-keychains", "-d", "user"):
                return "".join(f'    "{name}"\n' for name in original)
            if args[:2] == ("security", "find-identity"):
                return f'1) {fingerprint} "Developer ID Application: Fixture ({music.TEAM})"'
            if args[0] == "codesign":
                raise InterruptedError

        fixture = {
            "APPLE_TEAM_ID": music.TEAM, "APPLE_DEVELOPER_ID_P12_BASE64": "",
            "APPLE_DEVELOPER_ID_P12_PASSWORD": "", "APPLE_NOTARY_KEY_ID": "", "APPLE_NOTARY_KEY_P8": "",
        }
        with patch.dict(os.environ, fixture, clear=True), patch.object(music, "run", side_effect=capture), \
                patch.object(music.secrets, "token_urlsafe", return_value="fixture"):
            with self.assertRaises(InterruptedError):
                music.sign_release(self.root / music.APP, self.root)
        search = ("security", "list-keychains", "-d", "user")
        self.assertEqual(commands[0], search)
        self.assertIn((*search, "-s", keychain, *original), commands[:-3])
        imported = next(args for args in commands if args[:2] == ("security", "import"))
        self.assertNotIn("-A", imported)
        self.assertEqual(imported[imported.index("-T") + 1], "/usr/bin/codesign")
        signing = commands[-3]
        self.assertNotIn("--keychain", signing)
        self.assertEqual(signing[signing.index("--sign") + 1], fingerprint)
        self.assertEqual(commands[-2:], [(*search, "-s", *original), ("security", "delete-keychain", keychain)])


if __name__ == "__main__":
    unittest.main()
