#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

import importlib.util
from pathlib import Path
import plistlib
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

spec = importlib.util.spec_from_file_location("desktop", Path(__file__).with_name("sign-vapor-desktop.py"))
desktop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(desktop)


class DesktopSigningTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.app = self.root / desktop.APP
        self.contents = self.app / "Contents"
        self.info = {
            "CFBundleIdentifier": desktop.BUNDLE, "CFBundleExecutable": "Vapor",
            "CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "1",
            "SUFeedURL": desktop.FEED, "SUPublicEDKey": desktop.PUBLIC_KEY,
            **{key: True for key in desktop.SETTINGS},
        }
        for name in [*desktop.SPARKLE, "MacOS/Vapor", "Helpers/vapor", "Helpers/vapord",
                     "Helpers/vapor-trail-0.6.17", "Helpers/vapor-plugin-host"]:
            file = self.contents / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(bytes.fromhex("cffaedfe0c000001"))
            file.chmod(0o755)

    def inspect(self, **changes):
        (self.contents / "Info.plist").write_bytes(plistlib.dumps(dict(self.info, **changes)))
        with patch.object(desktop, "run"):
            desktop.inspect_bundle(self.app, "1.0.0", "1")

    def test_desktop_build_is_official_only_in_the_reviewed_release_step(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/sign-vapor-desktop.yml").read_text()
        self.assertEqual(workflow.count("VAPOR_OFFICIAL_BUILD"), 1)
        self.assertIn('VAPOR_OFFICIAL_BUILD="1" bash scripts/build-mac-app.sh', workflow)
        self.assertIn('test "$(spctl --status)" = "assessments enabled"', workflow)
        self.assertIn('app.environment = [', workflow)
        self.assertIn('"DO_NOT_TRACK": "1"]', workflow)
        self.assertIn("test-vapor-desktop-upgrade.py --qualify", workflow)

    def test_native_checks_run_before_signing_and_dock_launch_runs_on_the_fresh_copy(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/sign-vapor-desktop.yml").read_text()
        build, rest = workflow.split("\n  sign:\n")
        sign, qualify = rest.split("\n  qualify:\n")
        for stage in (build, qualify):
            self.assertNotIn("secrets.", stage)
        self.assertIn("needs: build", sign)
        self.assertIn("needs: sign", qualify)
        setup = build.index("bash scripts/setup-blood.sh")
        plain = build.index("scripts/desktop-fixture.py --quick-build")
        fixtures = build.index("scripts/desktop-fixture.py --desktop --quick-build")
        pipes = build.index('scripts/test-desktop-pipes.py "$native"')
        journey = build.index('VAPOR_MAC_TEST_NATIVE_TERMINAL="$native"')
        package = build.index('VAPOR_OFFICIAL_BUILD="1" bash scripts/build-mac-app.sh')
        self.assertTrue(setup < plain < fixtures < pipes < journey < package)
        self.assertNotIn("setup-blood.sh", sign)
        self.assertIn("app.processIdentifier", qualify)
        self.assertIn("activationPolicy == .regular", qualify)

    def test_shared_cli_helpers_and_existing_desktop_daemon_keep_their_identifiers(self):
        source = "c" * 40
        resources = self.contents / "Resources"
        resources.mkdir()
        with patch.object(desktop, "run") as signed, patch.dict(desktop.os.environ, DESKTOP_SOURCE=source):
            desktop.sign_bundle(self.app, ("codesign", "--sign", "fixture"), self.root)
        self.assertEqual((resources / "VaporSource.txt").read_text(), source + "\n")
        helpers = self.contents / "Helpers"
        for helper, identifier in (("vapor", "town.vapor.vapor"), ("vapord", "vapord"),
                                   ("vapor-plugin-host", "town.vapor.vapor-plugin-host")):
            commands = [c.args for c in signed.call_args_list if c.args[-1] == helpers / helper]
            self.assertEqual(len(commands), 2)
            create, verify = commands
            self.assertEqual(create[create.index("--identifier") + 1], identifier)
            self.assertEqual(create[create.index("--pagesize") + 1], "16384")
            self.assertIn("--verify", verify)
            self.assertIn(f'identifier "{identifier}"', str(verify))
        others = [c for c in signed.call_args_list if c.args[-1] not in
                  (helpers / "vapor", helpers / "vapord", helpers / "vapor-plugin-host")]
        self.assertTrue(all("--identifier" not in c.args for c in others))
        with patch.dict(desktop.os.environ, DESKTOP_SOURCE=source), self.assertRaises(ValueError):
            self.inspect()

    def test_rejects_an_injected_source_file_and_a_missing_pin(self):
        resources = self.contents / "Resources"
        resources.mkdir()
        stamp = resources / "VaporSource.txt"
        with patch.object(desktop, "run") as signed, patch.dict(desktop.os.environ, DESKTOP_SOURCE="main"):
            with self.assertRaises(ValueError):
                desktop.sign_bundle(self.app, ("codesign",), self.root)
            signed.assert_not_called()
        stamp.write_text("candidate")
        with patch.object(desktop, "run") as signed, patch.dict(desktop.os.environ, DESKTOP_SOURCE="e" * 40):
            with self.assertRaises(FileExistsError):
                desktop.sign_bundle(self.app, ("codesign",), self.root)
            signed.assert_not_called()
        self.assertEqual(stamp.read_text(), "candidate")

    def test_refuses_redirected_updates_legacy_app_and_extra_programs(self):
        self.inspect()
        for key, replacement in (("SUFeedURL", "https://example.org/"), ("SUPublicEDKey", "other"),
                                 ("CFBundleIdentifier", "town.vapor.mac"), ("CFBundleVersion", "2"),
                                 *((field, False) for field in desktop.SETTINGS)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.inspect(**{key: replacement})
        (self.contents / "Helpers/unrelated").touch()
        with self.assertRaisesRegex(ValueError, "Unexpected helper"):
            self.inspect()

    def test_only_expected_framework_links_are_allowed(self):
        for path in ("Versions/Current", "Sparkle", "../../../scripts/sign-vapor-desktop.py"):
            archive = self.root / "candidate.tar.gz"
            with tarfile.open(archive, "w:gz") as out:
                member = tarfile.TarInfo(f"Vapor.app/Contents/{desktop.FRAMEWORK}/{path}")
                member.type = tarfile.SYMTYPE
                member.linkname = "/tmp"
                out.addfile(member)
            with self.assertRaises(ValueError), tempfile.TemporaryDirectory() as folder:
                desktop.unpack(archive, Path(folder) / "stage")

    # spec[test update.apps.own-channel]
    def test_release_feed_binds_the_update_to_this_app_and_build(self):
        archive = self.root / "Vapor-1.0.0-macos.zip"
        archive.write_bytes(b"zip")
        signature = "A" * 86 + "=="
        feed = ET.fromstring(desktop.appcast("1.0.0", "2", archive, signature))
        self.assertEqual(feed.findtext("channel/{*}bundleIdentifier"), "town.vapor.app")
        item = feed.find("channel/item")
        self.assertEqual(item.findtext("{*}version"), "2")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("length"), "3")
        self.assertIn("/desktop-v1.0.0-2/Vapor-1.0.0-macos.zip", enclosure.get("url"))
        for invalid in ("0", "2.3", "2<"):
            with self.assertRaises(ValueError):
                desktop.appcast("1.0.0", invalid, archive, signature)


if __name__ == "__main__":
    unittest.main()
