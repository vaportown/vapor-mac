#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Exercise the offline JSON pipe using synthetic examples only."""

from collections import Counter
import io
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "session-window.py"
window_main = runpy.run_path(str(SCRIPT))["main"]
BASE = 1_765_000_600
CAPTURE = 1_801_234_567_890
CANARY = "fixture-private-marker"


def row(key=CANARY, **fields):
    return dict({"key": key, "client": "codex", "state": "working", "topic": 0,
                 "started": CAPTURE - 8_000_000, "latest": CAPTURE - 45_000}, **fields)


def frame(*sessions, captured=CAPTURE):
    return {"captured": captured, "sessions": list(sessions)}


def vapor_task(key=CANARY, **fields):
    return dict({"id": key, "provider": "claude", "project": CANARY, "state": "working",
                 "created_at_secs": CAPTURE // 1000 - 7200, "updated_at_secs": CAPTURE // 1000 - 10,
                 "title": CANARY, "prompt": CANARY, "headline": CANARY, "cwd": "/" + CANARY,
                 "rex_session": CANARY, "account_id": CANARY, "host_id": CANARY, "session_id": CANARY,
                 "facets": {"private": {"command": CANARY, "url": "https://" + CANARY + ".test"}}}, **fields)


def run(*args, source=b""):
    if not isinstance(source, bytes):
        source = json.dumps(source).encode()
    # Exercise the actual parser and binary stdin on every case. Check the
    # process boundary separately so startup cost is independent of matrix size.
    argv = [str(SCRIPT), *map(str, args)]
    out, err = io.StringIO(), io.StringIO()
    with io.TextIOWrapper(io.BytesIO(source), encoding="utf-8") as stdin:
        with patch.multiple(sys, argv=argv, stdin=stdin, stdout=out, stderr=err):
            try:
                window_main()
            except SystemExit as error:
                code = error.code
            else:
                code = 0
    return subprocess.CompletedProcess(argv, code, out.getvalue().encode(), err.getvalue().encode())


def real_pipe(args, source):
    argv = [sys.executable, "-B", str(SCRIPT), *map(str, args)]
    if len(source) < 1024 * 1024:
        return subprocess.run(argv, input=source, capture_output=True, timeout=20)

    # communicate(input=...) feeds a pipe 512 bytes at a time on macOS.
    # Let a blocking writer stream the oversized fixture into a real pipe
    # without scheduling Python more than 16,000 times before the deadline.
    with tempfile.TemporaryFile() as data:
        data.write(source)
        data.seek(0)
        with subprocess.Popen(["/bin/cat"], stdin=data, stdout=subprocess.PIPE) as writer:
            try:
                with writer.stdout:
                    result = subprocess.run(argv, stdin=writer.stdout, capture_output=True, timeout=20)
                if writer.wait(timeout=5):
                    raise AssertionError("The oversized fixture did not reach the reader")
                return result
            finally:
                # Popen waits on context exit, including after reader timeouts.
                if writer.poll() is None:
                    writer.kill()


