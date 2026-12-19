# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Compare first movement against a stationary window on a CI Mac."""

from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


def report(text):
    # Keep only counts of code paths on the test process's main thread.
    graph = text.partition("Call graph:")[2]
    tree = re.findall(r"(?ms)^ +(\d+) Thread_([^\n]*)\n(.*?)(?=^ +\d+ Thread_|^Total number|\Z)", graph)
    main = [stack for _, header, stack in tree if "main-thread" in header or "Main Thread" in header]
    if not main:
        return
    nodes = []
    for line in main[0].splitlines():
        m = re.match(r"^([ +:!|]+\s)(\d+) (.+?) +\(in ([-\w.]+)\)", line)
        if not m:
            continue
        level = len(m[1])
        while nodes and level <= nodes[-1][0]:
            nodes.pop()
        frames = [v[1] for v in nodes]
        nodes.append((level, m[3]))
        yield level, int(m[2]), m[3], m[4], frames


def summarize(text):
    inside, all_frames = Counter(), Counter()
    seen = 0
    for _, n, symbol, library, frames in report(text):
        if "deliverAppEvents" in symbol and not any("deliverAppEvents" in f for f in frames):
            seen += n
        if symbol in frames:
            continue
        # Only static function names leave this process. Exclude image paths,
        # string constants, addresses, argument values, and complete stacks.
        if library not in {"VaporAppTests", "VaporMacCore", "AppKit", "Foundation", "CoreFoundation", "QuartzCore",
                           "SwiftUI", "SwiftUICore", "AttributeGraph", "CoreGraphics", "CoreText", "CoreUI", "UIKitCore",
                           "HIToolbox", "HIServices", "SkyLight", "CoreServices", "CoreAutoLayout", "ApplicationServices",
                           "TextInputUIMacHelper", "TextInputUI", "InputMethodKit", "libswiftCore.dylib", "libdispatch.dylib",
                           "libsystem_kernel.dylib", "libsystem_pthread.dylib", "libxpc.dylib", "libobjc.A.dylib"}:
            continue
        name = symbol.split("(")[0].split(" +")[0]
        if not re.fullmatch(r"[-+\w .:\[\]_$]+", name) or len(name) > 115:
            continue
        if name.startswith(("closure ", "partial apply", "specialized ", "thunk ", "implicit closure")):
            continue
        all_frames[name] += n
        if any("deliverAppEvents" in s for s in frames):
            inside[name] += n
    print("Test process main thread, inclusive stack samples", seen)
    print("Event delivery", inside.most_common(34))
    print("Complete run", all_frames.most_common(18))


def compare(kind, bundle, *, profile):
    with tempfile.TemporaryDirectory() as home:
        root = Path(home)
        sample = root / "profile.txt"
        output = root / "startup.json"
        env = dict(os.environ, VAPOR_SCROLL_STARTUP=kind, VAPOR_SCROLL_RECEIPT=str(output))
        test = "VaporAppTests.DisplayScrollTests/testVisibleSessionListAtDisplayRate"
        xctest = subprocess.check_output(["xcrun", "--find", "xctest"], text=True).strip()
        with subprocess.Popen([xctest, "-XCTest", test, bundle], env=env, stderr=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL) as child:
            until = time.monotonic() + 25
            while not (root / "startup.json.ready").exists() and time.monotonic() < until and child.poll() is None:
                time.sleep(0.015)
            if profile and (root / "startup.json.ready").exists() and child.poll() is None:
                status = subprocess.run(["/usr/bin/sample", str(child.pid), "1", "1", "-file", str(sample)],
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=40)
                print("CI test process sample result", status.returncode)
            rc = child.wait(timeout=35)
            print("First interval control", kind, "profile", profile, "test exit", rc)
            if rc:
                raise SystemExit("The separate window control did not complete.")
        if output.is_file():
            doc = json.loads(output.read_text())
            if doc.get("eligible") and doc.get("visibleThroughout"):
                cpu, elapsed = doc["mainThreadMs"], doc["measuredIntervalsMs"]
                print("Distance", round(doc["distance"]), "Number of intervals", len(cpu))
                i = max(range(min(32, len(cpu))), key=cpu.__getitem__)
                print("Peak index, CPU ms, interval ms, earlier elapsed ms, max gap ms", i,
                      *(round(v, 3) for v in [cpu[i], elapsed[i], sum(elapsed[:i]), max(elapsed[:32])]))
        if sample.is_file():
            summarize(sample.read_text(errors="replace"))


if __name__ == "__main__":
    if os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("RUNNER_OS") == "macOS":
        for pair in (("moving", "stationary"), ("stationary", "moving")):
            for first in pair:
                compare(first, sys.argv[1], profile=False)
        for first in ("moving", "stationary"):
            compare(first, sys.argv[1], profile=True)
