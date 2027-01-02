# Copyright 2027 XTE Industries LLC
# SPDX-License-Identifier: MIT
"""Exercise the projection boundaries without compiling Blood on every host."""
from pathlib import Path
import runpy
from types import SimpleNamespace
import unittest

export = runpy.run_path(str(Path(__file__).with_name("export-ios-home.py")))["export"]


class HomeExportTests(unittest.TestCase):
    def project(self, *, change=None, reading=(6, 3), version=1, cue=None, decision=None):
        # Use different breakpoints from the shipped layout to catch
        # accidental hard-coding. CI also checks the real pinned library.
        seen = set()

        def style(width, zoom, compact, values, count):
            self.assertEqual((zoom, count), (100, 10))
            seen.add((width, bool(compact)))
            sidebar = 0 if width < 800 else 300 if width < 950 else 351
            values[:] = (23, 16, 14, 12, 13, 4 if compact else 10, sidebar,
                         32 if compact else 40, 47 if compact else 56, 160)
            if change:
                change(width, compact, values)
            return 1

        def panes(wide):
            return (version << 24) | ((0xa0 | reading[wide]) << 8)

        inputs = set()

        def row(previous, section, flags):
            if cue:
                return cue(previous, section, flags)
            if previous > 6 or not 1 <= section <= 6 or flags > 15:
                return 255
            inputs.add((previous, section, flags))
            return (section + flags + previous) % 16

        batches = []

        def sections(choice, rows, length, counts, size):
            self.assertEqual((len(rows), len(counts), size), (length, 7, 7))
            source = list(rows)
            batches.append((choice, source))
            counts[:] = [length, *(source.count(code) for code in range(1, 7))]
            rows[:] = [int(choice == 0 or code == choice) for code in source]
            return 1 if decision is None else decision(rows, counts)

        result = export(SimpleNamespace(vapor_style_v1=style, vapor_panes_v1=panes, vapor_row_v1=row,
                                        vapor_sections_v1=sections))
        self.assertEqual([choice for choice, _ in batches], [i // 2 for i in range(14)])
        self.assertEqual([batch for _, batch in batches[::2]], [list(range(1, 7))] * 7)
        self.assertTrue(all(len(set(group)) < len(group) for _, group in batches[1::2]))
        if not cue:
            self.assertEqual(inputs, {(a, b, f) for a in range(7) for b in range(1, 7) for f in range(16)})
        self.assertEqual(seen, {(w, compact) for w in range(4097) for compact in (True, False)})
        return result

    def test_projects_both_densities_and_largest_breakpoint_first(self):
        text = self.project()
        self.assertLess(text.index("width >= 950 { return 351 }"), text.index("width >= 800 { return 300 }"))
        self.assertIn("promptLine: CGFloat = 47", text)
        self.assertIn("relaxedPromptLine: CGFloat = 56", text)
        self.assertIn("wide ? .besideList : .replaceList", text)

    def test_refuses_style_changes_the_swift_projection_cannot_represent(self):
        # Invalid type and spacing, an undersized field, width-dependent
        # spacing, a single-density sidebar change, and an overfull sidebar.
        for slot, width, compact, value in [
            (0, None, True, 0), (1, None, False, 17), (5, None, False, 3),
            (8, None, True, 43), (8, None, False, 200),
            (5, 4096, True, 9), (6, 900, False, 299), (6, 801, None, 801),
        ]:
            def mutate(w, dense, values):
                if (width is None or w == width) and (compact is None or dense == compact):
                    values[slot] = value

            with self.subTest(slot=slot, width=width, compact=compact, value=value):
                with self.assertRaises(ValueError):
                    self.project(change=mutate)

    def test_rebuilds_each_session_row_from_the_shared_flags(self):
        import ast
        source = self.project()

        def matrix(name):
            data = source.split(f"static let {name}: ", 1)[1].split(" = ", 1)[1].split("\n    ]", 1)[0]
            return ast.literal_eval(data + "]")

        groups, patterns = matrix("groups"), matrix("patterns")
        self.assertEqual(len(groups), 7)
        self.assertEqual(len(patterns), 12)
        for before, slots in enumerate(groups):
            self.assertEqual(len(slots), 6)
            for current, group in enumerate(slots, start=1):
                expected = [(before + current + flags) % 16 for flags in range(16)]
                self.assertEqual(patterns[group], expected)

    def test_rejects_changed_filter_decisions_counts_and_failures(self):
        for cause in ("refused", "count", "mask", "repeat"):
            def mutate(rows, counts):
                if cause == "count":
                    counts[0] += 1
                if cause == "mask" or (cause == "repeat" and len(rows) > 6):
                    rows[0] ^= 1
                return int(cause != "refused")

            with self.subTest(cause=cause), self.assertRaisesRegex(ValueError, "session filter"):
                self.project(decision=mutate)

    def test_refuses_new_sections_and_unknown_row_cues(self):
        for result in (16, 128, 255, 0):
            with self.subTest(result=result), self.assertRaisesRegex(ValueError, "row"):
                self.project(cue=lambda *_: result)

    def test_refuses_missing_back_navigation_and_reversed_layouts(self):
        for narrow, wide, version in [(2, 3, 1), (6, 6, 1), (3, 6, 1), (6, 3, 2)]:
            with self.subTest(narrow=narrow, wide=wide, version=version):
                with self.assertRaises(ValueError):
                    self.project(reading=(narrow, wide), version=version)


if __name__ == "__main__":
    unittest.main()