class SessionWindowTests(unittest.TestCase):
    def test_each_mode_matches_the_real_pipe_on_success_and_rejection(self):
        vapor = ("--vapor-input", "-", "--captured-at", CAPTURE)
        for args, source, code in (
            (("--count", 75), b"unread stdin", 0),
            (("--count", -1), b"", 2),
            (("--input", "-"), json.dumps(frame(row())).encode(), 0),
            (("--input", "-"), b"\xff", 2),
            (vapor, json.dumps([vapor_task()]).encode(), 0),
            (vapor, b"[]" + b" " * (8 * 1024 * 1024 - 1), 2),
        ):
            with self.subTest(args=args, code=code):
                pipe = real_pipe(args, source)
                self.assertEqual(pipe.returncode, code, pipe.stderr)
                result = run(*args, source=source)
                self.assertEqual(result.returncode, pipe.returncode)
                self.assertEqual(result.stdout, pipe.stdout)
                self.assertEqual(result.stderr, pipe.stderr)

    def load(self, *args, source=b""):
        result = run(*args, source=source)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, b"")
        data = json.loads(result.stdout)
        self.assertEqual(set(data), {"version", "now_secs", "tasks", "summaries"})
        self.assertEqual(data["version"], 1)
        eligible = {t["id"] for t in data["tasks"] if t["state"] not in ("launching", "unknown")}
        self.assertLessEqual(set(data["summaries"]), eligible)
        self.assertLessEqual(len(data["summaries"]), 32)
        return data

    def saved(self, source, *args):
        return self.load("--input", "-", *args, source=source)

    def rejected(self, *args, source=b""):
        result = run(*args, source=source)
        self.assertEqual(result.returncode, 2)
        self.assertEqual(result.stdout, b"")
        self.assertNotIn(CANARY.encode(), result.stderr)
        self.assertNotIn(b"Traceback", result.stderr)

    def test_scale_sweep_supplies_distinct_native_records(self):
        for count in (0, 1, 4, 12, 17, 32, 75, 158, 2000):
            with self.subTest(count=count):
                data = self.load("--count", count, "--open-only")
                self.assertEqual(data["now_secs"], BASE)
                tasks = data["tasks"]
                self.assertEqual(len(tasks), count)
                self.assertEqual(len({t["session_id"] for t in tasks}), count)
                for index, task in enumerate(tasks):
                    self.assertEqual(task["id"], f"window-{index + 1:04d}")
                    self.assertIn(task["state"], ("working", "waiting", "idle", "launching"))
                    self.assertIn(task["provider"], ("claude", "codex", "antigravity"))
                    self.assertEqual(task["cwd"], "")
                    self.assertEqual(task["rex_session"], "")
                    self.assertLessEqual(task["created_at_secs"], task["updated_at_secs"])
                    self.assertLessEqual(task["updated_at_secs"], BASE)
                    self.assertEqual(task["state"] == "waiting", "attention" in task)
                    for field in ("title", "prompt", "headline", "project"):
                        self.assertIsInstance(task[field], str)

    def test_repeatable_clusters_and_context_fallbacks(self):
        sample = run("--count", 75)
        self.assertEqual(sample.stdout, run("--count", 75, source=b"unread stdin").stdout)
        tasks = json.loads(sample.stdout)["tasks"]
        self.assertEqual(Counter(t["state"] for t in tasks), {
            "working": 5, "idle": 3, "launching": 1, "waiting": 2, "failed": 18, "exited": 46,
        })
        sizes = Counter(t["project"] for t in tasks)
        self.assertEqual(len(sizes), 8)
        self.assertGreater(max(sizes.values()), 2 * min(sizes.values()))
        self.assertGreater(len({t["title"] for t in tasks}), 60)
        self.assertTrue(any(t["title"] and 0 < len(t["prompt"]) < 22 for t in tasks))
        self.assertTrue(any(not t["title"] and t["prompt"] for t in tasks))
        self.assertTrue(any(not t["title"] and not t["prompt"] for t in tasks))
        ages = [BASE - t["updated_at_secs"] for t in tasks]
        self.assertLess(min(ages), 10)
        self.assertGreater(max(ages), 7 * 86400)
        self.assertGreater(len(set(ages)), 60)

    def test_chapters_supply_prior_results_for_a_subset_of_sessions(self):
        sample = self.load("--count", 32, "--open-only")
        chapters = sample["summaries"]
        self.assertTrue(8 <= len(chapters) <= 16)
        self.assertTrue({"window-0001", "window-0002", "window-0003"}.issubset(chapters))
        self.assertLess(len(sample["tasks"][2]["prompt"]), 22)
        self.assertNotIn("window-0005", chapters)  # Launching
        self.assertNotIn("window-0011", chapters)  # Missing context
        larger = self.load("--count", 158, "--open-only")["summaries"]
        self.assertIn("window-0158", larger)
        for key, summary in chapters.items():
            self.assertEqual(summary, larger[key])
            self.assertEqual(set(summary), {"title", "chapter", "latest"})
            for value in summary.values():
                self.assertIsInstance(value, str)
                self.assertTrue(value.strip())
                self.assertNotIn("summary:", value.lower())
                self.assertNotIn(key, value)
            self.assertNotEqual(summary["title"], summary["latest"])

    def test_interruption_and_answer_preserve_identity_and_other_rows(self):
        initial, interrupt, updated = [
            self.load("--phase", phase) for phase in ("initial", "interrupted", "updated")
        ]
        before, waiting, after = [data["tasks"][0] for data in (initial, interrupt, updated)]
        self.assertEqual([before["state"], waiting["state"], after["state"]], ["working", "waiting", "idle"])
        self.assertEqual(waiting["attention"]["kind"], "question")
        self.assertEqual(waiting["attention"]["since_secs"], BASE + 30)
        self.assertNotIn("attention", after)
        self.assertEqual(initial["summaries"], interrupt["summaries"])
        prior = initial["summaries"][before["id"]]
        answer = updated["summaries"][after["id"]]
        self.assertNotEqual(prior["latest"], answer["latest"])
        self.assertEqual(prior["title"], answer["title"])
        self.assertEqual(updated["summaries"], {**initial["summaries"], before["id"]: answer})
        for data, offset in ((interrupt, 30), (updated, 90)):
            self.assertEqual(data["now_secs"], BASE + offset)
            self.assertEqual(data["tasks"][0]["updated_at_secs"], data["now_secs"])
            self.assertEqual(initial["tasks"][1:], data["tasks"][1:])
            for field in ("id", "session_id", "created_at_secs", "title", "prompt", "project"):
                self.assertEqual(before[field], data["tasks"][0][field])

    def test_source_text_keys_topic_numbers_and_wall_clock_do_not_escape(self):
        def dashboard(secret, shift, number):
            item = row(key=secret, topic=number, started=CAPTURE + shift - 8_000_000,
                       latest=CAPTURE + shift - 45_000, title=secret, label=secret, prompt=secret,
                       id=secret, cwd="/" + secret, command=secret, project=secret,
                       chapter=secret, summary=secret, chapters=[{"body": secret}], href="https://" + secret + ".test")
            return dict(frame(item, captured=CAPTURE + shift), topics=[secret] * (number + 1),
                        summaries={"window-0001": {"title": secret, "chapter": secret, "latest": secret}})

        first = self.saved(dashboard(CANARY, 0, 5))
        second = self.saved(dashboard("different", 75_423_125, 1))
        self.assertEqual(first, second)
        self.assertNotIn(CANARY, json.dumps(first))
        self.assertNotIn(str(CAPTURE), json.dumps(first))
        self.assertEqual(first["summaries"], self.load("--count", 1)["summaries"])
        self.assertEqual(first["tasks"][0]["updated_at_secs"], BASE - 60)

    def test_cutoff_uses_one_observation_and_keeps_repeated_identities(self):
        first = frame(row("departed"), row("same", state="ready", topic=1))
        second = frame(row("new"), row("same", state="attention", topic=1, latest=CAPTURE + 70000),
                       captured=CAPTURE + 91000)
        source = [first, second]
        self.assertEqual(self.saved(source, "--at", CAPTURE + 90000), self.saved(first))
        observed = self.saved(source, "--at", second["captured"])
        self.assertEqual(observed, self.saved(source, "--at", CAPTURE + 8000000))
        self.assertEqual(observed["now_secs"], BASE + 90)
        self.assertEqual([t["id"] for t in observed["tasks"]], ["window-0002", "window-0003"])
        previous, current = self.saved(first)["tasks"][1], observed["tasks"][0]
        self.assertEqual(previous["state"], "idle")
        self.assertEqual(current["state"], "waiting")
        for field in ("id", "title", "project", "created_at_secs"):
            self.assertEqual(previous[field], current[field])
        self.rejected("--input", "-", "--at", CAPTURE - 1, source=source)

    def test_saved_filters_do_not_pad_or_reclassify_sessions(self):
        data = frame(row("x", state="failed"), row("y", state="unknown"),
                     row("z", state="exited"), row("old", latest=CAPTURE - 3600001),
                     row("edge", state="ready", latest=CAPTURE - 3600000))
        all_rows = self.saved(data)["tasks"]
        self.assertEqual(all_rows[1]["state"], "unknown")
        self.assertNotIn("attention", all_rows[1])
        filtered = self.saved(data, "--open-only", "--count", 75, "--hours", 1)
        self.assertEqual(filtered["tasks"], all_rows[-1:])
        self.assertEqual(self.saved(frame())["tasks"], [])

    def test_saved_topics_recur_and_the_simulation_skips_unavailable_rows(self):
        source = frame(row("a", topic=2, state="unknown"), row("b", topic=9), row("c", topic=2))
        a, b, c = self.saved(source, "--phase", "interrupted")["tasks"]
        self.assertEqual(a["project"], c["project"])
        self.assertNotEqual(a["project"], b["project"])
        self.assertNotEqual(a["title"], c["title"])
        self.assertEqual([a["state"], b["state"], c["state"]], ["unknown", "waiting", "working"])

    def test_vapor_list_retains_only_grouping_activity_and_relative_ages(self):
        def replay(secret, shift):
            records = [
                vapor_task(secret + "a", project=secret),
                vapor_task(secret + "b", project="second", state="waiting"),
                vapor_task(secret + "c", project=secret, state="waiting",
                           attention={"kind": "permission", "message": secret, "since_secs": CAPTURE // 1000 - 10}),
                vapor_task(secret + "d", project=secret, state="launching"),
                vapor_task(secret + "e", project=secret, state="idle"),
                vapor_task(secret + "f", project=secret, state="exited"),
                vapor_task(secret + "g", project=secret, state="failed"),
            ]
            for record in records:
                record["created_at_secs"] += shift
                record["updated_at_secs"] += shift
            return self.load("--vapor-input", "-", "--captured-at", CAPTURE + shift * 1000, source=records)

        frame = replay(CANARY, 0)
        self.assertEqual(frame, replay("renamed", 6243))
        self.assertNotIn(CANARY, json.dumps(frame))
        self.assertNotIn(str(CAPTURE // 1000), json.dumps(frame))
        tasks = frame["tasks"]
        self.assertEqual([t["state"] for t in tasks],
                         ["working", "waiting", "waiting", "launching", "idle", "exited", "failed"])
        self.assertEqual(tasks[0]["updated_at_secs"], BASE - 30)
        self.assertEqual(tasks[0]["project"], tasks[2]["project"])
        self.assertNotEqual(tasks[0]["project"], tasks[1]["project"])
        self.assertNotIn("attention", tasks[1])
        self.assertEqual(tasks[2]["attention"]["kind"], "question")
        self.assertNotIn(tasks[3]["id"], frame["summaries"])

    def test_vapor_list_receipt_clock_and_filters(self):
        args = ("--vapor-input", "-", "--captured-at")
        self.assertEqual(self.load(*args, "now", source=[])["tasks"], [])
        records = [vapor_task("ended", state="failed"), vapor_task("open", state="idle"),
                   vapor_task("older", updated_at_secs=CAPTURE // 1000 - 3700)]
        data = self.load(*args, CAPTURE, "--open-only", "--hours", 1, source=records)
        self.assertEqual([t["id"] for t in data["tasks"]], ["window-0002"])

    def test_vapor_list_rejects_earlier_cutoffs_bad_times_and_untrusted_shapes(self):
        args = ("--vapor-input", "-", "--captured-at", CAPTURE)
        for source in (
            frame(row()), [row()], [vapor_task(), vapor_task()], [vapor_task(state=CANARY)],
            [vapor_task(provider=CANARY)], [vapor_task(project=[])], [vapor_task(attention=CANARY)],
            [vapor_task(updated_at_secs=CAPTURE)], [vapor_task(created_at_secs=True)],
            [vapor_task(updated_at_secs=CAPTURE // 1000 + 1)],
            [vapor_task(created_at_secs=CAPTURE // 1000 - 1)], b"[]" + b" " * (8 * 1024 * 1024),
        ):
            self.rejected(*args, source=source)
        for flags in (args + ("--at", CAPTURE - 1), args + ("--input", "-"), args[:2], args[2:],
                      args[:3] + (CAPTURE // 1000,), args[:3] + (CANARY,)):
            self.rejected(*flags, source=[vapor_task()])

    def test_bad_shapes_and_ambiguous_history_do_not_echo_input(self):
        for source in (
            b"{", b"\xff", [], {"tasks": [row()]}, frame({"title": CANARY}),
            b'{"captured":1800000000000,"sessions":[{}],"sessions":[]}',
            frame(row(), row()), frame(row(state=CANARY)), frame(row(client=CANARY)),
            frame(row(topic=True)), frame(row(latest=CAPTURE + 1)), frame(row(started=CAPTURE)),
            frame(row(), captured=CAPTURE // 1000), [frame(row()), frame(row())],
            [frame(row()), frame(row(started=CAPTURE - 500000), captured=CAPTURE + 1)],
            [frame(row()), frame(row(latest=CAPTURE - 95000), captured=CAPTURE + 1)],
        ):
            self.rejected("--input", "-", source=source)
        for args in (("--count", -1), ("--count", 2001), ("--at", CAPTURE), ("--hours", 0)):
            self.rejected(*args)


if __name__ == "__main__":
    unittest.main()
