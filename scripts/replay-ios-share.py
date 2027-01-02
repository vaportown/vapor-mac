#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Capture the share and access tests on replay-ios.sh's disposable simulator."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time


def booted(device, timeout=45):
    inventory = subprocess.run(["xcrun", "simctl", "list", "devices", "-j"],
                               capture_output=True, text=True, timeout=timeout, check=True)
    return any(row["udid"] == device and row["state"] == "Booted" and row["isAvailable"] is True
               for group in json.loads(inventory.stdout)["devices"].values() for row in group)


def removed_after_timeout(device, bundle, home, deadline):
    # A slow simctl can leave us without the acknowledgement. Missing
    # files alone cannot distinguish an uninstall from a lost simulator.
    try:
        os.lstat(home)
    except FileNotFoundError:
        pass
    else:
        return False

    def remaining():
        seconds = deadline - time.monotonic()
        if seconds <= 0:
            sys.exit("No time left to verify first launch cleanup.")
        return seconds

    if not booted(device, remaining()):
        return False
    apps = subprocess.run(["xcrun", "simctl", "listapps", device],
                          capture_output=True, check=True, timeout=remaining())
    # simctl returns an OpenStep plist. Require a populated inventory,
    # including Settings, and check both keys and bundle identifiers.
    listing = subprocess.run(["/usr/bin/plutil", "-convert", "json", "-o", "-", "-"],
                             input=apps.stdout, capture_output=True, check=True, timeout=remaining())
    rows = json.loads(listing.stdout)
    return (isinstance(rows, dict) and "com.apple.Preferences" in rows and bundle not in rows
            and all(isinstance(info, dict) and info.get("CFBundleIdentifier") == key
                    for key, info in rows.items()) and time.monotonic() <= deadline)


def confirm_first_launch(device, output, app, journey):
    # The combined run has already validated onboarding on this simulator.
    if journey == "ci":
        return
    # bootstatus can finish while the first launch is still too slow for
    # XCTest's 60-second deadline. Use the signed-out fixture on the fresh
    # simulator, then remove its container before any UI test starts.
    record = json.loads((output / "runner.json").read_text())
    if record.get("ownedSimulator") != device or record.get("previewBuild") != "Debug":
        sys.exit("First launch needs the owned Debug simulator.")
    bundle = "town.vapor.ios"
    # A cold install or data lookup can take longer than a minute even
    # after bootstatus succeeds. Share the original 60 + 60 + 120 seconds
    # across setup and readiness. Keep a separate cleanup allowance.
    # A cold iPad install can also take over two minutes. Give each
    # setup step only the time remaining on that one clock.
    deadline = time.monotonic() + 240
    finish_by = deadline + 120

    def budget(action, cap):
        available = min(cap, deadline - time.monotonic())
        if available <= 0:
            sys.exit(f"First launch ran out of time before {action}. XCTest has not started.")
        return available

    def control(action, *args, **options):
        before = time.monotonic()
        remaining = budget(action, 240 if action in ("install", "get_app_container", "launch") else 120)
        print(f"First launch: {action} (up to {remaining:.1f}s)", flush=True)
        result = subprocess.run(["xcrun", "simctl", action, device, *args],
                                check=True, timeout=remaining, **options)
        print(f"Finished {action} in {time.monotonic() - before:.1f}s.", flush=True)
        return result

    control("install", str(app))
    home = control("get_app_container", bundle, "data", capture_output=True, text=True).stdout.strip()
    checkpoint = Path(home) / "Documents/preview-checkpoint.json"
    if not Path(home).is_absolute() or checkpoint.exists() or checkpoint.is_symlink():
        sys.exit("Expected a fresh app container before the first launch.")
    start_ns = time.time_ns()
    start = time.monotonic()
    timed_out = False
    try:
        control("launch", bundle, env=dict(os.environ, SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO="onboarding"))
    except subprocess.TimeoutExpired:
        # simctl can still be waiting for acknowledgement after the app
        # has written its atomic checkpoint. Never wait for a late file.
        if not checkpoint.is_file():
            raise
        end_ns = start_ns + int((deadline - start) * 1_000_000_000)
        if not start_ns <= checkpoint.stat().st_mtime_ns <= end_ns:
            sys.exit("The signed-out checkpoint was outside the launch deadline.")
        timed_out = True
    else:
        deadline = min(deadline, time.monotonic() + 120)
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                sys.exit("No signed-out checkpoint within the first launch deadline. XCTest has not started.")
            if checkpoint.is_file():
                break
            time.sleep(min(0.25, remaining))
    if checkpoint.resolve() != Path(home).resolve() / "Documents/preview-checkpoint.json":
        sys.exit("The signed-out checkpoint was outside the app container.")
    proof = checkpoint.read_bytes()
    result = json.loads(proof)
    if not (result.get("scenario") == "onboarding" and result.get("passed") is True
            and result.get("signedIn") is False and result.get("networkAttempts") == 0
            and result.get("keychainLoaded") is False and result.get("pushRegistrationRequested") is False):
        sys.exit("First launch did not confirm the offline signed-out screen.")
    elapsed = round(time.monotonic() - start, 2)
    # The normal uninstall also stops the app. After a timeout, require
    # the very same process to be live and successfully terminate its
    # bundle on the owned device, all within the original cleanup budget.
    deadline = time.monotonic() + 120
    if timed_out:
        pid = result.get("processIdentifier")
        if type(pid) is not int or pid <= 1 or not booted(device, budget("list", 45)):
            sys.exit("Cannot confirm the process on the booted simulator.")
        current = control("get_app_container", bundle, "data", capture_output=True, text=True).stdout.strip()
        if current != home:
            sys.exit("The first launch app container changed.")
        installed = control("get_app_container", bundle, "app", capture_output=True, text=True).stdout.strip()
        process = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", "comm="],
                                 capture_output=True, text=True, timeout=budget("ps", 5), check=True)
        if (not Path(installed).is_absolute() or Path(process.stdout.strip()).resolve() != (Path(installed) / "Vapor").resolve()
                or checkpoint.read_bytes() != proof):
            sys.exit("The live app no longer matches the first launch checkpoint.")
        control("terminate", bundle)
    print(f"Signed-out screen ready in {elapsed}s. Removing the fixture.", flush=True)
    try:
        control("uninstall", bundle)
    except subprocess.TimeoutExpired:
        # Spend at most 30 unused setup seconds on a readback. No retry
        # of the launch or uninstall and no extension of the 360s total.
        if not removed_after_timeout(device, bundle, home, min(finish_by, time.monotonic() + 30)):
            raise
        record["firstUninstallAcknowledgementTimedOut"] = True
        print("::warning::simctl uninstall timed out. Verified the app and container are gone.", flush=True)
    if timed_out:
        print("::warning::simctl launch timed out. Verified the timely signed-out checkpoint and terminated its app.", flush=True)
        record["firstLaunchAcknowledgementTimedOut"] = True
    record["firstLaunchSeconds"] = elapsed
    (output / "runner.json").write_text(json.dumps(record, indent=2) + "\n")
    print("Starting XCTest with a clean install.", flush=True)


