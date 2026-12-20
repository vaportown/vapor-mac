#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Summarize one or more scroll-performance.json files from the same display rate."""

import argparse
import json
import math
from pathlib import Path
from statistics import median


def require(ok, field):
    if not ok:
        raise ValueError(f"Invalid scroll measurement for {field}")


def timings(sample, count, key="measuredIntervalsMs"):
    result = []
    for name in (key, "mainThreadMs"):
        values = sample.get(name)
        require(isinstance(values, list) and len(values) == count and all(
            type(t) in (int, float) and math.isfinite(t) and t >= 0 and (t > 0 or name == "mainThreadMs")
            for t in values), name)
        result.append(values)
    return list(zip(*result))


def check_sweep(view, count):
    # Earlier artifacts contain positions alone. A stationary menu can
    # receive every callback without having exercised any scroll work.
    for field, length in (("positions", count + 1), ("documentHeights", count + 1), ("afterInput", count)):
        if field != "positions" and field not in view:
            continue
        values = view.get(field)
        require(isinstance(values, list) and len(values) == length and
                all(type(x) in (float, int) and math.isfinite(x) for x in values), field)
    positions = view["positions"]
    distance = sum(abs(a - b) for a, b in zip(positions, positions[1:]))
    total = view.get("scrollPointsTraversed")
    require(max(positions) > max(positions[0], positions[-1]) and
            type(total) in (float, int) and math.isclose(distance, total, abs_tol=.001), "menu sweep")


def passes(sample, hz):
    require(isinstance(sample, dict) and sample.get("eligible") is True and
            sample.get("visibleThroughout") is True, "visible display")
    require(sample.get("requestedHz") == hz and type(sample.get("maximumDisplayHz")) is int and
            min(sample["maximumDisplayHz"], 120) == hz and type(sample.get("lateThresholdMs")) in (int, float) and
            math.isclose(sample["lateThresholdMs"], 1500 / hz, rel_tol=1e-12),
            "display rate")
    require(type(sample.get("scrollPointsTraversed")) in (float, int) and
            sample.get("rows") == 100 and sample.get("headlineUpdates") == 16 and
            abs(sample.get("scrollPointsTraversed", 0) - 5760) <= 1, "list workload")
    n = max(2 * hz, 16)
    pairs = timings(sample, n * 3)
    # ScrollRun records the move at intervals.count. The next callback
    # completes that interval. A shifted edit would measure a different row.
    edits = [2 * n + (i * n + 15) // 16 - 1 for i in range(1, 17)]
    require(sample.get("updateSampleIndices") == edits, "update positions")
    result = {"First": pairs[:n], "Return": pairs[n:2 * n], "Updating": pairs[2 * n:],
              "On edit": [pairs[i] for i in edits]}
    for key, label in (("menu", "Menu"), ("linkedMenu", "Menu with links")):
        view = sample.get(key)
        require(isinstance(view, dict) and view.get("visibleThroughout") is True and
                view.get("links") == (0 if key == "menu" else 15), label)
        check_sweep(view, 2 * hz)
        result[label] = timings(view, 2 * hz)
    # Debug-only probes share a time limit with the main passes. A missing
    # probe is a gap, never a zero. Keep the two Mission workloads separate.
    for key, rows in (("trackedMixed", 84), ("mixed", 100)):
        if key in sample:
            view = sample[key]
            require(isinstance(view, dict) and view.get("sessionRows") == rows and view.get("missionRows") == 16,
                    key)
            result[f"{rows} sessions + 16 Missions"] = timings(view, n, "callbackMs")
    return result


def percentile(values, fraction):
    # Same order statistic as ScrollCadence.stats in DisplayScrollTests.
    return sorted(values)[int((len(values) - 1) * fraction)]


def row(group, label, trials, hz):
    frame = 1000 / hz
    threshold = 1500 / hz
    late = [cpu for trial in trials for wall, cpu in trial if wall > threshold]
    peaks = [max(wall for wall, _ in trial) for trial in trials]
    times = [median(percentile([pair[column] for pair in trial], fraction) for trial in trials)
             for column, fraction in ((0, .95), (0, .99), (1, .95))]
    counts = [sum(peak > threshold for peak in peaks), f"{len(late)}/{sum(map(len, trials))}",
              sum(cpu > frame for cpu in late)]
    return "| " + " | ".join([group, label, *map(str, counts),
                              *(f"{v:.2f}" for v in [*times, median(peaks), max(peaks)])]) + " |"


def report(samples, require_pair=False):
    require(samples and all(isinstance(sample, dict) for sample in samples), "input")
    if all(r.get("eligible") is False and not r.get("maximumDisplayHz") and "freshProcess" not in r for r in samples):
        return "### Scroll timing\n\nNo eligible display. No timing result."
    hz = samples[0].get("requestedHz")
    require(type(hz) is int and 0 < hz <= 120, "requestedHz")
    fresh = [r["freshProcess"] for r in samples if "freshProcess" in r]
    require(not require_pair or len(fresh) == len(samples), "missing fresh process")
    lines = ["### Scroll timing", "",
             f"{hz} Hz requested. One frame is {1000 / hz:.2f} ms. "
             f"Late means a callback interval above {1500 / hz:.2f} ms.",
             "These intervals measure display callbacks. They do not measure when pixels reach the screen.",
             "", "| Process | Pass | Runs late | Late / samples | CPU over frame when late | "
             "p95 ms | p99 ms | CPU p95 ms | Median peak ms | Worst ms |",
             "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
    coverage = [f"Fresh runs cover {len(fresh)}/{len(samples)} suite runs."]
    for group, runs in (("Suite", samples), ("Fresh", fresh)):
        if not runs:
            continue
        cases = [passes(sample, hz) for sample in runs]
        for name in dict.fromkeys(k for case in cases for k in case):
            lines.append(row(group, name, [case[name] for case in cases if name in case], hz))
        for key in ("trackedMixed", "mixed"):
            coverage.append(f"{group} {key} covers {sum(key in run for run in runs)}/{len(runs)} runs.")
    lines += ["", "On edit is a subset of Updating. Percentiles are medians of per-run percentiles. "
              "CPU covers the main thread over the same interval. The two processes have different window histories.",
              "", " ".join(coverage)]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inputs", type=Path, nargs="+")
    parser.add_argument("--require-pair", action="store_true", help="Require a fresh run for each eligible suite")
    args = parser.parse_args()
    try:
        print(report([json.loads(p.read_bytes()) for p in args.inputs], args.require_pair))
    except (OSError, ValueError, TypeError, OverflowError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
