#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Launch a built Mac test bundle with only the settings used by the tests."""

import os
from pathlib import Path
import re
import sys


# XCTest can print its entire environment during a failed launch. Keep this
# list specific to synthetic test inputs, tool selection and receipt paths.
TEST_KEYS = frozenset("""
    PATH HOME TMPDIR USER LOGNAME SHELL LANG LC_ALL LC_CTYPE LC_TIME TZ
    CFFIXED_USER_HOME DO_NOT_TRACK VAPOR_TELEMETRY_DISABLED
    VAPOR_MAC_LOG_PATH VAPOR_MAC_MARKS_PATH VAPOR_MAC_STATE_PATH VAPOR_MAC_PENDING_DISPATCHES_PATH
    DEVELOPER_DIR SDKROOT TOOLCHAINS CI GITHUB_ACTIONS RUNNER_OS RUNNER_TEMP
    COMPOSE_SEED VLINT_WALK_DIR VAPOR_TEST_IMAGES VAPOR_TEST_SESSION_LAYOUT
    VAPOR_CAPTURE_EXHAUSTIVE VAPOR_CAPTURE_SEED VAPOR_WINDOW_FIXTURES
    VAPOR_GRID_EVENTS VAPOR_GRID_INDEX VAPOR_GRID_LIVE VAPOR_GRID_ROWS
    VAPOR_GRID_WINDOW VAPOR_GRID_WORK VAPOR_MENU_WORK VAPOR_INTELLIGENCE_IMAGES
    VAPOR_READER_ACCESSIBILITY VAPOR_READER_WORK VAPOR_SCROLL_RECEIPT
    VAPOR_KEYWORD_COMBINED_STORE VAPOR_KEYWORD_EVAL_DOWNLOAD VAPOR_KEYWORD_EVAL_FILE
    VAPOR_KEYWORD_EVAL_STORE VAPOR_MODELS_DIR VAPOR_MODEL_LABELS_SNAPSHOT
    VAPOR_QUALIFY_METALLIB VAPOR_QUALIFY_MODEL VAPOR_REPLAY_EMBEDDINGS
    VAPOR_SPEECH_CASES VAPOR_SPEECH_EVAL_FIXTURES VAPOR_SPEECH_EVAL_RESULT
    VAPOR_SPEECH_QUALIFICATION_FILE VAPOR_SPEECH_QUALIFICATION_STORE VAPOR_SPEECH_SEED
    VAPOR_VAD_EVAL_DOWNLOAD VAPOR_VAD_EVAL_FILE VAPOR_VAD_EVAL_STORE
    VAPOR_WHISTLE_QUALIFICATION_FILE
""".split())

# Match CloudHostLinker.requirePerson. An empty marker keeps the test process
# inside the session boundary without giving it the caller's authority.
SESSION_MARKERS = (
    "VAPOR_SESSION_ID", "VAPOR_ACCOUNT_ID", "VAPOR_TASK_ID", "VAPOR_SESSION_TOKEN",
    "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL",
)


def test_environment(bundle):
    name = bundle.stem
    if not re.fullmatch(r"Vapor[A-Za-z]*Tests\.xctest", bundle.name):
        raise SystemExit("Expected a Vapor XCTest bundle.")
    binary = bundle / "Contents" / "MacOS" / name
    if not binary.is_file() or not os.access(binary, os.X_OK) or binary.stat().st_size == 0:
        raise SystemExit(f"Missing or unusable test executable for {name}. Rebuild the test bundle.")
    env = {key: os.environ[key] for key in TEST_KEYS if key in os.environ}
    env.update({key: "" for key in SESSION_MARKERS if key in os.environ})
    return env


def run(arguments):
    if len(arguments) != 1 and not (len(arguments) == 3 and arguments[0] == "-XCTest"):
        raise SystemExit("Expected an optional -XCTest selection and a test bundle.")
    bundle = Path(arguments[-1]).resolve()
    env = test_environment(bundle)
    os.execve("/usr/bin/xcrun", ["xcrun", "xctest", *arguments[:-1], str(bundle)], env)


if __name__ == "__main__":
    run(sys.argv[1:])