def switch_schedule_preview(device, output, journey, deadline, current):
    # XCTest can time out activating even a prewarmed Settings process.
    # Only the verified schedule runner can request a switch, once.
    def remaining():
        record = json.loads((output / "runner.json").read_text())
        if (journey != "draft-recovery" or record.get("ownedSimulator") != device
                or record.get("previewBuild") != "Debug"
                or not re.fullmatch(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", device)):
            raise ValueError("The schedule switch needs its own Debug simulator")
        if not current():
            raise ValueError("The schedule switch is no longer current")
        seconds = deadline - time.monotonic()
        if seconds <= 0:
            raise TimeoutError("The schedule switch deadline expired")
        return seconds

    try:
        available = booted(device, timeout=min(45, remaining()))
    except subprocess.TimeoutExpired:
        # The read-only inventory can time out after the return screenshot.
        # Recheck this request within its original deadline. Launch only once.
        print("Simulator inventory timed out. Checking the schedule simulator once more.", flush=True)
        available = booted(device, timeout=min(45, remaining()))
    if not available:
        raise ValueError("The schedule switch needs its own booted Debug simulator")
    try:
        result = subprocess.run(["xcrun", "simctl", "launch", device, "com.apple.Preferences"],
                                capture_output=True, text=True, timeout=remaining(), check=True)
    except subprocess.CalledProcessError as error:
        # The owned simulator returned status 3 without a launch receipt.
        # Leave the real state check and the Home fallback to XCTest. Do
        # not repeat the launch or mark the shared screenshot worker dead.
        if error.returncode != 3 or (error.stdout or "").strip():
            raise
        print("Settings launch returned status 3. Checking Vapor on the simulator.", flush=True)
        remaining()
        return False
    if not re.fullmatch(r"com\.apple\.Preferences: [1-9][0-9]*", result.stdout.strip()):
        raise ValueError("The schedule replay could not confirm Settings launched")
    remaining()
    return True


def prelaunch_cases(log, cmd, *, recovery=False, confirmed_layout=False):
    """Accept only a complete XCTest report with an exact, cold launch failure prefix."""
    if re.search(r"unexpected crash|terminating app|test runner exited|restarting after unexpected exit"
                 r"|XCTAssert\w* failed|signal SIG", log, re.I):
        return []
    prefix = "-only-testing:VaporIOSUITests/"
    requested = {arg[len(prefix):] for arg in cmd if arg.startswith(prefix)}
    case = re.compile(r"Test Case '-\[VaporIOSUITests\.(\w+) (test\w+)\]' "
                      r"(started|passed|failed)(?: \([\d.]+ seconds\))?\.")
    app = (r"<XCUIApplicationImpl: 0x[0-9a-f]+ town\.vapor\.ios at "
           r"/[^<>\n]+/Debug-iphonesimulator/Vapor\.app>")
    launch = r"Failed to launch " + app + r" via Xcode: Timed out while launching application via Xcode\."
    progress = r"Failed to get launch progress for " + app + r": Timed out while requesting launch progress\."
    background = r"Failed to get background assertion for target app with pid \d+: "
    timeout = background + r"Timed out while acquiring background assertion\."
    first_launch_timeout = False
    finished = set()
    # The Share group also runs a pure timing check. It can pass without
    # opening any application. Only its exact, action-free trace counts.
    row_check = "PromptShareTests/testOnlyAnUnchangedActivityRowGetsOneMoreSelection"
    link_check = "PromptShareTests/testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce"
    checked_row_only = False
    missing = []
    current = None
    steps = []
    for line in log.splitlines():
        match = case.fullmatch(line)
        if not match:
            if current:
                steps.append(re.sub(r"^\s*t =\s*[\d.]+s\s+", "", line))
            elif ": error:" in line or line.startswith("Test Case "):
                return []
            continue
        suite, method, state = match.groups()
        name = suite + "/" + method
        if name in finished or (suite not in requested and name not in requested):
            return []
        if state == "started":
            if current:
                return []
            current, steps = name, []
            continue
        if current != name:
            return []
        if state == "failed":
            # Every failed case stopped during its first launch. A setup
            # action, assertion, second launch or other fault disqualifies it.
            error = re.escape(f"<unknown>:0: error: -[VaporIOSUITests.{suite} {method}] : ")
            # In the async turn image test, launch() itself can finish
            # setting up automation after reporting its timeout. Allow only
            # that exact suffix, before any foreground or element query.
            if (not finished and name == "SessionRowActionTests/testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage"
                    and name in requested and len(steps) >= 4 and re.fullmatch(error + launch, steps[-4])
                    and steps[-3:] == ["Setting up automation session", "Wait for town.vapor.ios to idle", "Tear Down"]):
                steps = steps[:-3] + ["Tear Down"]
            problem = re.fullmatch(r"Start Test at [^\n]+\nSet Up\nOpen town\.vapor\.ios\nLaunch town\.vapor\.ios\n"
                                   r"(?:Terminate town\.vapor\.ios:\d+\n)?" + error + r"([^\n]+)\nTear Down",
                                   "\n".join(steps))
            if recovery or not problem:
                return []
            reason = problem[1]
            first_share = (checked_row_only and finished == {row_check} and name == link_check
                           and requested == {row_check, link_check})
            if len(missing) != len(finished) and not first_share:
                return []
            # Xcode can time out asking for progress on Share's first launch.
            # This does not qualify a second test or a launch without a peer.
            if first_share and re.fullmatch(progress, reason):
                pass
            elif not missing and re.fullmatch(launch, reason):
                first_launch_timeout = True
            elif first_launch_timeout and len(missing) == 1 and re.fullmatch(
                    background + "No failure details provided", reason):
                # The second app may still be waiting on the first launch.
                # This diagnostic cannot qualify on its own.
                pass
            elif not re.fullmatch(timeout, reason):
                return []
            missing.append(name)
        elif any(": error:" in step for step in steps):
            return []
        elif name == row_check:
            checked_row_only = bool(re.fullmatch(r"Start Test at [^\n]+\nSet Up\nTear Down", "\n".join(steps)))
        finished.add(name)
        current = None
    # Require a passing peer. The layout job runs exactly one method, so
    # only its verified preflight and an explicit first launch timeout can
    # substitute for a peer. A missing assertion, crash or app action fails.
    layout = "SessionRowActionTests/testReviewSessionTabsAfterAChangeAndKeepPersonalEdits"
    cold_layout = confirmed_layout and first_launch_timeout and finished == requested == {layout}
    # On recovery require a pass for every missing method, and only those.
    outcome = "passed" if recovery else "failed"
    reports = re.findall(r"^Test Suite 'Selected tests' (\w+) at .+\n\s*Executed (\d+) tests?, "
                         r"with (\d+) failures? \(0 unexpected\) in ", log, re.MULTILINE)
    if (current or (len(finished) <= len(missing) and not cold_layout)
            or reports != [(outcome, str(len(finished)), str(len(missing)))]
            or not requested.issubset(set(finished) | {key.split("/")[0] for key in finished})):
        return []
    return sorted(finished) if recovery else missing


# In run 52228410949 a 5.7s capture preceded a 90s timeout.
# Keep one command per held screen under the shared replay deadline.
FRAME_SECONDS = 120
SWITCH_SECONDS = 90
ALERT_LAUNCH = "ios-alert-launch"

# The access shard selects the whole class. Only its access recovery method
# holds these ten screens for simctl. Other tests can run before or after it.
ACCESS_RECOVERY_FRAMES = (
    "ios-access-retry", "ios-settings-retry", "ios-harness-settings", "ios-connected-macs",
    "ios-switched-sessions", "ios-session-mac-picker", "ios-model-closed", "ios-model-tiers",
    "ios-model-frontier", "ios-model-selected",
)


def capture_checkpoints(frames, device, groups, stop, deadline, saved):
    # A cold XCUIScreen query can fail an otherwise healthy test in XCTest.
    # Hold each step until the host returns its screenshot or launch receipt.
    request = frames / "request"
    # XCTest chooses the method order. Once a method starts,
    # require every checkpoint of that method in order and exactly once.
    pending = list(groups)
    current = ()
    first = ""
    finished = frames / "finished"
    name = "checkpoint"
    switched = False
    try:
        while current or pending:
            while not request.exists():
                if stop.wait(0.05):
                    return
            if request.is_symlink() or request.stat().st_size > 512:
                raise ValueError("Invalid frame request")
            data = request.read_bytes()
            item = json.loads(data)
            # A method can fail between frames. Its missing images always
            # fail the run. Only teardown allows another method to begin.
            if (current and not finished.is_symlink() and finished.is_file()
                    and finished.stat().st_size <= 512 and finished.read_bytes() == first.encode()):
                print(f"{first} ended before {current}. Keeping the failure and capturing the next test.",
                      file=sys.stderr, flush=True)
                current = ()
            if not current:
                current = next((group for group in pending if group[0] == item.get("name")), ())
                if not current:
                    raise ValueError("Wrong initial checkpoint")
                pending.remove(current)
                first = current[0]
            switch = item.get("name") == "ios-interval-background"
            if switch:
                if (switched or first != "ios-interval-draft" or current[0] != "ios-interval-resume"
                        or saved[-1:] != ["ios-interval-return"] or set(item) != {"device", "name", "nonce"}):
                    raise ValueError("Unexpected schedule switch")
                name = "ios-interval-background"
                switched = True
            else:
                name, current = current[0], current[1:]
            nonce = item.get("nonce")
            if (item.get("device") != device or item.get("name") != name or not isinstance(nonce, str)
                    or not re.fullmatch(r"[A-F0-9]{8}(?:-[A-F0-9]{4}){3}-[A-F0-9]{12}", nonce)):
                raise ValueError("Wrong simulator, step or request ID")
            image = frames / (nonce + ".png")
            accepted = frames / (nonce + ".accepted")
            temp = frames / (nonce + ".pending.png")
            activated = frames / (nonce + ".activated")
            unconfirmed = frames / (nonce + ".unconfirmed")
            if any(path.exists() or path.is_symlink() for path in (accepted, image, temp, activated, unconfirmed)):
                raise ValueError("Stale checkpoint request or image")
            start = time.monotonic()
            limit = min(SWITCH_SECONDS if switch else FRAME_SECONDS, deadline - start)
            if limit <= 0 or stop.is_set():
                raise TimeoutError("No time remains for a checkpoint image")
            # Acknowledge the exact request once. Waiting for the host to
            # receive it must not consume the runner's whole capture window.
            request.rename(accepted)
            if name == ALERT_LAUNCH:
                # The iOS 27 fixture reached the session under XCTest but
                # stalled on authorization. Start it as a standalone app.
                owner = json.loads((output / "runner.json").read_bytes())
                if (journey != "host-access" or owner.get("ownedSimulator") != device
                        or owner.get("previewBuild") != "Debug" or set(item) != {"device", "name", "nonce"}
                        or accepted.is_symlink() or accepted.read_bytes() != data or stop.is_set()):
                    raise ValueError("The notification preview needs its owned Debug simulator.")
                end = min(deadline, start + 60)
                remaining = end - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError("No time remains to launch the notification preview")
                result = subprocess.run(
                    ["xcrun", "simctl", "launch", "--terminate-running-process", device, "town.vapor.ios"],
                    env=dict(os.environ, SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO="session-alert",
                             SIMCTL_CHILD_VAPOR_IOS_ALERT_LAUNCH=nonce),
                    capture_output=True, text=True, check=True, timeout=remaining)
                if (not re.fullmatch(r"town\.vapor\.ios: [1-9][0-9]*", result.stdout.strip())
                        or time.monotonic() > end or stop.is_set() or request.exists() or request.is_symlink()
                        or accepted.is_symlink() or accepted.read_bytes() != data):
                    raise ValueError("Could not confirm the notification preview launch")
                os.link(accepted, activated)
                saved.append(name)
                print(f"Launched the notification preview in {time.monotonic() - start:.1f}s.", flush=True)
                continue
            if switch:
                permit = frames / "schedule-switch"

                def held():
                    return (not stop.is_set() and not permit.is_symlink() and permit.is_file()
                            and not request.exists() and not request.is_symlink()
                            and not accepted.is_symlink() and accepted.is_file()
                            and accepted.stat().st_size == len(data) and accepted.read_bytes() == data
                            and not activated.exists() and not activated.is_symlink()
                            and not unconfirmed.exists() and not unconfirmed.is_symlink()
                            and not finished.is_symlink()
                            and (not finished.exists() or (finished.is_file() and finished.stat().st_size <= 512
                                                            and finished.read_bytes() != first.encode())))

                print("Home left the interval preview in front. Switching apps on this simulator.", flush=True)
                confirmed = switch_schedule_preview(device, output, journey, start + limit, held)
                # The command receipt never counts as a screenshot or proof
                # of backgrounding. XCTest checks Vapor's actual state next.
                os.link(accepted, activated if confirmed else unconfirmed)
                continue
            print(f"Capturing {name} on the owned simulator (up to {limit:.1f}s)", flush=True)
            # A delayed acknowledgment or log flush also spends this frame's budget.
            remaining = limit - (time.monotonic() - start)
            if remaining <= 0 or stop.is_set():
                raise TimeoutError("Checkpoint expired before capture")
            subprocess.run(["xcrun", "simctl", "io", device, "screenshot", str(temp)], check=True, timeout=remaining)
            # The held screen and exact request must still be current.
            if (request.exists() or request.is_symlink() or accepted.is_symlink()
                    or accepted.read_bytes() != data or temp.is_symlink()):
                raise ValueError("Checkpoint changed during capture")
            with temp.open("rb") as file:
                if file.read(8) != b"\x89PNG\r\n\x1a\n":
                    raise ValueError("Simulator did not produce a PNG")
            if stop.is_set() or time.monotonic() > start + limit:
                raise TimeoutError("Late checkpoint image")
            # Publish the complete file only if no other reply exists.
            os.link(temp, image)
            temp.unlink()
            saved.append(name)
            print(f"Captured {name} in {time.monotonic() - start:.1f}s", flush=True)
    except (OSError, ValueError, TypeError, AttributeError, subprocess.SubprocessError) as error:
        print(f"Could not capture {name}. {error}", file=sys.stderr, flush=True)
        (frames / "failed").touch()


def capture_groups(arguments):
    # Match the selected methods even when replaying several groups together.
    cases = {
        "SessionRowActionTests/testReviewAPracticeReplyAndKeepTheDraftOnReturn",
        "SessionRowActionTests/testKeepRunningSessionAndReviewANewPromptAfterRefusal",
        "SessionRowActionTests/testCheckQuestionReceiptAfterLostDeliveryResponse",
        "SessionRowActionTests/testForumOpensOnlyTheReferencedShareAndReturnsAfterWithdrawal",
        "SessionRowActionTests/testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage",
        "SessionRowActionTests/testReviewSessionTabsAfterAChangeAndKeepPersonalEdits",
    }
    groups = [names for case, names in selected if case in cases and "-only-testing:VaporIOSUITests/" + case in arguments]
    planned = dict(selected)
    recovery = "-only-testing:VaporIOSUITests/CompanionRecoveryTests"
    resumed = recovery + "/testAccessRetryThenSwitchMacAndChooseADifferentDestinationForTheDraft"
    if "CompanionRecoveryTests" in planned and (recovery in arguments or resumed in arguments):
        groups.append(ACCESS_RECOVERY_FRAMES)
    alert = recovery + "/testOpeningNotificationReturnsToAskingSession"
    if journey == "host-access" and (recovery in arguments or alert in arguments):
        groups.append((ALERT_LAUNCH,))
    draft = "-only-testing:VaporIOSUITests/PromptDraftRecoveryTests"
    meeting = draft + "/testInterruptedMeetingSaveOpensTheReviewedTranscriptAndPreservesPrompt"
    if "PromptDraftRecoveryTests" in planned and (draft in arguments or meeting in arguments):
        # Only the interrupted meeting method holds its screens for simctl.
        names = planned["PromptDraftRecoveryTests"]
        groups.append(tuple(name for name in names if name.startswith("ios-notes-")))
    schedule = "-only-testing:VaporIOSUITests/MissionScheduleTests"
    review = schedule + "/testReviewOnePausedIntervalAndCheckALostReceiptWithoutSendingAgain"
    if "MissionScheduleTests" in planned and (schedule in arguments or review in arguments):
        groups.append(planned["MissionScheduleTests"])
    # Only the shared-tab replay in this class drives the viewer. A launch
    # recovery can select just that method, without the layout replay.
    tabs = "-only-testing:VaporIOSUITests/IOSTabScreenTests"
    viewer = tabs + "/testSharedMacTabInPortraitAndLandscape"
    if "IOSTabScreenTests" in planned and (tabs in arguments or viewer in arguments):
        groups.append(planned["IOSTabScreenTests"])
    return groups


def run_xctest(arguments, device, deadline, **options):
    groups = capture_groups(arguments)
    if not groups:
        return subprocess.run(arguments, **options)
    record = json.loads((output / "runner.json").read_bytes())
    if (record.get("previewBuild") != "Debug" or record.get("ownedSimulator") != device
            or not re.fullmatch(r"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}", device)
            or "platform=iOS Simulator,id=" + device not in arguments):
        return subprocess.CompletedProcess(arguments, 1, stderr="Checkpoints need the owned Debug simulator.")
    with tempfile.TemporaryDirectory(prefix="question-frames-") as folder:
        frames = Path(folder, device)
        frames.mkdir(mode=0o700)
        stop = threading.Event()
        saved = []
        worker = threading.Thread(target=capture_checkpoints, args=(frames, device, groups, stop, deadline, saved), daemon=True)
        worker.start()
        try:
            env = dict(os.environ, TEST_RUNNER_VAPOR_QUESTION_FRAMES=str(frames))
            if (ALERT_LAUNCH,) in groups:
                (frames / "alert-launch").touch(exist_ok=False)
            if journey == "draft-recovery" and any(g[0] == "ios-interval-draft" for g in groups):
                (frames / "schedule-switch").touch(exist_ok=False)
            result = subprocess.run(arguments, **options, env=env)
        finally:
            stop.set()
            worker.join(timeout=FRAME_SECONDS + 1)
        missing = len(saved) != sum(map(len, groups))
        if worker.is_alive() or (frames / "failed").exists() or missing:
            print(f"Expected {groups}, captured {saved}", file=sys.stderr)
            if not result.returncode:
                result.returncode = 1
        return result


def xctest_timing(log):
    """Summarize existing XCTest clock lines. Never include target or attachment names."""
    stamp = re.compile(r"^\s*t =\s+([0-9]{1,6})\.([0-9]{2})s +(.*)$")
    window = re.compile(r"(?:Find the Window \(First Match\)|Checking existence of `Window \(First Match\)`)$")
    queries = ("Find the ", "Checking existence of ", "Checking `Expect predicate")
    launches = first = retried = completed = 0
    misses = [0, 0]  # Before and after the first synthesized input in a launch.
    launch_to_query = window_span = attachment_gap = 0
    attached = False
    touch_start = None
    touches = longest_touch = 0
    launching = pending = previous = None
    acted = 0
    for line in log.splitlines():
        row = stamp.match(line)
        if not row:
            continue
        current = int(row[1]) * 100 + int(row[2])  # Hundredths of a second on the test clock.
        step = row[3]
        if step.startswith(("Start Test ", "Tear Down")) or previous is None or current < previous:
            launching = pending = previous = touch_start = None
            attached = False
            acted = 0
        if step.startswith(("Open ", "Activate ", "Launch ", "Terminate ", "Setting device orientation ",
                            "Scroll ", "Swipe ", "Type ", "Drag ", "Rotate ", "Pinch ")):
            attached, touch_start = False, None
        if step == "Launch town.vapor.ios":
            launches += 1
            launching, pending, acted = current, None, 0
        if launching is not None and step.startswith(queries):
            first += 1
            launch_to_query = max(launch_to_query, current - launching)
            launching = None
        # The first action after a capture can stall even after the screen
        # has settled. Synthesis measures dispatch, never the app's response.
        if step.startswith(("Tap ", "Press ")):
            touch_start, attached = current if attached else None, False
        if step == "Synthesize event":
            if touch_start is not None:
                touches += 1
                longest_touch = max(longest_touch, current - touch_start)
            attached, touch_start = False, None
            acted = 1
        if step.startswith("App event loop idle notification not received"):
            misses[acted] += 1
        if pending:
            start, description, count = pending
            if count < 2 and step == f"{description} (retry {count + 1})":
                pending = (start, description, count + 1)
                if count == 1:
                    retried += 1
            else:
                if count == 2:
                    completed += 1
                    window_span = max(window_span, current - start)
                pending = None
        if window.fullmatch(step):
            pending = (current, step, 0)
        if step.startswith("Added attachment named "):
            attached, touch_start = True, None
            if previous is not None:
                attachment_gap = max(attachment_gap, current - previous)
        previous = current
    if not launches:
        return ""
    return (f"XCTest timing: first queries {first}/{launches}, longest from launch {launch_to_query / 100:.2f}s. "
            f"Missing idle signals before/after input {misses[0]}/{misses[1]}. "
            f"Window lookups retried twice {retried}, next events {completed}, longest span {window_span / 100:.2f}s. "
            f"Longest gap before attachment {attachment_gap / 100:.2f}s. "
            f"First taps or presses after an attachment {touches}, longest to synthesis {longest_touch / 100:.2f}s.")


def run_prebuilt(cmd, result, device, *, confirmed_layout=False):
    # The outer job also pays for first boot and migration. Give the
    # selected tests one deadline, including destination discovery.
    deadline = time.monotonic() + 20 * 60

    def run(arguments):
        remaining = deadline - time.monotonic()
        if remaining > 0:
            try:
                completed = run_xctest(arguments, device, deadline, cwd=root, timeout=remaining,
                                       capture_output=True, text=True, errors="replace")
                if completed.stdout:
                    sys.stdout.write(completed.stdout)
                    if timing := xctest_timing(completed.stdout):
                        print(timing, flush=True)
                if completed.stderr:
                    sys.stderr.write(completed.stderr)
                return completed
            except subprocess.TimeoutExpired as error:
                for data in (error.stdout, error.stderr):
                    if data:
                        sys.stderr.write(data.decode(errors="replace"))
        print("XCTest exceeded the 20-minute replay deadline.", file=sys.stderr)
        return subprocess.CompletedProcess(arguments, 124, stderr="")

    # A fresh simulator can finish booting before Xcode lists any phones.
    # Never repeat an assertion or switch devices. Retain the successful
    # checkpoints and recover only tests that never got past app launch.
    first = run(cmd)
    if first.returncode == 65 and result.is_dir():
        absent = prelaunch_cases((first.stdout or "") + "\n" + (first.stderr or ""), cmd,
                                 confirmed_layout=confirmed_layout)
        if absent:
            prefix = "-only-testing:VaporIOSUITests/"
            resume = [arg for arg in cmd if not arg.startswith(prefix)]
            resume[-1:-1] = [prefix + name for name in absent]
            result.rename(result.with_suffix(".before-launch.xcresult"))
            print("::warning::XCTest could not launch Vapor. Running only " + ", ".join(absent), flush=True)
            second = run(resume)
            report = (second.stdout or "") + "\n" + (second.stderr or "")
            if not second.returncode and set(prelaunch_cases(report, resume, recovery=True)) != set(absent):
                print("The launch recovery did not pass exactly the missing tests.", file=sys.stderr)
                return first
            return second
    missing = (r"^xcodebuild: error: Unable to find a device matching the provided destination specifier:\s*"
               r"\{\s*(?:platform:iOS Simulator,\s*)?id:" + re.escape(device) + r"\s*\}")
    if first.returncode != 70 or not re.search(missing, first.stderr, re.MULTILINE):
        return first
    # A cold simulator service can also delay this inventory. Read the
    # same unfiltered list as cleanup, then require the exact booted UDID.
    start = time.monotonic()
    try:
        if start >= deadline:
            return first
        available = booted(device, timeout=min(45, deadline - start))
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError) as error:
        print(f"Skipping destination recovery. Simulator inventory failed after {time.monotonic() - start:.1f}s "
              f"({type(error).__name__}).", flush=True)
        return first
    if not available:
        print("Skipping destination recovery. The owned simulator is unavailable or not booted.", flush=True)
        return first
    if result.exists():
        result.rename(result.with_suffix(".undiscovered.xcresult"))
    print("::warning::Xcode did not see the booted simulator. Checking the same destination once more.", flush=True)
    return run(cmd)


root = Path(__file__).resolve().parent.parent
phone, output = sys.argv[1], Path(sys.argv[2])
journey = sys.argv[3] if len(sys.argv) > 3 else "share"
journeys = {
    "writing": ("ComposerHistoryTests", ("ios-recent-search", "ios-recent-preview", "ios-attach-hint", "ios-session-filter", "ios-session-waiting", "ios-session-actions", "ios-prompt-unfocused", "ios-prompt-large-text", "ios-prompt-expanded")),
    "access": ("CompanionRecoveryTests", (
        *ACCESS_RECOVERY_FRAMES, "ios-saved-macs", "ios-pool-owners",
        "ios-notifications-off", "ios-notifications-restored",
        "ios-microphone-off", "ios-microphone-allowed", "ios-microphone-blocked",
        "ios-microphone-ready", "ios-microphone-revoked",
        "ios-text-reading", "ios-text-code",
        "ios-input-ready", "ios-input-queued", "ios-input-steered", "ios-input-cancelled", "ios-input-restored",
    )),
    "share": ("PromptShareTests", ("ios-share-extension", "ios-share-review", "ios-share-restored")),
}
# Share the build and simulator. A failed assertion in one journey should not
# prevent the other suites from running and reporting their own failures.
draft_recovery = (
    "PromptDraftRecoveryTests",
    ("ios-send-failure", "ios-send-unconfirmed", "ios-send-repeat", "ios-link-draft", "ios-mission-action", "ios-prompt-brief",
     "ios-notes-recovered", "ios-notes-interrupted", "ios-notes-opened", "ios-notes-pinned",
     "ios-notes-removed", "ios-notes-auto"),
)
if journey == "ipad-home":
    selected = [("PadHomeTests", ("ios-pad-portrait", "ios-pad-landscape", "ios-pad-reader"))]
elif journey == "composer-history":
    selected = [journeys["writing"]]
elif journey == "draft-recovery":
    selected = [draft_recovery]
elif journey == "host-access":
    selected = [journeys["access"]]
# The extension and the system activity service can outlive the app.
# CI gives each scenario a fresh device. A local share walk runs both.
elif journey == "share" and os.environ.get("VAPOR_IOS_PREBUILT") == "1":
    suite, frames = journeys["share"]
    selected = [
        (suite + "/testOnlyAnUnchangedActivityRowGetsOneMoreSelection", ()),
        (suite + "/testSystemShareAppendsOnlyAfterReviewAndSurvivesRelaunchOnce", frames),
    ]
elif journey == "share-text":
    selected = [("PromptShareTests/testTextShareCanBeCancelledAndThenAddedUsingTheNormalSessionsEntry",
                 ("ios-share-note",))]
elif journey in ("session-media", "session-details", "session-layout", "session-actions"):
    selected = []
else:
    selected = list(journeys.values()) if journey == "ci" else [journeys[journey]]
    if journey in ("ci", "writing"):
        selected.append(draft_recovery)
if journey in ("ci", "writing", "draft-recovery"):
    selected.append(("MissionScheduleTests", ("ios-interval-draft", "ios-interval-return", "ios-interval-resume",
                                               "ios-interval-review", "ios-interval-pending", "ios-interval-checked")))
if journey in ("ci", "writing", "composer-history"):
    selected.append((
        "SessionRowActionTests/testKeepRunningSessionAndReviewANewPromptAfterRefusal",
        ("ios-session-keep", "ios-session-kept", "ios-session-declined", "ios-session-prompt", "ios-session-queued"),
    ))
    selected.append(("MissionQuestionTests", ("ios-mission-check", "ios-mission-pending", "ios-mission-found", "ios-mission-open", "ios-mission-choices")))
    selected.append(("MissionGridTests", (
        "ios-mixed-sessions", "ios-mixed-paused", "ios-mixed-original", "ios-mixed-wide", "ios-mixed-withdrawal",
        "ios-mixed-recovered", "ios-mixed-session-detail", "ios-mixed-reading",
    )))
# The dedicated runner replays all of access. CI uses fresh simulators
# for host settings, media, session reviews, and navigation. Keep the full
# replay in the same order and run each checkpoint in exactly one group.
if journey in ("ci", "access", "host-access"):
    selected.append((
        "ForumInlinePanelTests/testSwipeFromThreadReturnsToForumThenOpenAppsFromSettings",
        ("ios-forum-threads", "ios-forum-later", "ios-forum-return", "ios-apps-settings", "ios-apps-library",
         "ios-apps-layout", "ios-apps-later", "ios-apps-editor", "ios-apps-return"),
    ))
    selected.append((
        "ForumInlinePanelTests/testReadAnAgentCardAndItsOriginalSourceInTheThread",
        ("ios-forum-card", "ios-forum-code", "ios-forum-fallback", "ios-forum-reopened"),
    ))
    selected.append((
        "ForumInlinePanelTests/testFindAnIllustratedReplyBeyondTheFirstPageAndReturnToSearch",
        ("ios-sketch-result", "ios-sketch-drawing", "ios-sketch-enlarged",
         "ios-sketch-source", "ios-sketch-thread", "ios-sketch-return"),
    ))
if journey in ("ci", "access", "session-media"):
    selected.append(("SessionRowActionTests/testNearbyFolderReturnsToTheSameListAndClosesOnDisconnect",
                     ("ios-folder-list", "ios-folder-text", "ios-folder-image", "ios-folder-empty",
                      "ios-folder-switched", "ios-folder-withdrawn", "ios-folder-reconnected")))
    selected.append(("SessionRowActionTests/testNearbyFilePreviewReplacesTextWithPNGAndDisconnects",
                     ("ios-files-offer", "ios-files-text", "ios-files-unreadable", "ios-files-image", "ios-files-withdrawn")))
    selected.append(("SessionRowActionTests/testNewTabFindsAppsAndTheExactSharedItemAfterClosingEveryTab",
                     ("ios-panel-apps", "ios-panel-tabs", "ios-panel-reading")))
    selected.append(("SessionRowActionTests/testReadOneSharedPDFAndClearItOnDisconnect",
                     ("ios-links-page", "ios-links-find", "ios-links-changed", "ios-links-reviewed",
                      "ios-links-blank", "ios-links-request", "ios-links-draft", "ios-links-cleared")))
    selected.append(("SessionRowActionTests/testLiveChangesKeepTheSelectedChapterReadableAndRetireItOnDisconnect",
                     ("ios-history-pending", "ios-history-rollover", "ios-history-file",
                      "ios-history-reconnect", "ios-history-restored")))
    selected.append(("SessionRowActionTests/testConfirmOneTurnImageAndScanAgainAfterWithdrawalOrDamage",
                     ("ios-turn-image-confirm", "ios-turn-image-open", "ios-turn-image-wide",
                      "ios-turn-image-withdrawn", "ios-turn-image-unavailable", "ios-turn-image-recovered",
                      "ios-turn-image-page-review", "ios-turn-image-page")))
if journey in ("ci", "access", "session-details"):
    selected.append(("SessionRowActionTests/testForumOpensOnlyTheReferencedShareAndReturnsAfterWithdrawal",
                     ("ios-forum-image-copy", "ios-forum-image-ready", "ios-forum-image-open", "ios-forum-image-withdrawn")))
    selected.append(("SessionRowActionTests/testMusicRestoresTwoTakesAndLinksOnlyTheChosenScore",
                     ("ios-music-playing", "ios-music-interrupted", "ios-music-link", "ios-music-separate",
                      "ios-music-withdrawn", "ios-music-restored")))
    selected.append(("SessionRowActionTests/testSummaryHistoryClosesWhenUpdatesPause", ("ios-summary-turns", "ios-history-reply")))
    selected.append(("SessionRowActionTests/testHarnessSwitchRetainsOneSessionButRequiresFreshSummaryAccess",
                     ("ios-activity-thinking", "ios-activity-switched", "ios-activity-continued")))
    selected.append((
        "SessionRowActionTests/testOpenSessionTracksActivityAndRetiresOldRequests",
        ("ios-activity-paused", "ios-activity-resumed", "ios-activity-waiting", "ios-activity-ready"),
    ))
    selected.append((
        "SessionRowActionTests/testReviewOnePermissionAndRemoveTheControlsOnWithdrawal",
        ("ios-permission-review", "ios-permission-received", "ios-permission-withdrawn", "ios-permission-expired"),
    ))
    selected.append((
        "SessionRowActionTests/testCheckQuestionReceiptAfterLostDeliveryResponse",
        ("ios-question-review", "ios-question-check", "ios-question-reopened", "ios-question-received"),
    ))
if journey in ("ci", "access", "session-layout"):
    # The keyboard and repeated scans can consume most of the XCTest deadline
    # when iOS waits for animations. Give this review a fresh device in CI.
    selected.append((
        "SessionRowActionTests/testReviewSessionTabsAfterAChangeAndKeepPersonalEdits",
        ("ios-layout-review", "ios-layout-changed", "ios-layout-pins", "ios-layout-guide", "ios-layout-kept"),
    ))
if journey in ("ci", "access", "session-actions"):
    selected.append(("SessionRowActionTests/testReviewAPracticeReplyAndKeepTheDraftOnReturn",
                     ("ios-reply-preview", "ios-reply-edit")))
    # Leave room for the PDF and image replays in the media job.
    selected.append(("SessionRowActionTests/testReadOneOriginalReplyFoldAndRecoverAfterWithdrawal",
                     ("ios-turn-reply-confirm", "ios-turn-reply-open", "ios-turn-reply-end", "ios-turn-reply-folded",
                      "ios-turn-reply-withdrawn", "ios-turn-reply-unavailable", "ios-turn-reply-recovered")))
    selected.append(("PhonePanelTests", (
        "ios-tabs-sized", "ios-tabs-edit", "ios-tabs-pins", "ios-tabs-empty", "ios-tabs-refilled", "ios-tabs-unpinned",
    )))
    selected.append((
        "SessionRowActionTests/testOpenAnInstalledAppAndReopenThePrivateItem",
        ("ios-installed-library", "ios-installed-empty", "ios-installed-saved", "ios-installed-reopened"),
    ))
    selected.append((
        "SessionRowActionTests/testReturningFromALaterSessionKeepsTheListPosition",
        ("ios-list-start", "ios-list-end", "ios-list-back", "ios-list-swipe"),
    ))
    selected.append((
        "SessionRowActionTests/testReturningFromAPushedSessionRevealsItsPageWithoutPriorScrolling",
        ("ios-list-push",),
    ))
    selected.append(("SessionRowActionTests/testIdleSessionShowsItsTitleAndOneCopyableRexPathWithoutADecision", ()))
    selected.append((
        "SessionRowActionTests/testBrowserRequestsPointToTheRightDeviceAndLeavePermissionsAlone",
        ("ios-session-point", "ios-session-browser", "ios-session-shared"),
    ))
    # Pairing and the single-tab viewer require the iOS 26 CryptoKit API.
    runtime = json.loads((output / "runner.json").read_text())["runtimeVersion"]
    if int(runtime.split(".")[0]) >= 26:
        selected.append(("IOSTabTests", ()))
        selected.append(("IOSTabScreenTests", (
            "Shared tab on Studio", "Shared tab local setup", "Shared tab portrait",
            "Review handoff portrait initial", "Review handoff panned", "Review handoff portrait 9 am",
            "Review handoff portrait 11 am", "Review handoff portrait 10 am", "Shared tab zoomed",
            "Shared tab landscape", "Review handoff landscape", "Shared tab returned", "Shared tab stopped",
        )))
suites = ["-only-testing:VaporIOSUITests/" + suite for suite, _ in selected]
checkpoints = [name for _, names in selected for name in names]


def export_checkpoints(result, images):
    # The original and recovered bundles can both contain "Screenshot_0".
    # Keep their files separate and check each checkpoint across both manifests.
    records = []
    for bundle, target in [(result, images), (result.with_suffix(".before-launch.xcresult"), images / "original")]:
        if bundle != result and not bundle.exists():
            continue
        subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", bundle,
                        "--output-path", target], check=True, timeout=90)
        for test in json.loads((target / "manifest.json").read_text()):
            for item in test["attachments"]:
                item["exportedFileName"] = str(target.relative_to(images) / item["exportedFileName"])
                records.append(item)
    return records


