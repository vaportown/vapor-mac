#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Keyboard shortcuts are written one way, and in Swift from one place.

The order is Command, Control, Option, Shift, then the key: ⌘⇧C, never ⇧⌘C, and
Command-Shift-C, never Shift-Command-C. It holds in every file read here: Swift sources and
tests, README.md, AGENTS.md, vlint.journeys.json, and the change notes.

In Swift under Sources, a modifier symbol (⌘ ⌃ ⌥ ⇧) may appear outside a comment only in
Sources/VaporMacCore/KeyChord.swift. That file holds `KeyChord`, which writes a shortcut's
symbols, keycaps, and spoken name in the order above, and `VaporShortcut`, the list of the
app's shortcuts. A view names one from the list (`VaporShortcut.dictate.symbols`,
`VaporKeycapGroup(VaporShortcut.dictate)`) instead of typing the symbols again, so a shortcut
reads the same on a keycap, in a tooltip, and in a menu.

What it cannot see: a shortcut spelled with words the lists below do not hold, and whether
the key a label names is the key the app listens for.
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CATALOG = "Sources/VaporMacCore/KeyChord.swift"
SYMBOLS = "⌘⌃⌥⇧"
# One name per modifier, in the order they are written.
NAMES = (("Command", "Cmd"), ("Control", "Ctrl"), ("Option", "Opt", "Alt"), ("Shift",))
TEXT_FILES = ("README.md", "AGENTS.md", "vlint.journeys.json")
TEXT_FOLDERS = ("changes",)
SWIFT_FOLDERS = ("Sources", "Tests")

SYMBOL_RUN = re.compile(f"[{SYMBOLS}]{{2,}}")
ANY_NAME = "|".join(name for group in NAMES for name in group)
NAME_RUN = re.compile(rf"\b(?:{ANY_NAME})(?:[-+](?:{ANY_NAME}))+\b")


def rank(name):
    for position, group in enumerate(NAMES):
        if name in group:
            return position
    raise ValueError(name)


def ordered(ranks):
    return all(a < b for a, b in zip(ranks, ranks[1:]))


def order_problems(line):
    """Modifier runs in `line` that are out of order, as written."""
    found = [run.group() for run in SYMBOL_RUN.finditer(line)
             if not ordered([SYMBOLS.index(c) for c in run.group()])]
    found += [run.group() for run in NAME_RUN.finditer(line)
              if not ordered([rank(name) for name in re.split(r"[-+]", run.group())])]
    return found


def code_of(line, in_block):
    """`line` without its comments, and whether a block comment is still open after it."""
    code = []
    index = 0
    in_string = False
    while index < len(line):
        pair = line[index:index + 2]
        if in_block:
            if pair == "*/":
                in_block = False
                index += 2
            else:
                index += 1
            continue
        if in_string:
            code.append(line[index])
            if line[index] == "\\":
                code.append(line[index + 1:index + 2])
                index += 2
                continue
            if line[index] == '"':
                in_string = False
            index += 1
            continue
        if pair == "//":
            break
        if pair == "/*":
            in_block = True
            index += 2
            continue
        if line[index] == '"':
            in_string = True
        code.append(line[index])
        index += 1
    return "".join(code), in_block


def scan(files):
    """Problems in `files`, a map from repository path to text."""
    problems = []
    for path in sorted(files):
        swift = path.endswith(".swift")
        in_block = False
        for number, line in enumerate(files[path].splitlines(), 1):
            for run in order_problems(line):
                problems.append(f"{path}:{number}: write {run} with Command first, then Control, Option, Shift")
            if not swift:
                continue
            code, in_block = code_of(line, in_block)
            if path.startswith("Sources/") and path != CATALOG and any(c in code for c in SYMBOLS):
                problems.append(f"{path}:{number}: name the shortcut from VaporShortcut in {CATALOG} instead of typing its symbols")
    return problems


def repository_files():
    files = {}
    for name in TEXT_FILES:
        path = ROOT / name
        if path.is_file():
            files[name] = path.read_text(encoding="utf-8")
    for folder in TEXT_FOLDERS:
        for path in sorted((ROOT / folder).glob("*.md")):
            files[str(path.relative_to(ROOT))] = path.read_text(encoding="utf-8")
    for folder in SWIFT_FOLDERS:
        for path in sorted((ROOT / folder).rglob("*.swift")):
            files[str(path.relative_to(ROOT))] = path.read_text(encoding="utf-8")
    return files


def main():
    problems = scan(repository_files())
    if problems:
        print("check-shortcut-notation FAILED:", file=sys.stderr)
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        return 1
    print("check-shortcut-notation OK (Command first; symbols only in KeyChord.swift).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
