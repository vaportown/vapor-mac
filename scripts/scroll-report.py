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


def reader_rows(view, pairs, name="Reader"):
    wheel = pairs[view["firstWheelIndex"]:]
    return {f"{name} from selection": pairs, f"{name} wheel": wheel,
            f"{name} wheel and reply": [wheel[i] for i in view["wheelReplyIndices"]]}


def series(view, key, count):
    values = view.get(key)
    require(isinstance(values, list) and len(values) == count and
            all(type(x) in (int, float) and math.isfinite(x) and x >= 0 for x in values), key)
    return values


def check_display(view, hz, name):
    require(isinstance(view, dict) and view.get("visibleThroughout") is True and
            view.get("targetHz") == 120 and view.get("requestedHz") == hz and
            view.get("rows") == 100, f"visible {name}")
    idle = series(view, "idleIntervalsMs", 24)
    rate = view.get("idleHz")
    require(min(idle) > 0 and type(rate) in (int, float) and math.isfinite(rate) and
            math.isclose(rate, 24_000 / sum(idle)), f"{name} idle rate")
    estimate = hz == 120 and math.floor(rate + .5) == 120
    require(view.get("deadlineStatus") == ("estimate" if estimate else "unscored"), f"{name} deadline status")


def reader_passes(view, hz, n, retained=0):
    check_display(view, hz, "reader")
    require(view.get("presentationMeasured") is False and "presentations" not in view, "visible reader")
    start = view.get("firstWheelIndex")
    require(type(start) is int and start >= 2, "first wheel")
    pairs = timings(view, start + n)
    moves = targets(view)
    if retained:
        require(view.get("renderer") == "retained" and view.get("origin") == "tail" and
                view.get("chapterStartVerified") is True and view.get("latestReplyVerified") is True and
                start == 2, "retained reader content")
        counts = {"sourceLinks": 9, "links": 0}
        if retained == 2:
            counts.update(links=9, actionsVerified=9, chapterProjections=1, replyProjections=17)
            require(view.get("staleActionRejected") is True, "retired link action")
        require(all(type(view.get(key)) is int and view[key] == count for key, count in counts.items()),
                "retained reader links and projections")
        frames = series(view, "frameCostMs", n + start)
        reflows = series(view, "layerReflows", n + start)
        require(all(type(x) is int for x in reflows), "retained text layout counts")
        heights = series(view, "chapterHeights", n + 1)
        require(max(heights) == min(heights), "stable chapter height")
        view = dict(view, documentHeights=heights)
    else:
        require(view.get("links") == 9, "visible reader")
        frames = [0] * len(moves)
    edits = [(i * n + 15) // 16 - 1 for i in range(1, 17)]
    require(view.get("wheelReplyIndices") == edits and all(type(i) is int for i in view["wheelReplyIndices"]),
            "reader reply positions")
    replies = series(view, "replyCostMs", 17)
    wheels = series(view, "wheelCostMs", n).copy()
    selection = view.get("selectionCostMs")
    require(type(selection) in (float, int) and 0 <= selection <= moves[0][1] - frames[0], "selection cost")
    require(replies[0] + frames[1] <= moves[1][1], "first reply cost")
    for i, cost in zip(edits, replies[1:]):
        wheels[i] += cost
    require(all(cost + frames[i] <= moves[i][1] + .0001 for i, cost in enumerate(wheels, start)),
            "reader operation cost")
    grid = series(view, "gridPositions", n + 1)
    require(max(grid) == min(grid), "stationary grid")
    require("documentHeights" in view and "afterInput" in view, "reader geometry")
    check_sweep(view, n, "reader")
    pos, heights = view["positions"], view["documentHeights"]
    require(min(heights) > 360 and max(heights) - min(heights) <= 1 and pos[0] == 0 and
            all(abs(y - min(i, n - i) * 720 // n) <= 1 for i, y in enumerate(pos)) and
            all(abs(a - b) <= (0 if retained else 1) for a, b in zip(pos[1:], view["afterInput"])) and
            all((b > a if i < n // 2 else b < a) for i, (a, b) in enumerate(zip(pos, pos[1:]))),
            "reader continuity")
    return reader_rows(view, pairs, "Retained" if retained else "Reader")


def window_rows(view, pairs):
    ready, draft, first = (view[k] for k in ("editorReadyIndex", "draftRenderedIndex", "firstWheelIndex"))
    return {"Window to editor": pairs[:ready], "Window typing": pairs[ready:draft],
            "Window live reply": pairs[draft:first], "Window grid burst": pairs[first:]}


OUTCOMES = ("displayed", "dropped", "expired", "native")
OPENING = ("mountedMs", "frameAppliedMs", "responseAppliedMs", "offerReadMs", "editorInstalledMs")
GRID_WORK = ("root", "fit", "layout")
HOST_WORK = ("constraints", "layout")
SAMPLE_SKEW_MS = .05


def opening_events(trace):
    events = {"mount": trace["mountedMs"], "editor": trace["editorInstalledMs"]}
    if "gridNarrowedMs" in trace and trace["gridNarrowedMs"] <= events["editor"]:
        events["narrow"] = trace["gridNarrowedMs"]
    return sorted(events.items(), key=lambda item: item[1])


def layout_events(view):
    trace = view.get("layoutTrace")
    if not (isinstance(trace, dict) and type(trace.get("version")) is int and trace["version"] == 1 and
            type(trace.get("dropped")) is int and trace["dropped"] == 0 and isinstance(trace.get("events"), list)):
        return []
    events = []
    last = 0
    for event in trace["events"]:
        if not isinstance(event, dict):
            return []
        name, at = event.get("name"), event.get("cpuMs")
        if not isinstance(name, str) or type(at) not in (int, float) or not math.isfinite(at) or at < last:
            return []
        events.append((name, at))
        last = at
    return events if events and events[0] == ("select", 0) else []


def opening_work_events(view, cpu):
    # sampleOpening reads the grid, host, and trace on the main-thread
    # CPU clock. Use a complete set of those marks for CPU differences.
    # Older receipts only have the display clock in readerOpening.
    display = opening_events(view["readerOpening"])
    events = layout_events(view)
    if not events or events[-1][0] != "editor" or events[-1][1] > cpu + SAMPLE_SKEW_MS:
        return display
    marks = [(name, at) for name, at in events[1:] if name in ("select", "mount", "narrow", "editor")]
    if len(marks) != len(display):
        return display
    last_cpu = last_display = 0
    for (name, at), (event, elapsed) in zip(marks, display):
        if name != event or at > elapsed + SAMPLE_SKEW_MS:
            return display
        # Each endpoint samples the two clocks separately. Bound the
        # difference here so an earlier idle period cannot hide excess work.
        if at - last_cpu > elapsed - last_display + 2 * SAMPLE_SKEW_MS:
            return display
        last_cpu, last_display = at, elapsed
    return marks


def check_opening_work(samples, events, cpu, stages, label):
    require(isinstance(samples, dict) and samples.keys() == {k for k, _ in events}, f"{label} events")
    previous = {key: (0, 0) for key in stages}
    last_time = last_total = 0
    for event, at in events:
        sample = samples[event]
        require(isinstance(sample, dict) and sample.keys() == set(stages), f"{label} stages")
        for key, stage in sample.items():
            require(isinstance(stage, dict) and stage.keys() == {"cpuMs", "calls"}, f"{label} counters")
            calls, cost = stage["calls"], stage["cpuMs"]
            before, elapsed = previous[key]
            require(type(calls) is int and calls >= before and type(cost) in (int, float) and math.isfinite(cost)
                    and cost >= elapsed and (calls > 0 or cost == 0), f"{label} work")
            previous[key] = (calls, cost)
        total = sum(stage["cpuMs"] for stage in sample.values())
        if "fit" in stages:
            require(sample["layout"]["calls"] <= sample["fit"]["calls"], "grid document totals")
        require(total <= cpu + 1e-6, f"{label} totals")
        # One thread, with nested work charged once. Allow 50 µs between samples.
        require(total - last_total <= at - last_time + SAMPLE_SKEW_MS, f"{label} interval")
        last_time, last_total = at, total


def check_opening(view, ready):
    require("windowHost" not in view or "gridDocument" in view, "window host without grid document")
    if "readerOpening" not in view:
        require("gridDocument" not in view, "grid document without reader opening")
        return
    trace = view["readerOpening"]
    end = sum(view["measuredIntervalsMs"][:ready])
    require(isinstance(trace, dict) and set(OPENING) <= trace.keys() <= {*OPENING, "gridNarrowedMs"} and
            all(type(t) in (int, float) and math.isfinite(t) and 0 <= t <= end + 1e-6
                for t in trace.values()), "reader opening times")
    mounted, frame, response, offer, editor = (trace[key] for key in OPENING)
    require(mounted <= frame <= response and mounted <= offer <= editor and frame <= editor,
            "reader opening order")
    if "gridDocument" in view:
        cpu = sum(view["mainThreadMs"][:ready])
        events = opening_work_events(view, cpu)
        check_opening_work(view["gridDocument"], events, cpu, GRID_WORK, "grid document")
        if "windowHost" in view:
            check_opening_work(view["windowHost"], events, cpu, HOST_WORK, "window host")


def check_presentations(view):
    if "presentations" not in view:
        require(view.get("presentationMeasured") is False, "missing presentation records")
        return

    def finite(t):
        return type(t) in (int, float) and math.isfinite(t)

    trace = view["presentations"]
    end = sum(view["measuredIntervalsMs"])
    require(isinstance(trace, dict) and type(trace.get("version")) is int and trace["version"] == 1 and
            finite(trace.get("captureEndMs")) and trace["captureEndMs"] + .0001 >= end and
            isinstance(trace.get("surfaces"), list), "presentation capture")
    roles = set()
    measured = False
    for index, surface in enumerate(trace["surfaces"], 1):
        require(isinstance(surface, dict) and type(surface.get("id")) is int and surface["id"] == index and
                surface.get("role") in ("grid", "reader") and finite(surface.get("attachedAtMs")) and
                surface["attachedAtMs"] <= end + .0001 and isinstance(surface.get("frames"), list),
                "presentation surface")
        roles.add(surface["role"])
        seen = set()
        for frame in surface["frames"]:
            require(isinstance(frame, dict) and frame.get("outcome") in OUTCOMES and
                    type(frame.get("revision")) is int and 0 <= frame["revision"] < 2**64, "presentation frame")
            request, draw = frame.get("requestedAtMs"), frame.get("drawnAtMs")
            require(finite(request) and finite(draw) and 0 <= request <= end + .0001 and
                    request <= draw <= trace["captureEndMs"], "presentation interval")
            key = (request, draw, frame["revision"])
            require(key not in seen, "duplicate presentation outcome")
            seen.add(key)
            if frame["outcome"] != "native" or "targetAtMs" in frame:
                require(finite(frame.get("targetAtMs")), "presentation target")
            if frame["outcome"] == "displayed":
                shown = frame.get("displayedAtMs")
                require(finite(shown) and draw <= shown <= trace["captureEndMs"], "presentation time")
                measured = True
            else:
                require("displayedAtMs" not in frame, "unexpected presentation time")
    require(roles == {"reader", "grid"} and view.get("presentationMeasured") is measured, "presentation coverage")


def check_clip_details(view):
    details = view["clipLagDetails"]
    require(isinstance(details, list), "clip details")
    steps = set()
    previous = (0, 0)
    geometry = ("visibleTop", "visibleHeight", "viewportTop", "viewportHeight")
    for row in details:
        require(isinstance(row, dict) and row.keys() == {"step", "section", "hasButton", *geometry},
                "clip fields")
        step, section = row["step"], row["section"]
        require(type(step) is int and type(section) is int and 1 <= section <= view["rows"]
                and (step, section) > previous, "clip order")
        previous = (step, section)
        steps.add(step)
        require(all(type(row[k]) in (int, float) and math.isfinite(row[k]) and row[k] >= 0 for k in geometry)
                and row["visibleHeight"] > 0 and type(row["hasButton"]) is bool, "clip geometry")
        require(row["viewportTop"] != row["visibleTop"] or row["viewportHeight"] != row["visibleHeight"]
                or not row["hasButton"], "clip lag reason")
    require(sorted(steps) == view["clipLagIndices"], "clip lag steps")


def window_passes(view, hz):
    check_display(view, hz, "sessions window")
    require(view.get("renderer") == "sessions-window" and type(view.get("hostReads")) is int and
            view["hostReads"] == 1 and type(view.get("submissions")) is int and view["submissions"] == 0,
            "sessions window input")
    icons, states, pulses = view.get("icons"), view.get("states"), view.get("activePulses")
    require(isinstance(icons, list) and "chip" in icons and "provider" in icons and
            ("mark" in icons or "avatar" in icons) and isinstance(states, list) and
            "launching" in states and "needsYou" in states and type(pulses) is int and
            0 <= pulses <= view["rows"], "sessions window artwork")
    ready, draft, first = (view.get(k) for k in ("editorReadyIndex", "draftRenderedIndex", "firstWheelIndex"))
    actions = view.get("actions")
    require(all(type(i) is int for i in (ready, draft, first)) and 0 < ready < draft < first and
            isinstance(actions, list) and len(actions) == first + 24, "sessions window stages")
    require(actions == ["select"] + ["mount"] * (ready - 1) + ["type"] + ["edit"] * (draft - ready - 1)
            + ["reply"] + ["read"] * (first - draft - 1) + ["down"] * 12 + ["back"] * 12,
            "sessions window actions")
    pairs = timings(view, len(actions))
    check_opening(view, ready)
    check_presentations(view)
    moves = targets(view)
    for key, index in (("selectionCostMs", 0), ("typingCostMs", ready), ("replyCostMs", draft)):
        cost = view.get(key)
        require(type(cost) in (float, int) and 0 <= cost <= moves[index][1], key)
    positions = series(view, "positions", 25)
    require(all(abs(y - positions[0] - 15 * min(i, 24 - i)) <= 1 for i, y in enumerate(positions)),
            "sessions window reversal")
    lag = view.get("clipLagIndices")
    require(isinstance(lag, list) and all(type(i) is int and 1 <= i <= 24 for i in lag) and
            lag == sorted(set(lag)), "sessions window clip lag")
    if "clipLagDetails" in view:
        check_clip_details(view)
    return window_rows(view, pairs)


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
    reader = sample.get("reader")
    if "readerVersion" in sample or "reader" in sample:
        require(type(sample.get("readerVersion")) is int and sample["readerVersion"] in (1, 2), "reader version")
        result.update(reader_passes(reader, hz, n))
    if (any(key in sample for key in ("sceneVersion", "sceneReader", "sceneWindow", "gridRenderer")) or
            isinstance(reader, dict) and "renderer" in reader):
        require(type(sample.get("sceneVersion")) is int and sample["sceneVersion"] in (1, 2) and
                sample.get("gridRenderer") == "compatibility" and isinstance(reader, dict) and
                reader.get("renderer") == "compatibility", "scene version and compatibility workload")
        result.update(reader_passes(sample.get("sceneReader"), hz, n, retained=sample["sceneVersion"]))
        result.update(window_passes(sample.get("sceneWindow"), hz))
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
    if "sceneVersion" in sample:
        rows.update(reader_rows(sample["sceneReader"], targets(sample["sceneReader"]), "Retained"))
        rows.update(window_rows(sample["sceneWindow"], targets(sample["sceneWindow"])))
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


def estimate(view):
    if view["deadlineStatus"] != "estimate":
        return "Unscored"
    moves = targets(view)
    return f"{sum(cost >= lead for lead, cost, _ in moves)}/{len(moves)}"


def reader_summary(groups):
    runs = [run for _, samples in groups for run in samples]
    if not any("reader" in run for run in runs):
        return []
    require(all("reader" in run and "configuration" in run for run in runs), "mixed reader coverage")
    version = runs[0]["readerVersion"]
    require(all(run["readerVersion"] == version for run in runs), "mixed reader versions")
    name = "Compatibility grid and session reader" if "sceneVersion" in runs[0] else "Session reader"
    lines = ["", f"### {name}", "",
             (f"Reader fixture {version}. " if version == 2 else "") +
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
            score = estimate(view)
            lines.append("| " + " | ".join([f"{group} {index}", *(f"{v:.2f}" for v in values), score]) + " |")
    return lines


def presentation_summary(groups):
    lines = ["", "### Sessions window drawable outcomes", "",
             "Observation starts when the test finds each surface and can miss its first frame. "
             "Only displayed Metal drawables contribute to latency. Native draws have no presentation time. "
             "These samples cannot establish the whole window’s frame rate or click-to-visible latency.",
             "", "| Process | Surface | Observing from ms | Revision range | Displayed | Dropped | Expired | Native | "
             "Request to display p50 ms | p95 ms | Worst ms | Draw to display p95 ms |",
             "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for group, samples in groups:
        for index, sample in enumerate(samples, 1):
            for surface in sample["sceneWindow"]["presentations"]["surfaces"]:
                frames = surface["frames"]
                revisions = [f["revision"] for f in frames]
                span = f"{min(revisions)}–{max(revisions)}" if revisions else "n/a"
                counts = [sum(f["outcome"] == outcome for f in frames) for outcome in OUTCOMES]
                shown = [f for f in frames if f["outcome"] == "displayed"]
                times = ["n/a"] * 4
                if shown:
                    request = [f["displayedAtMs"] - f["requestedAtMs"] for f in shown]
                    draw = [f["displayedAtMs"] - f["drawnAtMs"] for f in shown]
                    times = [f"{t:.2f}" for t in (percentile(request, .5), percentile(request, .95),
                                                  max(request), percentile(draw, .95))]
                fields = [f"{group} {index}", f"{surface['role']} {surface['id']}",
                          f"{surface['attachedAtMs']:.2f}", span, *map(str, counts), *times]
                lines.append("| " + " | ".join(fields) + " |")
    return lines


def clip_summary(groups):
    lines = ["", "### Grid clip coverage", "",
             "Each entry gives the wheel step and grid section in parentheses. Steps 13 through 24 scroll back. "
             "An uncovered edge falls outside the viewport. Extra area means the viewport covers more than "
             "the visible height. A section can also lack a button. These checks use vertical bounds and control "
             "roles at the next callback. They cannot establish which pixels reached the display.",
             "", "| Process | Uncovered edge | Extra area | No button |", "|---|---|---|---|"]
    for group, samples in groups:
        for index, sample in enumerate(samples, 1):
            gaps, extra, missing = [], [], []
            for row in sample["sceneWindow"]["clipLagDetails"]:
                label = f"{row['step']} ({row['section']})"
                top, height = row["visibleTop"], row["visibleHeight"]
                start, size = row["viewportTop"], row["viewportHeight"]
                if start > top or start + size < top + height:
                    gaps.append(label)
                elif start != top or size != height:
                    extra.append(label)
                if not row["hasButton"]:
                    missing.append(label)
            cells = [", ".join(items) or "none" for items in (gaps, extra, missing)]
            lines.append(" | ".join([f"| {group} {index}", *cells]) + " |")
    return lines


def opening_builders(view):
    # Nested callbacks share the main-thread clock. Attribute each interval
    # to the innermost measured builder, including repeated evaluations.
    costs = [0, 0, 0]
    parts = {"headerBody": 0, "sidebarBody": 1, "sidebarContent": 1}
    stack, seen = [], set()
    start, last = None, 0
    for name, at in layout_events(view):
        if start is not None:
            costs[parts[stack[-1]] if stack else 2] += at - last
        last = at
        if name == "mount":
            if start is None or stack or not {"headerBody", "sidebarContent"} <= seen:
                return None
            if at > sum(view["mainThreadMs"][:view["editorReadyIndex"]]) + SAMPLE_SKEW_MS:
                return None
            return at - start, *costs
        if name == "hostLayoutBegin" and start is None:
            start = at
        if start is None:
            continue
        if name.endswith("Begin") and name[:-5] in parts:
            stack.append(name[:-5])
            seen.add(stack[-1])
        elif name.endswith("End") and name[:-3] in parts:
            if not stack or stack.pop() != name[:-3]:
                return None
    return None


def scene_summary(groups):
    runs = [run for _, samples in groups for run in samples]
    if not any("sceneVersion" in run for run in runs):
        return []
    require(all("sceneVersion" in run for run in runs), "mixed scene coverage")
    observed = "presentations" in runs[0]["sceneWindow"]
    require(all(("presentations" in run["sceneWindow"]) == observed for run in runs), "mixed presentation coverage")
    coverage = "Drawable outcomes follow." if observed else "Presentation was not measured."
    require(all(run["sceneVersion"] == runs[0]["sceneVersion"] for run in runs), "mixed scene versions")
    content = ("The reader retained one chapter through 17 replies. A separate pass after timing verified "
               "nine interactive links and rejected an old action. " if runs[0]["sceneVersion"] == 2 else
               "It renders nine URLs as plain text, while the compatibility reader waits for nine interactive links. ")
    lines = ["", "### Retained reader", "",
             "The isolated reader starts at the latest reply. " + content +
             "Frame work includes applying the scene to layers. Reflows count text layouts during the wheel pass.",
             "", "| Process | Idle Hz | Select frame ms | Reply frame ms | Wheel frame p95 ms | "
             "Wheel reflows | Estimated misses at 120 Hz |", "|---|---:|---:|---:|---:|---:|---:|"]
    for group, samples in groups:
        for index, sample in enumerate(samples, 1):
            view = sample["sceneReader"]
            frames = view["frameCostMs"]
            values = [view["idleHz"], frames[0], frames[1], percentile(frames[2:], .95)]
            lines.append("| " + " | ".join([f"{group} {index}", *(f"{v:.2f}" for v in values),
                                            str(sum(view["layerReflows"][2:])), estimate(view)]) + " |")
    lines += ["", "### Sessions window", "",
              "A real card click opens the editor. Three edits enable Send, then a synthetic reply arrives. "
              "Times include callbacks until the mounted content changes. The grid moves down 12 times and back 12. "
              "Clip lag counts moves where the next callback saw a section awaiting its viewport update. "
              f"{coverage} Each pass requires its own 120 Hz idle cadence for an estimate.",
              "", "| Process | Idle Hz | Select to editor ms | Type to Send ms | Reply to text ms | "
              "First down ms | First reverse ms | Clip lag | Active pulses | Estimated misses at 120 Hz |",
              "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for group, samples in groups:
        for index, sample in enumerate(samples, 1):
            view = sample["sceneWindow"]
            stages = window_rows(view, view["measuredIntervalsMs"])
            burst = stages["Window grid burst"]
            values = [view["idleHz"], sum(stages["Window to editor"]), sum(stages["Window typing"]),
                      sum(stages["Window live reply"]), burst[0], burst[12]]
            lines.append("| " + " | ".join([f"{group} {index}", *(f"{v:.2f}" for v in values),
                                            f"{len(view['clipLagIndices'])}/24", str(view["activePulses"]),
                                            estimate(view)]) + " |")
    if any("clipLagDetails" in run["sceneWindow"] for run in runs):
        require(all("clipLagDetails" in run["sceneWindow"] for run in runs), "mixed clip coverage")
        lines += clip_summary(groups)
    if observed:
        lines += presentation_summary(groups)
    if any("readerOpening" in run["sceneWindow"] for run in runs):
        require(all("readerOpening" in run["sceneWindow"] for run in runs), "mixed reader opening coverage")
        lines += ["", "### Opening the reader", "",
                  "Times are milliseconds from the selection callback. The grid column records the first "
                  "narrowing of the original scroll view when observed. Frame and reply record applied layers. "
                  "The offer records when the input client accepted the host reply. The editor is attached and editable. "
                  "These events precede the typing callback and do not measure display time.",
                  "", "| Process | Grid narrows | Mount | First frame | Reply | Offer | Editor |",
                  "|---|---:|---:|---:|---:|---:|---:|"]
        for group, samples in groups:
            for index, sample in enumerate(samples, 1):
                trace = sample["sceneWindow"]["readerOpening"]
                values = [f"{trace[key]:.2f}" if key in trace else "n/a" for key in ("gridNarrowedMs", *OPENING)]
                lines.append("| " + " | ".join([f"{group} {index}", *values]) + " |")

    def append_work(field, stages):
        for group, samples in groups:
            for index, sample in enumerate(samples, 1):
                view = sample["sceneWindow"]
                for event, time in opening_events(view["readerOpening"]):
                    work = view[field][event]
                    cells = [f"{group} {index}", event, f"{time:.2f}"]
                    for key in stages:
                        cells.extend([str(work[key]["calls"]), f"{work[key]['cpuMs']:.2f}"])
                    cells.append(f"{sum(stage['cpuMs'] for stage in work.values()):.2f}")
                    lines.append("| " + " | ".join(cells) + " |")

    if any("gridDocument" in run["sceneWindow"] for run in runs):
        require(all("gridDocument" in run["sceneWindow"] for run in runs), "mixed grid document coverage")
        lines += ["", "### Grid document work while opening the reader", "",
                  "Each row counts calls begun and main-thread CPU since selection on the clicked grid. "
                  "Root replaces the hosted SwiftUI document. Fit measures its natural size. "
                  "Layout places the document and lays out its subtree. Nested calls count CPU once. "
                  "Sampling ends when the editor becomes editable.",
                  "", "| Process | Event | Elapsed ms | Roots | Root CPU ms | Fits | Fit CPU ms | "
                  "Layouts | Layout CPU ms | Grid document CPU ms |",
                  "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
        append_work("gridDocument", GRID_WORK)
    if any("windowHost" in run["sceneWindow"] for run in runs):
        require(all("windowHost" in run["sceneWindow"] for run in runs), "mixed window host coverage")
        lines += ["", "### Window host work while opening the reader", "",
                  "Main-thread CPU since selection inside the root NSHostingView’s updateConstraints and layout "
                  "callbacks. Nested callbacks count once. Work outside those callbacks is unmeasured. "
                  "These times can include grid document work, so keep the two totals separate.",
                  "", "| Process | Event | Elapsed ms | Constraint updates | Constraints CPU ms | "
                  "Layouts | Layout CPU ms | Window host CPU ms |",
                  "|---|---|---:|---:|---:|---:|---:|---:|"]
        append_work("windowHost", HOST_WORK)
    builders = [(f"{group} {i}", opening_builders(run["sceneWindow"]))
                for group, samples in groups for i, run in enumerate(samples, 1)]
    if any(cost for _, cost in builders):
        lines += ["", "### Window builders before reader mount", "",
                  "Main-thread CPU from the first window layout start to reader mount. "
                  "Header and sidebar cover their view builders only. Other includes work outside "
                  "those calls, including later sizing. These intervals overlap the host and grid tables.",
                  "", "| Process | Total ms | Header ms | Sidebar ms | Other ms |", "|---|---:|---:|---:|---:|"]
        for process, cost in builders:
            values = [f"{v:.2f}" for v in cost] if cost else ["n/a"] * 4
            lines.append("| " + " | ".join([process, *values]) + " |")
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
    lines += scene_summary(groups)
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