def checkpoint_attachment(records, name):
    # xcresulttool appends an underscore and the attachment index. A
    # checkpoint may also be the prefix of a different user action.
    matches = [a for a in records if a["suggestedHumanReadableName"].startswith(name + "_")]
    if len(matches) != 1:
        sys.exit(f"Expected one screenshot for {name}, found {len(matches)}")
    return matches[0]["exportedFileName"]


def check_png(header, name, *, host_capture):
    if header[:8] != b"\x89PNG\r\n\x1a\n":
        sys.exit("Expected a PNG screenshot for " + name)
    # Simulator captures can lack XCUIScreen's orientation metadata.
    if host_capture and name in ("ios-turn-image-wide", "ios-turn-image-withdrawn",
                                 "Shared tab landscape", "Review handoff landscape"):
        width = int.from_bytes(header[16:20], "big")
        height = int.from_bytes(header[20:24], "big")
        if len(header) < 24 or header[12:16] != b"IHDR" or not width > height > 0:
            sys.exit("Expected an upright landscape PNG for " + name)


def validate_attachment(path, name):
    # XCTest already performed the user action. On decoder timeout only,
    # reopen the same saved screenshot at byte zero for one bounded retry.
    for seconds in (10, 90):
        try:
            with path.open("rb") as png:
                check = subprocess.run([os.environ["VAPOR_IOS_FRAME_CHECK"]], stdin=png, timeout=seconds)
        except subprocess.TimeoutExpired:
            if seconds == 90:
                sys.exit(f"Frame validation timed out for {name} after a second attempt")
            print(f"::warning::Frame validation stalled for {name}. Checking the same attachment again.", flush=True)
        else:
            if check.returncode:
                sys.exit(f"Blank or invalid iOS screenshot for {name} (exit {check.returncode})")
            return


