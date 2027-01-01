#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Set the next iOS version and move changes/*.md into CHANGELOG.md.

Run on a branch from current main: scripts/cut-release.py [patch|minor|major|X.Y.Z]
--version-only BASE exits 0 when BASE...HEAD changes nothing else.
"""
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
MODELS = "Sources/VaporMacCore/Models.swift"
IOS = "ios/project.yml"
VERSION_LINE = re.compile(
    r'[+-]\s*(public static let (current|buildNumber) = |(MARKETING_VERSION|CURRENT_PROJECT_VERSION): )"[0-9.]+"'
)


def version_only(diff_lines, names):
    """A release commit edits four version lines, the changelog, and its notes."""
    if not {MODELS, IOS, "CHANGELOG.md"} <= set(names):
        return False
    if any(n not in (MODELS, IOS, "CHANGELOG.md") and not re.fullmatch(r"changes/[^/]+\.md", n) for n in names):
        return False
    edits = [line for line in diff_lines if line[:1] in "+-" and line[:3] not in ("+++", "---")]
    return bool(edits) and all(VERSION_LINE.fullmatch(line) for line in edits)


def next_version(current, step):
    if re.fullmatch(r"\d+\.\d+\.\d+", step):
        if tuple(map(int, step.split("."))) <= tuple(map(int, current.split("."))):
            raise SystemExit(f"{step} is not newer than {current}")
        return step
    major, minor, patch = map(int, current.split("."))
    steps = {"patch": (major, minor, patch + 1), "minor": (major, minor + 1, 0), "major": (major + 1, 0, 0)}
    if step not in steps:
        raise SystemExit(__doc__)
    return ".".join(map(str, steps[step]))


def cut(root, step):
    models, ios, changelog = root / MODELS, root / IOS, root / "CHANGELOG.md"
    source = models.read_text()
    current = re.search(r'static let current = "([^"]+)"', source)[1]
    build = int(re.search(r'static let buildNumber = "([^"]+)"', source)[1]) + 1
    version = next_version(current, step)
    notes = [p for p in sorted((root / "changes").glob("*.md")) if p.name != "README.md"]
    body = "\n".join(p.read_text().strip() for p in notes)
    if not body:
        raise SystemExit("No notes in changes/. Add one before cutting a release.")
    history = changelog.read_text()
    first = history.index("\n## ") + 1
    changelog.write_text(f"{history[:first]}## {version}\n\n{body}\n\n{history[first:]}")
    source = re.sub(r'(static let current = )"[^"]+"', rf'\g<1>"{version}"', source)
    models.write_text(re.sub(r'(static let buildNumber = )"[^"]+"', rf'\g<1>"{build}"', source))
    project = re.sub(r'(MARKETING_VERSION: )"[^"]+"', rf'\g<1>"{version}"', ios.read_text())
    ios.write_text(re.sub(r'(CURRENT_PROJECT_VERSION: )"[^"]+"', rf'\g<1>"{build}"', project))
    for note in notes:
        note.unlink()
    return version, build


def main(args):
    if len(args) == 2 and args[0] == "--version-only":
        def git(*a):
            return subprocess.check_output(["git", "diff", "--no-renames", *a], cwd=ROOT, text=True).splitlines()
        span = f"{args[1]}...HEAD"
        return 0 if version_only(git("-U0", span, "--", MODELS, IOS), git("--name-only", span)) else 1
    if len(args) > 1:
        raise SystemExit(__doc__)
    version, build = cut(ROOT, args[0] if args else "patch")
    print(f"Vapor for iOS {version} ({build}). After review and merge, tag the merged commit ios-v{version} for TestFlight.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
