#!/usr/bin/env python3
# Copyright 2027 XTE Industries LLC
# SPDX-License-Identifier: MIT
"""Offline release boundaries for iOS, the desktop and existing installations."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from xml.etree import ElementTree as XML


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
NOTICE = ROOT / "Resources/DesktopSwitch/appcast.xml"
NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
GUIDE = "https://vapor.town/docs/mac-app#switch"


class DistributionTests(unittest.TestCase):
    def test_no_workflow_distributes_the_companion(self):
        for name in ("release.yml", "release-cache.yml"):
            self.assertFalse((WORKFLOWS / name).exists())
        for workflow in WORKFLOWS.iterdir():
            if workflow.suffix not in (".yaml", ".yml"):
                continue
            source = workflow.read_text()
            with self.subTest(workflow=workflow.name):
                self.assertNotIn("macos-swiftpm-release.yml", source)
                self.assertNotRegex(source, r"(?m)^\s*tags:\s*.*(?:ios-)?v\*")
                if "scripts/release-bundle-app.sh" in source:
                    self.assertEqual(workflow.name, "ci.yml")
                    self.assertNotIn("contents: write", source)
        signing = (WORKFLOWS / "sign-vapor-desktop.yml").read_text()
        self.assertIn("repository: vaportown/vapor\n          ref: $" + "{{ env.DESKTOP_SOURCE }}", signing)
        for source in [signing, (WORKFLOWS / "ios-testflight.yml").read_text()]:
            self.assertIn("github.ref == 'refs/heads/main'", source)
            self.assertNotIn("push:", source)
            self.assertIn("workflow_dispatch:", source)

    def test_only_ios_tags_on_main_can_upload(self):
        source = (WORKFLOWS / "ios-testflight.yml").read_text()
        self.assertIn('git merge-base --is-ancestor "refs/tags/$TAG" "$GITHUB_SHA"', source)
        self.assertIn('[[ "ios-v$marketing" == "$TAG" ]]', source)
        gate = re.search(r'(?m)^ +(\[\[ "\$TAG" =~ .*? \]\]) \|\|', source)[1]
        for tag in ("ios-v0.14.122", "v0.14.122", "ios-v1", "ios-v1.2.3-rc",
                    "desktop-v0.8.28-2", "ios-v1.2.3^", "main", "ios-v1x2x3"):
            with self.subTest(tag=tag):
                result = subprocess.run(["bash", "-c", gate], env=dict(os.environ, TAG=tag))
                self.assertEqual(result.returncode, 0 if tag == "ios-v0.14.122" else 1)

    def test_macos_builds_use_the_fixture_scheme_and_temporary_output(self):
        analysis = (WORKFLOWS / "code-security.yml").read_text()
        self.assertEqual(analysis.count("-scheme VaporCompanionFixture "), 2)
        self.assertNotIn("-scheme Vapor ", analysis)
        steps = (WORKFLOWS / "ci.yml").read_text().split("\n      - name: ")
        package, = (step for step in steps if "bash scripts/release-bundle-app.sh" in step)
        self.assertIn('TMPDIR: ${{ runner.temp }}', package)
        self.assertIn('--binary "$products/VaporCompanionFixture"', package)
        self.assertIn('--out "$RUNNER_TEMP/packaging/Vapor.app"', package)

    def test_fixture_has_no_update_or_url_handler(self):
        package = (ROOT / "Package.swift").read_text()
        self.assertNotIn('.executable(name: "Vapor",', package)
        self.assertIn('.executable(name: "VaporCompanionFixture",', package)
        app = ROOT / "Sources/VaporApp"
        delegate = (app / "AppDelegate.swift").read_text()
        for forbidden in ("SPUStandardUpdaterController", "TelemetryController.shared.configure",
                          "SparkleReceipt.consume", "menuCheckForUpdates"):
            self.assertNotIn(forbidden, delegate)
        self.assertNotIn("menuCheckForUpdates", (app / "MainWindow/MainWindowController.swift").read_text())
        self.assertIn("canCheckForUpdates: { false }", delegate)
        bundle = (ROOT / "scripts/bundle-app.sh").read_text()
        for forbidden in ("<key>SUFeedURL", "<key>CFBundleURLTypes", "<key>VaporOfficialBuild", "--timestamp"):
            self.assertNotIn(forbidden, bundle)
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "Vapor.app"
            for flags, values in [
                ([], {}),
                (["--out", str(output)], {"VAPOR_OFFICIAL_BUILD": "1"}),
                (["--out", str(output)], {"APPLE_DEVELOPER_ID": "Example"}),
            ]:
                with self.subTest(flags=flags, values=values):
                    result = subprocess.run(["bash", str(ROOT / "scripts/bundle-app.sh"), *flags],
                                            capture_output=True, text=True, timeout=10,
                                            env={**os.environ, **values})
                    self.assertEqual(result.returncode, 2)
                    self.assertIn("Only ad hoc test fixtures", result.stderr)
                    self.assertFalse(output.exists())

    def test_existing_installations_receive_only_a_link(self):
        # Require a review to add an enclosure, delta or a release notes URL.
        rss = XML.parse(NOTICE).getroot()
        channel, = rss
        title, item = channel
        self.assertEqual([rss.tag, channel.tag, title.tag, item.tag], ["rss", "channel", "title", "item"])
        fields = ["title", NS + "version", NS + "shortVersionString", NS + "minimumSystemVersion",
                  NS + "hardwareRequirements", "link", "description"]
        self.assertEqual([node.tag for node in item], fields)
        self.assertTrue(all(not node.attrib for node in channel.iter()))
        self.assertTrue(all(not len(node) and node.text for node in [title, *item]))
        self.assertEqual(item.findtext(NS + "version"), "165")
        self.assertEqual(item.findtext(NS + "minimumSystemVersion"), "15.0")
        self.assertEqual(item.findtext(NS + "hardwareRequirements"), "arm64")
        self.assertEqual(item.findtext("link"), GUIDE)
        self.assertIn("Apple silicon", item.findtext("description"))
        self.assertIn("macOS 15", item.findtext("description"))
        self.assertIn("Cloud Relay or Nearby sessions", item.findtext("description"))
        self.assertIn("keep your current app and service", item.findtext("description"))
        self.assertIn("Rex for remote access", item.findtext("description"))
        self.assertNotIn("<", item.findtext("description"))


if __name__ == "__main__":
    unittest.main()