def save_attachment(source, name):
    try:
        validate_attachment(source, name)
    except SystemExit:
        shutil.copyfile(source, output / ("failed-" + name + ".png"))
        raise
    shutil.copyfile(source, output / (name + ".png"))


with tempfile.TemporaryDirectory() as temp:
    result = Path(temp, journey + ".xcresult")
    images = Path(temp, "attachments")
    if os.environ.get("VAPOR_IOS_PREBUILT") == "1":
        xctestruns = sorted((root / "dist/ios-Debug/Build/Products").glob("*.xctestrun"))
        if len(xctestruns) != 1:
            sys.exit(f"Expected one prebuilt .xctestrun in dist/ios-Debug/Build/Products, found {len(xctestruns)}")
        confirm_first_launch(phone, output, xctestruns[0].parent / "Debug-iphonesimulator/Vapor.app", journey)
        # XCTest prints the failing source location only in the regular log.
        cmd = ["xcodebuild", "-xctestrun", str(xctestruns[0]),
               "-destination", "platform=iOS Simulator,id=" + phone, "-resultBundlePath", str(result),
               "-parallel-testing-enabled", "NO", *suites, "test-without-building"]
        attempt = run_prebuilt(cmd, result, phone, confirmed_layout=journey == "session-layout")
    else:
        cmd = ["xcodebuild", "-quiet", "-onlyUsePackageVersionsFromResolvedFile",
               "-project", "ios/VaporIOS.xcodeproj", "-scheme", "VaporIOS",
               "-destination", "id=" + phone, "-derivedDataPath", "dist/ios-Debug",
               "-resultBundlePath", str(result), "-parallel-testing-enabled", "NO",
               *suites, "ARCHS=arm64",
               "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO", "test"]
        attempt = subprocess.run(cmd, cwd=root)
    if attempt.returncode:
        if result.exists():
            # XCTest does not classify explicit checkpoints as failure attachments.
            # Retain the synthetic run's images with a separate prefix so the last
            # reachable step is visible even when a later assertion fails.
            try:
                exported = subprocess.run(["xcrun", "xcresulttool", "export", "attachments",
                                           "--path", result, "--output-path", images],
                                          timeout=45)
                if exported.returncode == 0:
                    for image in images.iterdir():
                        if image.is_file() and image.suffix.lower() in (".png", ".jpeg", ".jpg"):
                            shutil.copyfile(image, output / ("failed-" + image.name))
            except (OSError, subprocess.TimeoutExpired) as error:
                print("Could not export failure screenshots", error, file=sys.stderr)
            # The attachment exporter logs every skipped test. Keep the actual
            # assertion in the log tail delivered with a failed landing.
            try:
                summary = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "summary",
                                          "--path", result], capture_output=True, text=True, timeout=30)
                if summary.returncode == 0:
                    for failure in json.loads(summary.stdout).get("testFailures", []):
                        print(failure.get("testName"), failure.get("failureText"), file=sys.stderr)
            except (OSError, subprocess.TimeoutExpired, ValueError) as error:
                print("Could not read XCTest failures", error, file=sys.stderr)
            shutil.move(result, output / f"failed-{journey}.xcresult")
        sys.exit(attempt.returncode)
    records = export_checkpoints(result, images)
    if journey in ("ci", "writing", "draft-recovery"):
        for field in ("prompt", "title"):
            label = f"ios-{field}-first-read"
            delayed = sum(a["suggestedHumanReadableName"].startswith(label) for a in records)
            print(f"Draft recovery: {delayed} delayed {field} readings")
    host_capture = os.environ.get("VAPOR_IOS_PREBUILT") == "1"
    for name in checkpoints:
        source = images / checkpoint_attachment(records, name)
        with source.open("rb") as f:
            check_png(f.read(24), name, host_capture=host_capture)
        save_attachment(source, name)
