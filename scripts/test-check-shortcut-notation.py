#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Tests for check-shortcut-notation.py: the repository passes, and planted shortcuts fail."""

import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("check_shortcut_notation", ROOT / "scripts" / "check-shortcut-notation.py")
notation = importlib.util.module_from_spec(spec)
spec.loader.exec_module(notation)

VIEW = "Sources/VaporApp/Planted.swift"


def problems(path, text):
    return notation.scan({path: text})


class ShortcutNotationTests(unittest.TestCase):
    def test_the_repository_follows_the_convention(self):
        files = notation.repository_files()
        self.assertIn(notation.CATALOG, files)
        self.assertIn("vlint.journeys.json", files.keys())
        self.assertGreater(len(files), 150)
        self.assertEqual(notation.scan(files), [])

    def test_shift_before_command_is_refused_everywhere(self):
        for path in (VIEW, "Tests/VaporAppTests/Planted.swift", "README.md", "changes/planted.md",
                     "vlint.journeys.json", notation.CATALOG):
            found = problems(path, "// Dictate with ⇧⌘C.\n")
            self.assertEqual(len(found), 1, path)
            self.assertIn("⇧⌘ with Command first", found[0])

    def test_every_misordered_pair_is_refused(self):
        for run in ("⌥⌘", "⌃⌘", "⇧⌥", "⇧⌃", "⌥⌃", "⌃⌥⇧⌘", "⌘⌘"):
            self.assertEqual(len(problems("README.md", f"Press {run}K.")), 1, run)
        for run in ("⌘⇧", "⌘⌥", "⌘⌃", "⌃⌥", "⌥⇧", "⌘⌃⌥⇧"):
            self.assertEqual(problems("README.md", f"Press {run}K."), [], run)

    def test_spelled_out_shortcuts_put_command_first(self):
        for words in ("Shift-Command-C", "Option-Command-Left", "Shift+Cmd+R", "Ctrl-Cmd-F", "Shift-Option"):
            self.assertEqual(len(problems("README.md", f"Press {words}.")), 1, words)
        for words in ("Command-Shift-C", "Command-Option-Left", "Cmd+Shift+R", "Command-Return", "Control-Option-Space"):
            self.assertEqual(problems("README.md", f"Press {words}."), [], words)
        # A list of modifiers in prose is not a shortcut.
        self.assertEqual(problems("README.md", "It needs Shift, Option, or Command."), [])

    def test_a_symbol_in_a_view_is_refused(self):
        found = problems(VIEW, '    .help("Rename (⌘R)")\n')
        self.assertEqual(len(found), 1)
        self.assertIn("VaporShortcut", found[0])
        self.assertEqual(len(problems(VIEW, 'let caps = [".command", "⇧"]\n')), 1)
        self.assertEqual(len(problems("Sources/VaporIOS/Planted.swift", 'let title = "⌘↩"\n')), 1)

    def test_a_symbol_in_a_multiline_string_is_refused(self):
        self.assertEqual(len(problems(VIEW, 'let text = """\nPress ⌘K to filter.\n"""\n')), 1)

    def test_comments_tests_and_the_catalog_may_show_symbols(self):
        self.assertEqual(problems(VIEW, "// Takes ⌘V of files.\nlet a = 1 // ⌘↩ sends\n/* ⌘K\n   ⌘N */ let b = 2\n"), [])
        self.assertEqual(problems(VIEW, 'let url = "https://vapor.town" // ⌘O opens it\n'), [])
        self.assertEqual(problems("Tests/VaporMacCoreTests/Planted.swift", 'XCTAssertEqual(chord.symbols, "⌘⇧C")\n'), [])
        self.assertEqual(problems(notation.CATALOG, '(.command, .command, "⌘", "Command"),\n'), [])
        self.assertEqual(problems("README.md", "Press `⌘⇧V` from any app."), [])

    def test_a_comment_marker_inside_a_string_does_not_hide_what_follows(self):
        self.assertEqual(len(problems(VIEW, 'let a = "//"; let b = "⌘K"\n')), 1)
        self.assertEqual(len(problems(VIEW, 'let a = "say \\"hi\\" // not a comment ⌘K"\n')), 1)


if __name__ == "__main__":
    unittest.main()
