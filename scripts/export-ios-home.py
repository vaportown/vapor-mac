# Copyright 2027 XTE Industries LLC
# SPDX-License-Identifier: MIT
"""Export Home's presentation rules for iOS 17.0 and later.

Use a clean Vapor checkout with the locked Blood packages already fetched.
Run python3 -IB scripts/export-ios-home.py ../vapor, then review the Swift diff.
The app and TestFlight builds use only the checked-in result.
"""
import argparse
import ctypes as c
from pathlib import Path
import os
import subprocess
import tempfile


HERE = Path(__file__).resolve().parents[1]
OUTPUT = HERE / "Sources/VaporIOS/IOSHomeStyle.swift"
TREE = "ab2c19dd878146c2e612db0f214b5a6b6b6f2c09"


def export(policy):
    style = policy.vapor_style_v1
    style.argtypes = (c.c_uint32, c.c_uint16, c.c_uint8, c.POINTER(c.c_uint16), c.c_size_t)
    style.restype = c.c_uint8
    panes = policy.vapor_panes_v1
    panes.argtypes = (c.c_uint8,)
    panes.restype = c.c_uint32
    row = policy.vapor_row_v1
    row.argtypes = (c.c_uint8, c.c_uint8, c.c_uint8)
    row.restype = c.c_uint8

    sections = policy.vapor_sections_v1
    sections.argtypes = (c.c_uint8, c.POINTER(c.c_uint8), c.c_size_t, c.POINTER(c.c_uint32), c.c_size_t)
    sections.restype = c.c_uint8

    # Pass the six live codes in each of the seven filter positions.
    # Also replay a varied list so a position or duplicate cannot change the decision.
    visibility = []
    for choice in range(7):
        for source in (list(range(1, 7)), [5, 3, 1, 4, 3, 2, 6, 6, 1, 3]):
            keep = (c.c_uint8 * len(source))(*source)
            counts = (c.c_uint32 * 7)()
            if sections(choice, keep, len(keep), counts, len(counts)) != 1:
                raise ValueError("Review the session filter domain.")
            if list(counts) != [len(source), *(source.count(i) for i in range(1, 7))]:
                raise ValueError("Review the session filter counts.")
            if list(keep) != [int(choice == 0 or choice == group) for group in source]:
                raise ValueError("Review the session filter decisions.")
            if len(source) == 6:
                visibility.append(list(keep))

    # Preserve the entire domain, including section transitions that
    # iOS rarely encounters. Deduplicate equal patterns only after running
    # all 672 cases. Never invent flags the view cannot render.
    patterns, indexes = [], []
    for before in range(7):
        slots = []
        for current in range(1, 7):
            cues = tuple(row(before, current, facts) for facts in range(16))
            if any(mask not in range(16) for mask in cues):
                raise ValueError("Review the session row flags.")
            if cues not in patterns:
                patterns.append(cues)
            slots.append(patterns.index(cues))
        indexes.append(slots)
    if any(row(*args) != 255 for args in ((7, 1, 0), (0, 0, 0), (0, 7, 0), (0, 1, 16))):
        raise ValueError("Review the session row domain.")

    def table(rows):
        return "\n".join("        [" + ", ".join(map(str, group)) + "]," for group in rows)

    def measure(width, compact=True):
        # The system applies Dynamic Type and Bold Text to the base roles.
        values = (c.c_uint16 * 10)()
        if style(width, 100, compact, values, len(values)) != 1:
            raise ValueError("The Home type and spacing contract changed.")
        return tuple(values)

    roles = measure(0)
    roomy = measure(0, False)
    if not all(roles[:6] + roles[7:] + roomy[:6] + roomy[7:]) or roles[5] >= roomy[5]:
        raise ValueError("Review missing text roles or inverted spacing.")
    if roles[:5] != roomy[:5] or roles[9] != roomy[9]:
        raise ValueError("Review the effect of density on reading and expanded prompts.")
    # Row height (slot 7) follows Dynamic Type and the native touch minimum.
    # Slot 8 sets only the floor for the text editor in each density.
    if not 44 <= roles[8] <= roomy[8] <= roles[9]:
        raise ValueError("Review prompt heights against the minimum touch size.")
    steps = []
    previous = 0
    for width in range(4097):
        dense, relaxed = measure(width), measure(width, False)
        sidebar = dense[6]
        if dense[:6] + dense[7:] != roles[:6] + roles[7:] or relaxed[:6] + relaxed[7:] != roomy[:6] + roomy[7:]:
            raise ValueError("Review the effect of width on type, spacing and editing.")
        if sidebar != relaxed[6]:
            raise ValueError("Review the effect of density on the sidebar.")
        if previous != sidebar:
            if sidebar <= 0 or sidebar >= width:
                raise ValueError("Review the sidebar widths.")
            steps.append((width, sidebar))
            previous = sidebar

    def reader(wide):
        # The second byte selects the reading layout. Its low bits name
        # the list, the reader, and the control for returning to the list.
        modes = panes(wide)
        reading = (modes >> 8) & 7
        if modes >> 24 != 1 or reading not in (3, 6):
            raise ValueError("Review the list and reader transitions.")
        return ".besideList" if reading & 1 else ".replaceList"

    if not steps or reader(True) != ".besideList" or reader(False) != ".replaceList":
        raise ValueError("Review the compact and regular layouts.")
    sizes = "\n".join(
        f"    static let {key}: CGFloat = {value}"
        for key, value in zip(("title", "reading", "label", "detail", "code"), roles[:5])
    )
    widths = "\n".join(
        f"        if width >= {start} {{ return {points} }}"
        for start, points in reversed(steps)
    )
    return f"""// Copyright 2027 XTE Industries LLC
// SPDX-License-Identifier: MIT

// Generated by scripts/export-ios-home.py from Vapor's Blood policy.
// spec[impl ui.app.shared-contracts]
import CoreGraphics

enum IOSHomeStyle {{
{sizes}
    static let compactGap: CGFloat = {roles[5]}
    static let relaxedGap: CGFloat = {roomy[5]}
    static let promptLine: CGFloat = {roles[8]}
    static let relaxedPromptLine: CGFloat = {roomy[8]}
    static let expandedPrompt: CGFloat = {roles[9]}

    static func sidebar(width: CGFloat) -> CGFloat? {{
{widths}
        return nil
    }}

    /// Section codes and row flags from vapor_row_v1. A paused list
    /// has no live section and cannot inherit a previous alert.
    enum Section: Int {{ case needsYou = 1, working, idle, done, landing, closed }}

    /// Keep existing order. Match each live group using the same six
    /// codes as the desktop. A paused feed has no current status.
    private static let visibility: [[UInt8]] = [
{table(visibility)}
    ]

    static func includes(_ section: Section, filter: Section?) -> Bool {{
        visibility[filter?.rawValue ?? 0][section.rawValue - 1] == 1
    }}

    struct Row {{
        fileprivate let mask: UInt8
        var beginsGroup: Bool {{ mask & 1 != 0 }}
        var emphasized: Bool {{ mask & 2 != 0 }}
        var secondLine: Bool {{ mask & 4 != 0 }}
        var thirdLine: Bool {{ mask & 8 != 0 }}
    }}

    private static let groups: [[Int]] = [
{table(indexes)}
    ]
    private static let patterns: [[UInt8]] = [
{table(patterns)}
    ]

    static func row(before: Section?, section: Section, searching: Bool, context: Bool,
                    excerpt: Bool, relaxed: Bool) -> Row {{
        let group = groups[before?.rawValue ?? 0][section.rawValue - 1]
        let line = (searching ? 1 : 0) + (context ? 2 : 0)
        let facts = line + (excerpt ? 4 : 0) + (relaxed ? 8 : 0)
        return Row(mask: patterns[group][facts])
    }}

    enum Reader {{ case besideList, replaceList }}

    static func reader(wide: Bool) -> Reader {{
        wide ? {reader(True)} : {reader(False)}
    }}
}}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("desktop", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    base = args.desktop.resolve()
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=base, text=True).strip()
    tree = subprocess.check_output(["git", "rev-parse", head + ":blood"], cwd=base, text=True).strip()
    if tree != TREE:
        raise SystemExit("Review the change in the desktop Blood tree before updating TREE.")
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        # Export committed inputs only, even when the caller has local changes.
        snapshot = subprocess.check_output(["git", "archive", head, "blood"], cwd=base)
        subprocess.run(["tar", "-xf", "-"], input=snapshot, cwd=root, check=True)
        library = root / "libhome.dylib"
        subprocess.run([
            "blood", "--frozen", "build", "vaporpolicy", "--release", "--emit", "cdylib",
            "--rt-prefix", "vaporpolicy_rt", "-o", library,
        ], cwd=root / "blood", env={**os.environ, "BLOOD_OFFLINE": "1", "BLOOD_TOOLCHAIN_AUTO": "0"}, check=True)
        swift = export(c.CDLL(str(library)))
    if args.check:
        if OUTPUT.read_text() != swift:
            raise SystemExit("Regenerate IOSHomeStyle.swift from the matching desktop checkout.")
    else:
        OUTPUT.write_text(swift)


if __name__ == "__main__":
    main()
