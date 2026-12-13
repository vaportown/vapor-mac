#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""spec[ref session.attachment.verified] Verify the PDF product without executing a fixture."""

from pathlib import Path
import plistlib
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


HERE = Path(__file__).parent
verify = runpy.run_path(str(HERE / "verify-app-linkage.py"))["verify"]


class PDFRendererTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.app = Path(root.name).resolve() / "Vapor.app"
        self.products = self.app / "Contents/MacOS"
        self.products.mkdir(parents=True)
        self.renderer = self.products / "VaporPDFRenderer"
        for product in ("Vapor", "VaporSpeech", "VaporPDFRenderer"):
            binary = self.products / product
            binary.write_bytes(b"synthetic")
            binary.chmod(0o755)

    def test_unavailable_renderer_before_assembly_preserves_installed_app(self):
        self.renderer.unlink()
        output = self.app.parent / "Installed.app"
        output.mkdir()
        sentinel = output / "keep"
        sentinel.write_text("prior")
        for linked in (False, True):
            if linked:
                self.renderer.symlink_to(self.products / "Vapor")
            result = subprocess.run(["bash", str(HERE / "bundle-app.sh"), "--skip-builtins",
                                     "--binary", str(self.products / "Vapor"), "--out", str(output)],
                                    capture_output=True, text=True, check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("VaporPDFRenderer", result.stderr)
            self.assertEqual(sentinel.read_text(), "prior")

    def test_renderer_linkage_checked_as_a_separate_root_on_every_architecture(self):
        for problem in ("", "slice", "dependency", "hash", "unsigned", "symlink"):
            with self.subTest(problem=problem):
                def command(args, **_):
                    if args[0] == "lipo":
                        return "arm64" if problem == "slice" and args[-1] == self.renderer else "arm64 x86_64"
                    if args[0] == "codesign":
                        self.assertEqual(args[-1], self.renderer)
                        letter = "c" if problem == "hash" else "a" if "arm64" in args else "b"
                        return "unsigned" if problem == "unsigned" else f"CDHash={letter * 40}\n"
                    self.assertEqual(args[0], "otool")
                    if problem == "dependency" and args[-1] == self.renderer and args[2] == "x86_64":
                        return "cmd LC_LOAD_DYLIB\nname /outside/other.dylib (offset 24)"
                    return ""
                # A missing architecture has a valid pin for the one slice it has.
                with (self.app / "Contents/Info.plist").open("wb") as target:
                    hashes = "a" * 40 if problem == "slice" else "a" * 40 + " " + "b" * 40
                    plistlib.dump({"CFBundleExecutable": "Vapor", "VaporPDFRendererHashes": hashes}, target)
                if problem == "symlink":
                    self.renderer.unlink()
                    self.renderer.symlink_to(self.products / "Vapor")
                with patch("subprocess.check_output", side_effect=command):
                    if problem:
                        message = "VaporPDFRenderer lacks required x86_64" if problem == "slice" else "VaporPDFRenderer"
                        with self.assertRaisesRegex(ValueError, message):
                            verify(self.app)
                    else:
                        verify(self.app)


if __name__ == "__main__":
    unittest.main()
