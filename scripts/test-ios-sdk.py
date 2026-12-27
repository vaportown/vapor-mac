#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Exercise the SDK check with Xcode bundle metadata, without signing or uploading."""
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest


class IOSSDKTests(unittest.TestCase):
    def setUp(self):
        self.check = runpy.run_path(str(Path(__file__).with_name("check-ios-sdk.py")))["check_app"]
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name) / "Vapor.app"
        self.share = self.app / "PlugIns/Share.appex"
        self.write(self.app)

    def write(self, bundle, **fields):
        info = dict(DTXcode="2700", DTSDKName="iphoneos27.0", MinimumOSVersion="17.0")
        info.update(fields)
        bundle.mkdir(parents=True, exist_ok=True)
        (bundle / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))

    def test_device_and_simulator_keep_the_ios_17_deployment_target(self):
        self.check(self.app, "iphoneos")
        self.write(self.share, DTXcode="2810", DTSDKName="iphoneos28.1")
        self.check(self.app, "iphoneos")
        for bundle in (self.app, self.share):
            self.write(bundle, DTXcode="2730", DTSDKName="iphonesimulator27.3")
        self.check(self.app, "iphonesimulator")
        with self.assertRaisesRegex(ValueError, "Vapor.app"):
            self.check(self.app, "iphoneos")

    def test_rejects_old_or_malformed_versions_in_either_bundle(self):
        self.write(self.share)
        for bundle in (self.app, self.share):
            for fields in (dict(DTXcode="2660", DTSDKName="iphoneos26.5"),
                           dict(DTXcode="2660"), dict(DTSDKName="iphoneos26.5"),
                           dict(DTSDKName="iphoneos27.bad"), dict(DTXcode="27000"), dict(DTXcode=2700)):
                with self.subTest(bundle=bundle.name, fields=fields):
                    self.write(bundle, **fields)
                    with self.assertRaisesRegex(ValueError, bundle.name):
                        self.check(self.app, "iphoneos")
            self.write(bundle)

    def test_rejects_incomplete_export(self):
        self.write(self.share)
        metadata = self.share / "Info.plist"
        metadata.write_bytes(plistlib.dumps({}))
        with self.assertRaisesRegex(ValueError, "Share.appex"):
            self.check(self.app, "iphoneos")
        metadata.write_bytes(b"bplist00")
        with self.assertRaises(plistlib.InvalidFileException):
            self.check(self.app, "iphoneos")


if __name__ == "__main__":
    unittest.main()
