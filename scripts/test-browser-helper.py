#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Bounded, platform-independent tests for the helper packaging admission guard."""
import importlib.util
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("browser_helper_guard", ROOT / "scripts/verify-browser-helper.py")
assert SPEC and SPEC.loader
GUARD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GUARD)


class BrowserHelperTests(unittest.TestCase):
    def fixture(self, root, version):
        app = pathlib.Path(root) / "VaporBrowser.app"
        executable = app / "Contents/MacOS/vapor-browser"
        executable.parent.mkdir(parents=True, exist_ok=True)
        executable.write_text("fixture only; never executed\n")
        executable.chmod(0o755)
        with (app / "Contents/Info.plist").open("wb") as target:
            plistlib.dump({"CFBundleIdentifier": "town.vapor.browser", "CFBundleExecutable": "vapor-browser",
                          "CFBundleShortVersionString": version}, target)
        return app

    def test_fixed_and_future_stable_versions(self):
        with tempfile.TemporaryDirectory() as root:
            for version in ["0.3.3", "0.3.10", "0.4.0", "1.0.0", "0.3.3+build.12"]:
                with self.subTest(version=version):
                    GUARD.verify(self.fixture(root, version))

    def test_old_prerelease_and_invalid_versions(self):
        with tempfile.TemporaryDirectory() as root:
            for version in ["0.3.0", "0.3.1", "0.3.2", "0.2.99", "0.3.3-rc.1", "1.0.0-beta", "", "v0.3.3", "0.3"]:
                with self.subTest(version=version), self.assertRaisesRegex(ValueError, "stable VaporBrowser 0.3.3"):
                    GUARD.verify(self.fixture(root, version))

    def test_missing_or_wrong_helper(self):
        with tempfile.TemporaryDirectory() as root:
            with self.assertRaises(ValueError):
                GUARD.verify(pathlib.Path(root) / "Missing.app")
            app = self.fixture(root, "0.3.3")
            (app / "Contents/MacOS/vapor-browser").unlink()
            with self.assertRaisesRegex(ValueError, "executable"):
                GUARD.verify(app)

    def test_explicit_old_artifact_fails_before_build_or_output_mutation(self):
        with tempfile.TemporaryDirectory() as root:
            app = self.fixture(root, "0.3.2")
            output = pathlib.Path(root) / "Vapor.app"
            output.mkdir()
            sentinel = output / "preserved"
            sentinel.write_text("existing artifact")
            result = subprocess.run(["bash", str(ROOT / "scripts/bundle-app.sh"), "--browser-app", str(app),
                                     "--binary", str(pathlib.Path(root) / "missing-binary"), "--out", str(output)],
                                    capture_output=True, text=True, check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("stable VaporBrowser 0.3.3", result.stderr)
            self.assertEqual(sentinel.read_text(), "existing artifact")


if __name__ == "__main__":
    unittest.main()
