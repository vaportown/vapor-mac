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


MENUS = (("menu", "Menu"), ("linkedMenu", "Menu with links"))


def list_passes(pairs, n, edits):
    return {"First": pairs[:n], "Return": pairs[n:2 * n], "Updating": pairs[2 * n:],
            "On edit": [pairs[i] for i in edits]}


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
    result = list_passes(pairs, n, edits)
    for key, label in MENUS:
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


def targets(view):
    def values(key):
        items = view.get(key)
        require(isinstance(items, list) and len(items) == len(view["measuredIntervalsMs"]) and all(
            type(t) in (float, int) and math.isfinite(t) and (key == "targetLeadMs" or t >= 0)
            for t in items), key)
        return items

    return list(zip(values("targetLeadMs"), values("moveCostMs"), view["measuredIntervalsMs"]))


def target_passes(sample, hz):
    # passes() has already checked the edit indices, movement and durations.
    rows = list_passes(targets(sample), max(2 * hz, 16), sample["updateSampleIndices"])
    rows.update({label: targets(sample[key]) for key, label in MENUS})
    return rows


def target_summary(groups, hz):
    runs = [sample for _, samples in groups for sample in samples]
    if not any("configuration" in sample or any(
            field in view for view in (sample, sample["menu"], sample["linkedMenu"])
            for field in ("targetLeadMs", "moveCostMs")) for sample in runs):
        return []  # Earlier artifacts only contain callback timings.
    config = runs[0].get("configuration")
    require(config in ("debug", "release") and all(r.get("configuration") == config for r in runs),
            "configuration")
    lines = ["", f"### Time left for each scroll move ({config})", "",
             "The display link predicts a target. The callback clock cannot confirm actual presentation times.",
             "The first two counts separate moves already at or past their target from moves that crossed it. "
             "The third counts moves that returned early but had a late next callback.",
             "", "| Process | Pass | Moves | No time at entry | Crossed target | Returned early then late | "
             "Move p95 ms | Least time left ms |", "|---|---|---:|---:|---:|---:|---:|---:|"]
    for group, samples in groups:
        cases = [target_passes(sample, hz) for sample in samples]
        if not cases:
            continue
        for name in cases[0]:
            moves = [move for case in cases for move in case[name]]
            counts = [len(moves), sum(lead <= 0 for lead, _, _ in moves),
                      sum(0 < lead <= cost for lead, cost, _ in moves),
                      sum(lead > cost and gap > 1500 / hz for lead, cost, gap in moves)]
            p95 = median(percentile([cost for _, cost, _ in case[name]], .95) for case in cases)
            least = min(lead - cost for lead, cost, _ in moves)
            lines.append("| " + " | ".join([group, name, *map(str, counts), f"{p95:.2f}", f"{least:.2f}"]) + " |")
    return lines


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
    groups = (("Suite", samples), ("Fresh", fresh))
    for group, runs in groups:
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
    lines += target_summary(groups, hz)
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
