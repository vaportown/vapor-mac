#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Make one offline session grid workload for the native snapshot renderer."""

import argparse
from dataclasses import dataclass
import json
import sys
import time


BASE = 1_765_000_600  # SnapshotRenderer's clock, in seconds
LIMIT = 2_000
MAX_BYTES = 8 * 1024 * 1024
PROVIDERS = ("codex", "claude", "codex", "antigravity", "claude")
STATES = {"working": "working", "ready": "idle", "attention": "waiting",
          "exited": "exited", "failed": "failed", "unknown": "unknown"}
OPEN = ("working", "idle", "waiting", "launching")
PHASES = {"initial": 0, "interrupted": 30, "updated": 90}

# Repeated projects exercise grouping. Subjects and requests vary within each.
PROJECTS = (
    ("Field guide", ("trail notes", "map pins", "route names", "elevation charts", "park photos"),
     ("Resolve offline edits to trail notes", "Help me compare the copy on the phone with the one on the tablet."),
     ("Group nearby map pins", "Expand each group as I zoom into the trail.")),
    ("Reading room", ("chapter marks", "book covers", "page notes", "book lists", "saved quotes"),
     ("Sync chapter marks between devices", "Open the book where I left it on the train."),
     ("Find missing book covers", "Use the spine color as a placeholder until the cover arrives.")),
    ("Sound desk", ("track labels", "clip markers", "waveforms", "cue points", "audio previews"),
     ("Align labels with their tracks", "Keep the track name visible when I scroll along the recording."),
     ("Keep clip markers after trimming", "Shift each marker by the length of the cut.")),
    ("Darkroom", ("photo captions", "album covers", "contact sheets", "crop guides", "color tags"),
     ("Wrap captions on portrait photos", "Keep long captions below the image at every size."),
     ("Choose an album cover", "Preview the square crop before saving it.")),
    ("Night train", ("station names", "platform changes", "route maps", "fare zones", "departure times"),
     ("Show station names in two languages", "Keep the local name on the first line at each stop."),
     ("Flag late platform changes", "Let me compare the original platform with the new one.")),
    ("Kitchen", ("recipe cards", "ingredient lists", "meal plans", "shopping lists", "serving sizes"),
     ("Scale recipe cards for a crowd", "Round quantities to the nearest spoon size."),
     ("Combine ingredients across recipes", "Add up matching amounts before I go shopping.")),
    ("Sky chart", ("star labels", "moon phases", "comet paths", "sky maps", "observation times"),
     ("Prevent overlapping star labels", "Keep the brighter star visible at low magnification."),
     ("Plot moon phases for the month", "Mark nights with enough darkness for observing.")),
    ("Workshop", ("cut lists", "part labels", "tool diagrams", "assembly notes", "parts lists"),
     ("Reduce waste in cut lists", "Group parts by the board they come from."),
     ("Print part labels in assembly order", "Include a sketch so the left and right sides are easy to tell apart.")),
)
REQUESTS = (
    ("Restore {} after reopening", "Keep the same selection when I open the view again."),
    ("Compare changes to {}", "Show what changed side by side and let me return to the original."),
    ("Fit {} on a narrow screen", "Wrap long labels without moving the controls out of reach."),
    ("Print {} on one page", "Keep headings together and avoid cutting off the last row."),
    ("Find duplicate {}", "Show the matches together so I can choose which copy to keep."),
    ("Load {} offline", "Show the last saved copy when the connection drops."),
    ("Share selected {}", "Show a preview with only the items I selected."),
    ("Reorder {} with the keyboard", "Keep focus on the item as I move it up or down."),
)
CONTEXTS = ("", " in the sidebar", " on a phone", " in a shared draft",
            " in split view", " on a tablet", " in the preview")
FOLLOW_UPS = ("Try the empty case.", "Keep both.", "What about undo?", "Use the second one.")
WORK = ("Editing files", "Reading files", "Running commands", "Searching", "Thinking")
HEADLINES = {"idle": "Waiting for your next message", "launching": "Starting",
             "waiting": "Waiting for an answer", "failed": "Stopped after an error",
             "exited": "Finished", "unknown": ""}

