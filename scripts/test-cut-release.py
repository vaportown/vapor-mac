#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

import importlib.util
from pathlib import Path
import shutil
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("cut_release", ROOT / "scripts/cut-release.py")
cut_release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cut_release)
FILES = [cut_release.MODELS, cut_release.IOS, "CHANGELOG.md"]


class CutReleaseTests(unittest.TestCase):
    def test_cut_updates_every_version_and_consumes_notes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in FILES:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy(ROOT / name, root / name)
            (root / "changes").mkdir()
            (root / "changes/README.md").write_text("guide")
            with self.assertRaises(SystemExit):
                cut_release.cut(root, "patch")
            (root / "changes/a.md").write_text("- First.\n")
            (root / "changes/b.md").write_text("- Second.\n")
            version, build = cut_release.cut(root, "minor")
            self.assertIn(f"\n## {version}\n\n- First.\n- Second.\n\n## ", (root / "CHANGELOG.md").read_text())
            for name in FILES[:2]:
                self.assertIn(f'"{version}"', (root / name).read_text())
                self.assertIn(f'"{build}"', (root / name).read_text())
            self.assertEqual([p.name for p in (root / "changes").iterdir()], ["README.md"])

    def test_versions_must_increase(self):
        self.assertEqual(cut_release.next_version("0.11.9", "patch"), "0.11.10")
        with self.assertRaises(SystemExit):
            cut_release.next_version("0.11.10", "0.11.9")

    def test_only_a_pure_version_change_skips_the_mac_build(self):
        edits = ["--- a/x", "+++ b/x", "@@ -5 +5 @@", '-    public static let current = "0.1.0"', '+    public static let current = "0.1.1"']
        self.assertTrue(cut_release.version_only(edits, FILES + ["changes/a.md"]))
        self.assertFalse(cut_release.version_only(edits, FILES + ["Sources/VaporApp/PoolStore.swift"]))
        self.assertFalse(cut_release.version_only(edits + ["+    print(1)"], FILES))
        self.assertFalse(cut_release.version_only(edits + ['+    public static let current = "1"; let x = "2"'], FILES))
        self.assertFalse(cut_release.version_only([], FILES))


if __name__ == "__main__":
    unittest.main()
