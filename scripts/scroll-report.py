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


def check_sweep(view, count, label="menu"):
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
            type(total) in (float, int) and math.isclose(distance, total, abs_tol=.001), f"{label} sweep")


MENUS = (("menu", "Menu"), ("linkedMenu", "Menu with links"))


def list_passes(pairs, n, edits):
    return {"First": pairs[:n], "Return": pairs[n:2 * n], "Updating": pairs[2 * n:],
            "On edit": [pairs[i] for i in edits]}


def reader_rows(view, pairs):
    start = view["firstWheelIndex"]
    wheel = pairs[start:]
    return {"Reader from selection": pairs, "Reader wheel": wheel,
            "Reader wheel and reply": [wheel[i] for i in view["wheelReplyIndices"]]}


def reader_passes(sample, hz, n):
    view = sample.get("reader")
    require(type(sample.get("readerVersion")) is int and sample["readerVersion"] == 1 and
            isinstance(view, dict) and view.get("visibleThroughout") is True and
            view.get("presentationMeasured") is False and view.get("targetHz") == 120 and
            view.get("requestedHz") == hz and view.get("rows") == 100 and view.get("links") == 9,
            "visible reader")
    start = view.get("firstWheelIndex")
    require(type(start) is int and start >= 2, "first wheel")
    pairs = timings(view, start + n)
    moves = targets(view)

    def samples(key, count):
        values = view.get(key)
        require(isinstance(values, list) and len(values) == count and
                all(type(x) in (int, float) and math.isfinite(x) and x >= 0 for x in values), key)
        return values

    idle = samples("idleIntervalsMs", 24)
    rate = view.get("idleHz")
    require(min(idle) > 0 and type(rate) in (int, float) and math.isfinite(rate) and
            math.isclose(rate, 24_000 / sum(idle)), "reader idle rate")
    estimate = hz == 120 and math.floor(rate + .5) == 120
    require(view.get("deadlineStatus") == ("estimate" if estimate else "unscored"), "reader deadline status")
    edits = [(i * n + 15) // 16 - 1 for i in range(1, 17)]
    require(view.get("wheelReplyIndices") == edits and all(type(i) is int for i in view["wheelReplyIndices"]),
            "reader reply positions")
    replies = samples("replyCostMs", 17)
    wheels = samples("wheelCostMs", n).copy()
    selection = view.get("selectionCostMs")
    require(type(selection) in (float, int) and 0 <= selection <= moves[0][1], "selection cost")
    require(replies[0] <= moves[1][1], "first reply cost")
    for i, cost in zip(edits, replies[1:]):
        wheels[i] += cost
    require(all(cost <= moves[start + i][1] + .0001 for i, cost in enumerate(wheels)),
            "reader operation cost")
    grid = samples("gridPositions", n + 1)
    require(max(grid) == min(grid), "stationary grid")
    require("documentHeights" in view and "afterInput" in view, "reader geometry")
    check_sweep(view, n, "reader")
    pos, heights = view["positions"], view["documentHeights"]
    require(min(heights) > 360 and max(heights) - min(heights) <= 1 and pos[0] == 0 and
            all(abs(y - min(i, n - i) * 720 // n) <= 1 for i, y in enumerate(pos)) and
            all(abs(a - b) <= 1 for a, b in zip(pos[1:], view["afterInput"])) and
            all((b > a if i < n // 2 else b < a) for i, (a, b) in enumerate(zip(pos, pos[1:]))),
            "reader continuity")
    return reader_rows(view, pairs)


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
    if "readerVersion" in sample or "reader" in sample:
        result.update(reader_passes(sample, hz, n))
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
    if "reader" in sample:
        rows.update(reader_rows(sample["reader"], targets(sample["reader"])))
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


def reader_summary(groups):
    runs = [run for _, samples in groups for run in samples]
    if not any("reader" in run for run in runs):
        return []
    require(all("reader" in run and "configuration" in run for run in runs), "mixed reader coverage")
    lines = ["", "### Session reader", "",
             "A reply follows selection on the next callback. First wheel includes time waiting for nine links. "
             "Call costs cover synchronous work. The callback table includes the enclosing work.",
             "The 120 Hz estimate counts operations returning at or past the predicted display target. "
             "Runs without a 120 Hz request and matching idle cadence are unscored. Presentation was not measured.",
             "", "| Process | Idle Hz | Select ms | First reply ms | First wheel at ms | Wheel p95 ms | "
             "Live reply p95 ms | Estimated misses at 120 Hz |", "|---|---:|---:|---:|---:|---:|---:|---:|"]
    for group, samples in groups:
        for index, sample in enumerate(samples, 1):
            view = sample["reader"]
            start = view["firstWheelIndex"]
            values = [view["idleHz"], view["selectionCostMs"], view["replyCostMs"][0],
                      sum(view["measuredIntervalsMs"][:start]), percentile(view["wheelCostMs"], .95),
                      percentile(view["replyCostMs"][1:], .95)]
            score = "Unscored"
            if view["deadlineStatus"] == "estimate":
                moves = targets(view)
                score = f"{sum(cost >= lead for lead, cost, _ in moves)}/{len(moves)}"
            lines.append("| " + " | ".join([f"{group} {index}", *(f"{v:.2f}" for v in values), score]) + " |")
    return lines


def report(samples, require_pair=False, isolated_release=False):
    require(samples and all(isinstance(sample, dict) for sample in samples), "input")
    if isolated_release:
        require(not require_pair and all(
            r.get("eligible") is True and r.get("configuration") == "release"
            and "reader" in r and "freshProcess" not in r for r in samples
        ), "isolated Release runs require a visible display and a complete reader measurement")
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
    if isolated_release:
        groups = (("Isolated", samples),)
        coverage = [f"Each of the {len(samples)} Release runs starts a separate process with only the display test."]
    for group, runs in groups:
        if not runs:
            continue
        cases = [passes(sample, hz) for sample in runs]
        for name in dict.fromkeys(k for case in cases for k in case):
            lines.append(row(group, name, [case[name] for case in cases if name in case], hz))
        if not isolated_release:
            for key in ("trackedMixed", "mixed"):
                coverage.append(f"{group} {key} covers {sum(key in run for run in runs)}/{len(runs)} runs.")
    history = "" if isolated_release else " The two processes have different window histories."
    lines += ["", "On edit is a subset of Updating. Percentiles are medians of per-run percentiles. "
              "CPU covers the main thread over the same interval." + history,
              "", " ".join(coverage)]
    lines += reader_summary(groups)
    lines += target_summary(groups, hz)
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inputs", type=Path, nargs="+")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--require-pair", action="store_true", help="Require a fresh run for each eligible suite")
    mode.add_argument("--isolated-release", action="store_true", help="Require complete filtered Release runs")
    args = parser.parse_args()
    try:
        print(report([json.loads(p.read_bytes()) for p in args.inputs], args.require_pair, args.isolated_release))
    except (OSError, ValueError, TypeError, OverflowError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