# Only the synthetic project and its example number select the chapter. Some
# sessions have an earlier result despite a short follow-up or missing title.
CHAPTERS = {
    (0, 0): ("Offline trail notes",
             "The phone and tablet edited the same trail notes offline. The two copies can be compared side by side.",
             "Found different directions for the river crossing."),
    (1, 0): ("Picking up a book on another device",
             "The reader saves a place by chapter and paragraph so that changing the font size keeps the same passage.",
             "The tablet reopened at the last paragraph read on the phone."),
    (0, 1): ("Map pins at different zoom levels",
             "Nearby trail markers share a pin at low zoom. Zooming in reveals the individual stops.",
             "Removing the last pin kept the map centered."),
    (2, 0): ("Track labels during playback",
             "Track names stay at the left edge as the recording scrolls. Two label styles fit the narrow view.",
             "The longest track name fits on two lines."),
    (3, 0): ("Portrait photo captions",
             "Captions wrap below tall photos and leave the image at its original aspect ratio.",
             "The longest caption fits below the photo."),
    (1, 1): ("Gaps on the bookshelf",
             "Books without cover art use the spine color as a placeholder while the library fetches a copy.",
             "Recovered covers for six of the eight missing books."),
    (4, 0): ("Bilingual station signs",
             "Each stop shows its local name first and the translation beneath it.",
             "Both names fit beside the platform number."),
    (5, 0): ("Recipe quantities for a crowd",
             "Changing the number of guests scales each ingredient and rounds small amounts to kitchen measures.",
             "The soup recipe scales from four servings to twelve."),
    (2, 1): ("Markers after an audio cut",
             "The editor adjusts marker positions by the length of a cut and keeps the original times for comparison.",
             "Trimming the intro kept the first cue on the beat."),
    (6, 0): ("Star names on a crowded chart",
             "When two labels overlap, the chart keeps the brighter star visible until the viewer zooms in.",
             "The winter chart has no overlapping labels at minimum zoom."),
    (7, 0): ("Board layouts for a workbench",
             "Two cutting plans fit the available boards. One leaves a longer offcut for later repairs.",
             "Both plans use three boards."),
    (4, 1): ("Last-minute platform changes",
             "A departure shows the old platform next to the new one until the train leaves.",
             "The evening train moved from platform four to six."),
    (1, 2): ("Reordering notes while reading",
             "Keyboard moves keep the selected note in view, even across a page boundary.",
             "Moving a note to the next page preserved focus."),
    (2, 2): ("Reopening a waveform",
             "The editor remembers the visible range of each recording and restores it after reopening.",
             "Undo returned to the selected bar."),
    (0, 7): ("Route names on a small map",
             "The shorter route label leaves enough room for a distance and a compass bearing.",
             "The second layout fits both values on one line."),
    (4, 4): ("Saved departure times",
             "The timetable remembers the selected stop and the last departure in view.",
             "The overnight service reopened on the correct date."),
    (3, 7): ("Reopening a contact sheet",
             "The gallery restores the selected photo when it can and handles an empty album separately.",
             "An empty album opened without a stale thumbnail."),
    (2, 25): ("Track names without a connection",
              "The editor keeps a local copy of track labels for offline sessions.",
              "All six tracks retained their names in airplane mode."),
}


@dataclass(frozen=True)
class Session:
    index: int
    group: int
    variant: int
    provider: str
    state: str
    created: int
    updated: int
    attention: bool


