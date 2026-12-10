#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Tests for `bundle-speech-service.sh assemble` on real Mach-O files: no run path is left in
any architecture of the service's executable. It needs clang, lipo, otool and plutil, so it runs
on macOS and is skipped elsewhere; the macOS CI job runs it."""

import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "bundle-speech-service.sh"
TOOLS = ("xcrun", "lipo", "otool", "install_name_tool", "plutil")
SOURCE = "int main(void) { return 0; }\n"


def run(*args):
    return subprocess.run([str(arg) for arg in args], capture_output=True, text=True)


@unittest.skipUnless(sys.platform == "darwin" and all(shutil.which(tool) for tool in TOOLS), "needs the macOS build tools")
class AssembleTests(unittest.TestCase):
    def setUp(self):
        self.work = pathlib.Path(tempfile.mkdtemp(prefix="vapor-speech-bundle-"))
        self.addCleanup(shutil.rmtree, self.work, ignore_errors=True)
        (self.work / "main.c").write_text(SOURCE)
        self.app = self.work / "Vapor.app"
        (self.app / "Contents").mkdir(parents=True)
        with open(self.app / "Contents" / "Info.plist", "wb") as handle:
            plistlib.dump({
                "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45", "LSMinimumSystemVersion": "14.0",
                "NSMicrophoneUsageDescription": "Vapor listens when you dictate a prompt.",
            }, handle)

    def build(self, name, arch, rpaths):
        """An executable for one architecture with the given run paths."""
        out = self.work / name
        flags = [f"-Wl,-rpath,{path}" for path in rpaths]
        built = run("xcrun", "clang", self.work / "main.c", "-arch", arch, *flags, "-o", out)
        self.assertEqual(built.returncode, 0, built.stderr)
        return out

    def universal(self, arm_rpaths, intel_rpaths):
        arm = self.build("arm64", "arm64", arm_rpaths)
        intel = self.build("x86_64", "x86_64", intel_rpaths)
        out = self.work / "VaporSpeech"
        made = run("lipo", "-create", arm, intel, "-output", out)
        self.assertEqual(made.returncode, 0, made.stderr)
        return out

    def assemble(self, binary):
        result = run("bash", SCRIPT, "assemble", self.app, binary)
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.app / "Contents" / "XPCServices" / "VaporSpeech.xpc" / "Contents" / "MacOS" / "VaporSpeech"

    def run_paths(self, binary):
        return [line for line in run("otool", "-l", binary).stdout.splitlines() if "LC_RPATH" in line]

    def test_a_path_both_architectures_share_is_removed_from_both(self):
        # The 0.14.4 release build: /usr/lib/swift in each architecture.
        binary = self.universal(["/usr/lib/swift"], ["/usr/lib/swift"])
        self.assertEqual(len(self.run_paths(binary)), 2)
        service = self.assemble(binary)
        self.assertEqual(self.run_paths(service), [])
        self.assertEqual(sorted(run("lipo", "-archs", service).stdout.split()), ["arm64", "x86_64"])

    def test_a_path_only_one_architecture_has_is_removed(self):
        binary = self.universal(
            ["/usr/lib/swift", "/build/.build/arm64-apple-macosx/release"],
            ["/usr/lib/swift", "/build/.build/x86_64-apple-macosx/release"],
        )
        service = self.assemble(binary)
        self.assertEqual(self.run_paths(service), [])
        self.assertEqual(sorted(run("lipo", "-archs", service).stdout.split()), ["arm64", "x86_64"])

    def test_one_architecture_is_edited_in_place(self):
        binary = self.build("VaporSpeech", "arm64", ["/usr/lib/swift", "/build/.build/debug"])
        service = self.assemble(binary)
        self.assertEqual(self.run_paths(service), [])
        self.assertEqual(run("lipo", "-archs", service).stdout.split(), ["arm64"])

    def test_the_service_takes_its_versions_from_the_app(self):
        service = self.assemble(self.build("VaporSpeech", "arm64", []))
        with open(service.parent.parent / "Info.plist", "rb") as handle:
            info = plistlib.load(handle)
        self.assertEqual(info["CFBundleShortVersionString"], "1.2.3")
        self.assertEqual(info["CFBundleVersion"], "45")


if __name__ == "__main__":
    unittest.main()
