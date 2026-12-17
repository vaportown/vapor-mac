#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Check the offline comparison using the same file names as the Mac replay."""

from html.parser import HTMLParser
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "session-window-report.py"
CANARY = "unexpected-private-content"


def counts(total=75, finished=0, columns=8, visible=52, neighbors=42):
    active = total - finished
    row = {"open": active, "finished": finished, "columns": columns,
           "sameProjectNeighbor": min(neighbors, active), "withPeer": active if active > 1 else 0}
    if active == 1:
        row["sameProjectNeighbor"] = 0
    if total <= 160:
        row.update(visibleOpen=min(visible, active), visibleFinished=min(finished, max(0, visible - active)))
    return row


class Report(HTMLParser):
    def __init__(self, html):
        super().__init__()
        self.images, self.controls = {}, {}
        self.feed(html)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "img":
            self.images[attrs["src"]] = attrs
        elif tag == "input" and attrs["type"] == "radio":
            self.controls.setdefault(attrs["name"], {})[attrs["value"]] = "checked" in attrs


class WindowReportTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.data = self.folder / "comparison.json"
        self.index = self.folder / "index.html"

    def generate(self, data=None, success=True):
        if data is not None:
            self.data.write_text(data if isinstance(data, str) else json.dumps(data))
        result = subprocess.run([sys.executable, "-B", str(SCRIPT), str(self.folder)],
                                capture_output=True, timeout=5)
        self.assertEqual(result.stdout, b"")
        self.assertNotIn(CANARY.encode(), result.stderr)
        self.assertNotIn(str(self.folder).encode(), result.stderr)
        if not success:
            self.assertEqual(result.returncode, 2)
            self.assertNotIn(b"Traceback", result.stderr)
            return
        self.assertEqual(result.returncode, 0, result.stderr)
        html = self.index.read_text()
        self.assertNotIn(CANARY, html)
        self.assertNotIn(str(self.folder), html)
        self.assertNotIn("://", html)
        self.assertNotIn("<script", html)
        self.assertIn("default-src 'none'", html)
        return html

    def test_scale_history_and_follow_use_the_same_window_for_each_layout(self):
        cases = {f"sessions-{n}": counts(total=n) for n in (0, 1, 4, 12, 32, 75, 158, 2000)}
        cases["sessions-history"] = counts(finished=64, visible=20)
        cases["sessions-75-latest"] = counts(neighbors=12)
        cases["sessions-75-cards"] = counts(columns=3, visible=13)
        cases["sessions-75-narrow"] = counts(columns=2, visible=8)
        names = set(cases) | {f"follow-{order}-{phase}" for order in ("map", "latest")
                              for phase in ("question", "finished")}
        for key in names:
            (self.folder / (key + ".png")).touch()
        html = self.generate(cases)
        report = Report(html)
        self.assertEqual(set(report.images), {key + ".png" for key in names})
        self.assertEqual(report.images["sessions-75-narrow.png"]["width"], "390")
        for suffix in ("", "-latest", "-cards"):
            image = report.images["sessions-75" + suffix + ".png"]
            self.assertEqual((image["width"], image["height"]), ("1180", "780"))
            self.assertTrue(image["alt"])
        self.assertTrue(report.controls["size"]["75"])
        self.assertEqual(report.controls["layout-75"],
                         {"map": True, "latest": False, "cards": False, "narrow": False})
        self.assertEqual(report.controls["layout-question"], {"map": True, "latest": False})
        self.assertIn("Pair with Map", html)
        self.assertIn("11 open · 64 recent", html)
        self.assertIn("9 of 64", html)
        self.assertIn("13 of 75", html)
        self.assertIn("12 of 75", html)
        self.assertIn("2,000 open", html)
        self.assertEqual(html.count("Not measured"), 2)
        self.assertEqual(self.generate(dict(reversed(list(cases.items())))), html)

    def test_sample_ignores_stale_sweep_images_and_unrelated_input_files(self):
        for name in ("sessions-sample.png", "sessions-75.png", "follow-map-question.png", "sessions-sample-cards.png"):
            (self.folder / name).touch()
        (self.folder / "sample.json").write_text(CANARY)
        (self.folder / (CANARY + ".png")).touch()
        html = self.generate({"sessions-sample": counts(total=161)})
        report = Report(html)
        self.assertEqual(set(report.images), {"sessions-sample.png"})
        self.assertEqual(report.controls["size"], {"sample": True})
        self.assertEqual(html.count("Not measured"), 2)
        self.assertEqual(self.index.stat().st_mode & 0o777, 0o600)

    def test_missing_images_and_symlinks_show_a_placeholder_with_counts(self):
        target = self.folder / CANARY
        target.write_text(CANARY)
        (self.folder / "sessions-4.png").symlink_to(target)
        html = self.generate({"sessions-4": counts(total=4), "sessions-4-narrow": counts(total=4)})
        self.assertEqual(Report(html).images, {})
        self.assertEqual(html.count("Image unavailable"), 2)
        self.assertIn("4 of 4", html)

    def test_invalid_input_does_not_replace_a_previous_report_or_echo_text(self):
        self.index.write_text("prior report")
        for data in (
            None, "{", "[]", {}, {"sessions-4": dict(counts(4), title=CANARY)},
            {"sessions-4": dict(counts(4), columns=False)},
            {"sessions-4": dict(counts(4), visibleOpen=5)},
            {"sessions-4": dict(counts(4), sameProjectNeighbor=5)},
            {"sessions-4": dict(counts(4), columns='"><img src="https://' + CANARY + '">')},
            {"sessions-4": counts(4), "sessions-4-narrow": counts(4, finished=1)},
            {"sessions-4": counts(4), "sessions-sample": counts(4)},
            {"sessions-4/../../" + CANARY: counts(4)},
            {"sessions-4<script>" + CANARY: counts(4)},
            '{"sessions-4":{},"sessions-4":' + json.dumps(counts(4)) + '}',
        ):
            self.generate(data, success=False)
            self.assertEqual(self.index.read_text(), "prior report")

    def test_comparison_cannot_redirect_to_another_file(self):
        other = self.folder / "sample.json"
        other.write_text(json.dumps({"sessions-sample": counts()}))
        self.data.symlink_to(other)
        self.generate(success=False)
        self.assertFalse(self.index.exists())


if __name__ == "__main__":
    unittest.main()