def synthetic(count, open_only):
    # A burst of current work followed by a long tail of ended sessions.
    active = ("working", "idle", "working", "waiting", "launching", "working",
              "idle", "working", "waiting", "idle", "working")
    # A few frequent topics recur among smaller projects. Rotate that focus
    # between batches to keep the larger samples from repeating the same titles.
    groups = (0, 1, 0, 2, 3, 1, 4, 5, 2, 6, 3, 7, 4, 5, 6, 7,
              0, 1, 0, 3, 2, 0, 1, 0, 5, 1, 0, 4, 2, 0, 1, 0)
    ages = (5, 47, 12, 128, 2, 64, 461, 149, 732, 2120, 228)
    durations = (90, 241, 1080, 382, 7, 2441, 6240, 817, 14600)
    variants = [0] * len(PROJECTS)
    for i in range(count):
        slot = i % len(active) if open_only else i % 75
        if slot < len(active):
            state = active[slot]
            age = ages[slot]
            if i >= len(active):
                if state == "launching" and i % 4:
                    state = "idle"
                age += (i * 199) % {"working": 180, "idle": 72000, "waiting": 7200, "launching": 20}[state]
        else:
            state = "failed" if (slot * 5) % 18 < 5 else "exited"
            age = 390 + (slot - 11) ** 2 * 182 + i * 43
        duration = 0 if state == "launching" else durations[i % len(durations)]
        group = (groups[i % len(groups)] + i // 75) % len(PROJECTS)
        variant = variants[group]
        variants[group] += 1
        yield Session(i, group, variant, PROVIDERS[i % len(PROVIDERS)],
                      state, BASE - age - duration, BASE - age, state == "waiting")


def task(row, phase, clock):
    project, subjects, *examples = PROJECTS[row.group]
    variant = row.variant
    subject = subjects[variant % len(subjects)]
    if variant < len(examples):
        title, detail = examples[variant]
    else:
        request, detail = REQUESTS[(row.group + variant * 3) % len(REQUESTS)]
        cycle = len(subjects) * len(REQUESTS)
        title = request.format(subject) + CONTEXTS[(variant // cycle) % len(CONTEXTS)]
    prompt = f"{title}. {detail}"
    if row.index % 9 == 2:
        prompt = FOLLOW_UPS[(row.index // 9) % len(FOLLOW_UPS)]
    if row.index % 23 in (6, 10):
        title = ""
    if row.index % 23 in (8, 10):
        prompt = ""

    state, updated = row.state, row.updated
    if phase != "initial":
        state = "waiting" if phase == "interrupted" else "idle"
        updated = clock
    record = {
        "id": f"window-{row.index + 1:04d}", "session_id": f"replay-{row.index + 1:04d}",
        "title": title, "prompt": prompt, "project": project, "cwd": "", "rex_session": "",
        "provider": row.provider, "state": state,
        "headline": HEADLINES.get(state, WORK[(row.index + row.variant) % len(WORK)]),
        "created_at_secs": row.created, "updated_at_secs": updated,
    }
    if phase == "interrupted" or (phase == "initial" and row.attention):
        record["attention"] = {"kind": "question", "message": f"Keep both versions of the {subject}?",
                               "since_secs": updated}
    elif state == "waiting":
        record["headline"] = "Waiting for client status"
    return record


def require(condition):
    if not condition:
        raise ValueError()


def milliseconds(value):
    require(type(value) is int and 10**12 <= value < 10**13)
    return value


def unique_object(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs))
    return obj


def snapshot(data, cutoff, hours, vapor_capture=None):
    """Allocate identities over the observed prefix, never merge rows across frames."""
    if vapor_capture is not None:
        # GET /v1/tasks is one list. Its update times cannot reconstruct prior states.
        require(cutoff is None and isinstance(data, list))
        frames = [{"captured": vapor_capture, "sessions": data}]
    else:
        frames = data if isinstance(data, list) else [data]
    require(frames)
    first = previous = 0
    identities, groups, counts, last_seen = {}, {}, {}, {}
    selected = None

    def rebase(value):
        return BASE + (value - first) // 30_000 * 30

    for frame in frames:
        require(isinstance(frame, dict) and isinstance(frame.get("sessions"), list))
        captured = milliseconds(frame["captured"])
        require(previous < captured and len(frame["sessions"]) <= LIMIT)
        previous = captured
        first = first or captured
        if cutoff is not None and captured > cutoff:
            continue
        if "topics" in frame:
            require(isinstance(frame["topics"], list))
        rows, seen = [], set()
        for item in frame["sessions"]:
            require(isinstance(item, dict))
            if vapor_capture is not None:
                key, topic, provider = item["id"], item["project"], item["provider"]
                state = item["state"]
                require(isinstance(topic, str) and state in OPEN + ("exited", "failed"))
                require(item.get("attention") is None or isinstance(item["attention"], dict))
                attention = state in OPEN and item.get("attention") is not None
                start, end = item["created_at_secs"], item["updated_at_secs"]
                require(type(start) is int and type(end) is int)
                started, latest = milliseconds(start * 1000), milliseconds(end * 1000)
            else:
                key, topic, provider = item["key"], item["topic"], item["client"]
                require(type(topic) is int and topic >= 0)
                state = STATES[item["state"]]
                attention = state == "waiting"
                started, latest = milliseconds(item["started"]), milliseconds(item["latest"])
            require(isinstance(key, str) and key.strip() and key not in seen)
            require(provider in PROVIDERS)
            if "topics" in frame:
                require(topic < len(frame["topics"]))
            seen.add(key)
            require(started <= latest <= captured and rebase(started) >= 0)
            if key not in identities:
                group = groups.setdefault(topic, len(groups) % len(PROJECTS))
                variant = counts.get(group, 0)
                counts[group] = variant + 1
                identities[key] = len(identities), group, variant, started
            index, group, variant, origin = identities[key]
            require(origin == started and last_seen.get(key, started) <= latest)
            last_seen[key] = latest
            if hours is not None and captured - latest > hours * 3_600_000:
                continue
            rows.append(Session(index, group, variant, provider, state,
                                rebase(started), rebase(latest), attention))
        selected = rebase(captured), sorted(rows, key=lambda row: row.index)
    require(selected is not None)
    return selected


def window(options):
    if options.input or options.vapor_input:
        source = sys.stdin.buffer.read(MAX_BYTES + 1)
        require(len(source) <= MAX_BYTES)
        capture = None
        if options.vapor_input:
            capture = time.time_ns() // 1_000_000 if options.captured_at == "now" else int(options.captured_at)
        data = json.loads(source, object_pairs_hook=unique_object)
        clock, rows = snapshot(data, options.at, options.hours, capture)
        if options.open_only:
            rows = [row for row in rows if row.state in OPEN]
    else:
        clock = BASE
        rows = list(synthetic(12 if options.count is None else options.count, options.open_only))
        if options.hours is not None:
            rows = [row for row in rows if clock - row.updated <= options.hours * 3600]
    rows = rows[:options.count]
    # Only the selected synthetic interruption changes. The other clocks keep aging.
    target = next((row for row in rows if row.state == "working" and not row.attention), None)
    clock += PHASES[options.phase]
    tasks, summaries = [], {}
    for row in rows:
        phase = options.phase if row is target else "initial"
        record = task(row, phase, clock)
        tasks.append(record)
        sample = CHAPTERS.get((row.group, row.variant))
        if not sample or row.state in ("launching", "unknown") or len(summaries) >= 32:
            continue
        title, chapter, latest = sample
        if phase == "updated":
            subjects = PROJECTS[row.group][1]
            subject = subjects[row.variant % len(subjects)]
            latest = f"Kept both versions of the {subject}."
        summaries[record["id"]] = {"title": title, "chapter": chapter, "latest": latest}
    return {"version": 1, "now_secs": clock, "tasks": tasks, "summaries": summaries}


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--count", type=int, help="Generate 0 to 2000 sessions (default 12), or cap saved rows.")
    parser.add_argument("--open-only", action="store_true", help="Generate or select only open sessions.")
    inputs = parser.add_mutually_exclusive_group()
    inputs.add_argument("--input", choices=["-"], help="Read a dashboard snapshot or ordered array from stdin.")
    inputs.add_argument("--vapor-input", choices=["-"], help="Read one Vapor /v1/tasks response from stdin.")
    parser.add_argument("--captured-at", metavar="UNIX_MS|now", help="When the Vapor list was observed. Use now for a live pipe.")
    parser.add_argument("--at", type=int, metavar="UNIX_MS", help="Select the last capture at or before this time.")
    parser.add_argument("--hours", type=int, help="Include sessions updated within this many hours of capture.")
    parser.add_argument("--phase", choices=PHASES, default="initial", help="Simulate a question and an answer.")
    args = parser.parse_args()
    if args.count is not None and not 0 <= args.count <= LIMIT:
        parser.error("expected a count from 0 to 2000")
    if args.at is not None and (not args.input or not 10**12 <= args.at < 10**13):
        parser.error("--at requires --input - and a time in Unix milliseconds")
    if bool(args.vapor_input) != (args.captured_at is not None):
        parser.error("use --vapor-input - with --captured-at UNIX_MS or --captured-at now")
    if args.hours is not None and args.hours <= 0:
        parser.error("--hours must be positive")
    try:
        result = window(args)
    except (ValueError, TypeError, KeyError, RecursionError, OSError):
        # Input errors can contain arbitrary source text. Never echo them.
        if args.vapor_input:
            parser.error("expected one Vapor task list and a valid capture time")
        parser.error("expected a supported dashboard capture at or before the cutoff")
    print(json.dumps(result, separators=(",", ":")))


if __name__ == "__main__":
    main()
