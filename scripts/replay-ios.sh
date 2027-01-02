#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

# Real iOS screens on a fresh owned simulator, headless via simctl.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${VLINT_WALK_DIR:-$ROOT_DIR/dist/ios-journey}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

mkdir -p "$OUT_DIR"
if [[ "${VAPOR_IOS_PREBUILT:-0}" != "1" ]]; then
    bash "$ROOT_DIR/scripts/check-ios.sh"
fi
APP_PATH="$ROOT_DIR/dist/ios-Debug/Build/Products/Debug-iphonesimulator/Vapor.app"
BUNDLE_ID="town.vapor.ios"
TASK_DEVICE=""
FRAME_TOOLS="$(mktemp -d "${TMPDIR:-/tmp}/vapor-ios-replay.XXXXXX")"

cleanup() {
    task_result=$?
    trap - EXIT INT TERM
    if ! rm -f "$FRAME_TOOLS/check-frame" || ! rmdir "$FRAME_TOOLS"; then
        if [[ "$task_result" -eq 0 ]]; then task_result=1; fi
    fi
    if [[ -n "$TASK_DEVICE" ]]; then
        # A wedged launch can leave CoreSimulator busy for minutes. Keep
        # time for deletion, its verification and the original failure log.
        if ! python3 - "$OUT_DIR/runner.json" "$TASK_DEVICE" "$BUNDLE_ID" <<'PY'
import json, pathlib, re, subprocess, sys, time
record_path = pathlib.Path(sys.argv[1])
record = json.loads(record_path.read_text())
device, bundle = sys.argv[2:]
uuid = r'[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}'
if record.get('ownedSimulator') != device or not re.fullmatch(uuid, device):
    sys.exit('Cleanup requires the task-owned simulator UUID.')

def control(action, timeout, *args):
    start = time.monotonic()
    print(f'Cleanup {action} (up to {timeout}s)', file=sys.stderr, flush=True)
    try:
        result = subprocess.run(['xcrun', 'simctl', action, *args],
                                capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        print(f'Cleanup {action} timed out.', file=sys.stderr)
    except OSError as error:
        print(f'Cleanup {action} failed. {error}', file=sys.stderr)
    else:
        print(f'Cleanup {action} exited {result.returncode} in {time.monotonic() - start:.1f}s.', file=sys.stderr)
        if result.returncode == 0:
            return result.stdout
        if action in ('delete', 'list'):
            print(result.stderr.decode(errors='replace').strip(), file=sys.stderr)

# The app or device may already be stopped. Deletion and proof are mandatory.
control('terminate', 12, device, bundle)
control('shutdown', 30, device)
deleted = control('delete', 60, device) is not None
inventory = control('list', 18, 'devices', '-j')
try:
    groups = json.loads(inventory)['devices']
    removed = deleted and all(isinstance(group, list) and all(
        re.fullmatch(uuid, row['udid']) and row['udid'].lower() != device.lower() for row in group
    ) for group in groups.values())
except (ValueError, TypeError, KeyError, AttributeError):
    removed = False
record['cleanup'] = {'ownedSimulatorRemoved': removed}
record_path.write_text(json.dumps(record, indent=2) + '\n')
if not removed:
    sys.exit('Could not verify deletion of the task-owned simulator.')
PY
        then
            if [[ "$task_result" -eq 0 ]]; then task_result=1; fi
        fi
    fi
    exit "$task_result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A cold compiler and Metal discovery can consume minutes on each hosted
# simulator. The prebuilt path only runs tests and validates their images.
if [[ "${VAPOR_IOS_PREBUILT:-0}" == "1" ]]; then
    export VAPOR_IOS_FRAME_CHECK="$ROOT_DIR/dist/ios-Debug/Build/check-frame"
    [[ -x "$VAPOR_IOS_FRAME_CHECK" ]] || { echo "Missing prebuilt iOS frame checker." >&2; exit 1; }
else
    export VAPOR_IOS_FRAME_CHECK="$FRAME_TOOLS/check-frame"
    xcrun --sdk macosx swiftc -warnings-as-errors "$ROOT_DIR/ios/Journeys/CheckFrame.swift" -o "$VAPOR_IOS_FRAME_CHECK"
fi

run_ios_tests() {
    if [[ "${VAPOR_IOS_PREBUILT:-0}" != "1" ]]; then
        # Local xcodebuild test compiles sources in a new shell.
        source "$ROOT_DIR/scripts/apple-toolchain.sh"
    fi
    python3 "$ROOT_DIR/scripts/replay-ios-share.py" "$TASK_DEVICE" "$OUT_DIR" "$1"
}

# Keep the phone fixtures on phones. The tablet replay must have a real
# iPad window even when a newer runtime only supports a phone.
if [[ "${1:-}" == "ipad-home" ]]; then
    export VAPOR_IOS_REPLAY_FAMILY=iPad
else
    export VAPOR_IOS_REPLAY_FAMILY=iPhone
fi

# Inventory, creation and boot share one six-minute deadline. The app's
# first launch and the overall CI job have their own fixed limits.
TASK_DEVICE="$(python3 - "$OUT_DIR/runner.json" <<'PY'
import json, os, pathlib, re, subprocess, sys, time
deadline = time.monotonic() + 360

def capture(action, *args):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        sys.exit(f'No simulator setup time left for {action}.')
    print(f'Simulator setup {action} {args[0]} (up to {remaining:.1f}s)', file=sys.stderr)
    return subprocess.check_output(['xcrun', 'simctl', action, *args], timeout=remaining)

def inventory(kind):
    return json.loads(capture('list', kind, '-j'))[kind]

runtimes = [r for r in inventory('runtimes') if r.get('isAvailable') and '.iOS-' in r['identifier']]
if not runtimes:
    sys.exit('No available iOS simulator runtime; provision one on the dedicated runner.')
types = inventory('devicetypes')
parse = lambda v: tuple((list(map(int, re.findall(r'\d+', v))) + [0, 0, 0])[:3])
family = os.environ.get('VAPOR_IOS_REPLAY_FAMILY', 'iPhone')
if family not in ('iPhone', 'iPad'):
    sys.exit('Unknown simulator family.')
# Match the build SDK even when the runner adds a newer runtime.
sdk = os.environ.get('VAPOR_IOS_SIMULATOR_SDK')
if sdk is not None:
    if not re.fullmatch(r'\d+\.\d+(?:\.\d+)?', sdk):
        sys.exit('Expected an iOS simulator SDK version.')
    target = parse(sdk)[:2]
    runtimes = [r for r in runtimes if parse(r['version'])[:2] == target]
    if not runtimes:
        sys.exit(f'No supported {family} runtime for iOS {target[0]}.{target[1]} (simulator SDK {sdk}).')
preferred = {'iPhone 16': 4, 'iPhone 17': 3, 'iPhone 16 Pro': 2, 'iPhone 15': 1}
if family == 'iPad':
    preferred = {'iPad Pro 11-inch (M5)': 4, 'iPad Pro 11-inch (M4)': 3, 'iPad Air 11-inch (M3)': 2}
# Xcode 27 can list a model-specific image alongside the general image
# for the same iOS version. Rank pairs only after checking each image.
pairs = []
for runtime in runtimes:
    version = parse(runtime['version'])
    supported = {d['identifier'] for d in runtime.get('supportedDeviceTypes', types)}
    for model in types:
        if not model['name'].startswith(family) or model['identifier'] not in supported:
            continue
        if family == 'iPad' and 'mini' in model['name'].lower():
            continue
        if (parse(model.get('minRuntimeVersionString', '0')) <= version
                <= parse(model.get('maxRuntimeVersionString', '65535.255.255'))):
            pairs.append((runtime, model))
if not pairs:
    sys.exit(f'No supported {family} simulator device type on the dedicated runner.')
runtime, device_type = max(pairs, key=lambda pair: (
    parse(pair[0]['version']), preferred.get(pair[1]['name'], 0)))
record = {'runtime': runtime['identifier'], 'runtimeVersion': runtime['version'],
          'deviceType': device_type['identifier'], 'deviceName': device_type['name'], 'previewBuild': 'Debug',
          'liveAPNsQualified': False}
print(f"Selected {record['deviceName']} on {record['runtime']}.", file=sys.stderr)
name = f'Vapor visual {int(time.time())}-{os.getpid()}'
device = capture('create', name, record['deviceType'], record['runtime']).decode().strip()
if not re.fullmatch(r'[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}', device):
    sys.exit('simctl did not return an owned simulator UUID.')
record.update(ownedSimulator=device, setupDeadline=deadline)
pathlib.Path(sys.argv[1]).write_text(json.dumps(record, indent=2) + '\n')
print(device)
PY
)"
# Publish the UUID to the EXIT trap before booting.
python3 "$ROOT_DIR/scripts/quiet-ios-simulator.py" "$TASK_DEVICE"
python3 - "$OUT_DIR/runner.json" "$TASK_DEVICE" <<'PY'
import json, pathlib, subprocess, sys, time
path = pathlib.Path(sys.argv[1])
record = json.loads(path.read_text())
device = sys.argv[2]
if device != record['ownedSimulator']:
    sys.exit('Setup needs the task-owned simulator.')
deadline = record.pop('setupDeadline')
setup_limit = deadline + 120
path.write_text(json.dumps(record, indent=2) + '\n')

def control(action, *args):
    global deadline
    now = time.monotonic()
    if now >= deadline:
        sys.exit(f'No simulator setup time left for {action}.')
    # The first status override alone can take 110s after a cold migration.
    # Both overrides share the remaining reserve with a boot status recheck.
    # No setup step can exceed eight minutes from inventory.
    if action in ('status_bar', 'spawn'):
        deadline = min(setup_limit, max(deadline, now + 120))
    remaining = deadline - now
    print(f'Simulator setup {action} (up to {remaining:.1f}s)', flush=True)
    subprocess.run(['xcrun', 'simctl', action, device, *args], timeout=remaining, check=True)

control('boot')
try:
    control('bootstatus', '-b')
except subprocess.TimeoutExpired:
    # A cold simulator can finish booting while its status client stalls.
    # Reattach without -b only after the full wait and a fresh inventory.
    # Never create or reboot a device, or borrow the last minute of setup.
    now = time.monotonic()
    cutoff = setup_limit - 60
    if now < deadline or now >= cutoff:
        raise
    inventory = subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', '-j'],
                                        timeout=min(15, cutoff - now))
    devices = json.loads(inventory)['devices'].get(record['runtime'], [])
    matches = [d for d in devices if d.get('udid') == device]
    if (len(matches) != 1 or matches[0].get('isAvailable') is not True
            or matches[0].get('state') != 'Booted' or time.monotonic() >= cutoff):
        raise
    print('::warning::The owned simulator is booted. Rechecking readiness once.', flush=True)
    deadline = cutoff
    control('bootstatus')
control('status_bar', 'override', '--time', '9:41', '--batteryState', 'charged', '--batteryLevel', '100')
# Mark the slide-to-type introduction seen before the first editor appears.
control('spawn', 'defaults', 'write', 'com.apple.keyboard.preferences', 'DidShowContinuousPathIntroduction', '-bool', 'true')
PY
python3 "$ROOT_DIR/scripts/quiet-ios-simulator.py" "$TASK_DEVICE" --check
if [[ "${1:-}" == "writing" || "${1:-}" == "ipad-home" || "${1:-}" == "composer-history" || "${1:-}" == "draft-recovery" || "${1:-}" == "share" || "${1:-}" == "share-text" || "${1:-}" == "access" || "${1:-}" == "host-access" || "${1:-}" == "session-media" || "${1:-}" == "session-details" || "${1:-}" == "session-layout" || "${1:-}" == "session-actions" ]]; then
    run_ios_tests "$1"
    exit 0
fi
# simctl can stop responding after a successful boot. Bound the static
# preview calls as well as the XCTest setup and the EXIT trap.
preview_control() {
    python3 -IB - "$OUT_DIR/runner.json" "$@" <<'PY'
import json, os, re, subprocess, sys, time
from pathlib import Path
receipt, timeout, *arguments = sys.argv[1:]
action = arguments[0]
lookup = action == "get_app_container"
stopping = action == "terminate" and len(arguments) == 5
if stopping:
    *arguments, checkpoint, pair = arguments
command = ["xcrun", "simctl", *arguments]
if lookup or action == "terminate":
    owner = Path(receipt).read_bytes()
    record = json.loads(owner)
    device = record.get("ownedSimulator", "")
    expected = [action, device, "town.vapor.ios"] + (["data"] if lookup else [])
    if (record.get("previewBuild") != "Debug" or arguments != expected
            or not re.fullmatch(r"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}", device)):
        sys.exit(f"{action} requires the task-owned preview simulator.")

def running():
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True

def unchanged():
    if (Path(receipt).read_bytes() != owner or source.is_symlink() or saved.is_symlink()
            or not os.path.samestat(source.lstat(), stamp) or source.stat().st_mtime_ns != stamp.st_mtime_ns
            or source.read_bytes() != data or saved.read_bytes() != data):
        sys.exit("The captured preview or simulator changed while stopping.")

if stopping:
    # Only the previous, verified frame can identify the process we are stopping.
    if not re.fullmatch("[a-z0-9-]+:[a-z0-9-]+", pair):
        sys.exit("Invalid previous preview.")
    scenario, name = pair.split(":")
    source = Path(checkpoint)
    saved = Path(receipt).with_name(name + ".json")
    stamp = source.lstat()
    data = saved.read_bytes()
    prior = json.loads(data)
    pid = prior.get("processIdentifier")
    unchanged()
    if (prior.get("scenario") != scenario or prior.get("passed") is not True
            or type(prior.get("networkAttempts")) is not int or prior["networkAttempts"] != 0
            or prior.get("keychainLoaded") is not False or prior.get("pushRegistrationRequested") is not False
            or type(pid) is not int or not 1 < pid <= 2**31 - 1 or not running()):
        sys.exit("The captured preview must still be running before termination.")

def remaining():
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        sys.exit("Simulator preview termination could not be verified within 120s.")
    return seconds

def confirm_stopped():
    def query(*args):
        return subprocess.run(["xcrun", "simctl", *args], text=True, capture_output=True,
                              timeout=min(30, remaining()), check=True).stdout

    devices = json.loads(query("list", "devices", "-j"))["devices"][record["runtime"]]
    matches = [row for row in devices if row.get("udid") == device]
    if len(matches) != 1 or matches[0].get("state") != "Booted" or matches[0].get("isAvailable") is not True:
        sys.exit("Could not confirm the booted preview simulator.")
    paths = query("get_app_container", device, "town.vapor.ios", "data").splitlines()
    if (len(paths) != 1 or not Path(paths[0]).is_absolute()
            or source.resolve() != Path(paths[0]).resolve() / "Documents/preview-checkpoint.json" or running()):
        sys.exit("Could not verify termination of the captured preview.")
    unchanged()
    remaining()
    print("::warning::Verified the captured preview stopped after a timeout.", file=sys.stderr, flush=True)

def after_timeout(options):
    # Never repeat an install or launch.
    if not lookup and action != "terminate":
        sys.exit(f"Simulator preview {action} timed out after {timeout}s.")
    if stopping:
        # simctl can lose its reply after terminating the app. Don't repeat
        # the request if that exact process has already exited.
        unchanged()
        if not running():
            confirm_stopped()
            return
        options = {"stderr": subprocess.PIPE, "text": True}
    print(f"::warning::Simulator preview {action} timed out. Retrying once.", file=sys.stderr, flush=True)
    try:
        # In run 53294588276 a 45s retry expired with the preview
        # still alive. Keep a single retry and leave 30s for readback.
        retry = min(90, remaining()) if stopping else 60
        result = subprocess.run(command, timeout=retry, check=True, **options)
    except subprocess.TimeoutExpired:
        if stopping:
            unchanged()
            if not running():
                confirm_stopped()
                return
        sys.exit(f"Simulator preview {action} timed out again after {retry:g}s.")
    except subprocess.CalledProcessError as error:
        if not stopping:
            raise
        print(error.stderr, file=sys.stderr)
        if (error.returncode != 3 or "domain=NSPOSIXErrorDomain, code=3)" not in error.stderr
                or "Simulator device failed to terminate town.vapor.ios." not in error.stderr.splitlines()
                or "found nothing to terminate" not in error.stderr.splitlines() or running()):
            raise
        confirm_stopped()
    else:
        if stopping:
            # Keep readback outside the retry handlers. A failed inventory
            # or container query is never a second termination result.
            unchanged()
            confirm_stopped()
        return result

# A timed-out client may have written part of the path. Only emit a
# complete result from a successful query of the same installed app.
options = {"stdout": subprocess.PIPE, "text": True} if lookup else {}
try:
    result = subprocess.run(command, timeout=int(timeout), check=True, **options)
except subprocess.TimeoutExpired:
    deadline = time.monotonic() + (120 if stopping else 60)
    result = after_timeout(options)
if lookup:
    paths = result.stdout.splitlines()
    if len(paths) != 1 or not Path(paths[0]).is_absolute() or "\0" in paths[0]:
        sys.exit("Unexpected simulator container path.")
    print(paths[0])
PY
}
preview_control 120 install "$TASK_DEVICE" "$APP_PATH"
APP_DATA="$(preview_control 120 get_app_container "$TASK_DEVICE" "$BUNDLE_ID" data)"
CHECKPOINT="$APP_DATA/Documents/preview-checkpoint.json"
FORUM_FIXTURE="$APP_DATA/Documents/journey-forum.sqlite"

for pair in \
    'onboarding:01-ios-onboarding' \
    'tasks:02-ios-multi-host-tasks' \
    'no-macs:02a-ios-no-macs' \
    'offline-mac:02b-ios-offline-mac' \
    'empty-sessions:02c-ios-empty-sessions' \
    'empty-pool:03a-ios-empty-pool' \
    'apps-empty:ios-apps-empty' \
    'apps-items:ios-apps-items' \
    'apps-design:ios-apps-design' \
    'apps-share:ios-apps-share' \
    'session-detail:07-ios-session-detail' \
    'terminal-detail:07a-ios-terminal-detail' \
    'voice-composer:08-ios-voice-composer' \
    'composer-keyboard:09-ios-composer-keyboard' \
    'transcript-document:09a-ios-transcript-document' \
    'offline-forum-prepare:09b-ios-offline-forum-prepare' \
    'offline-forum-edit:10-ios-offline-forum-edit' \
    'offline-forum-reopened:11-ios-offline-forum-reopened' \
    'mission-detail:12-ios-mission-detail' \
    'mission-recovery:13-ios-mission-recovery' \
    'mission-pool-update:14-ios-mission-pool-update' \
    'mission-answer-received:15-ios-mission-answer-received' \
    'mission-pass-fuel:19-ios-mission-pass-fuel' \
    'mission-brief:20-ios-mission-brief' \
    'mission-schedule:ios-mission-schedule' \
    'mission-question:ios-mission-question' \
    'mission-chat-unconfirmed:ios-mission-unconfirmed' \
    'mission-next-question:ios-mission-next' \
    'pool:03-ios-selected-host-pool' \
    'subscription-expired:04-ios-subscription-recovery' \
    'auth-expired:05-ios-sign-in-recovery' \
    'device-approval:06-ios-device-approval'; do
    scenario="${pair%%:*}"
    checkpoint_name="${pair#*:}"
    if [[ "$scenario" != onboarding ]]; then
        preview_control 30 terminate "$TASK_DEVICE" "$BUNDLE_ID" "$CHECKPOINT" "$previous_pair"
        rm -f "$CHECKPOINT"
    fi
    # Let the SDK initialize a fresh replica and its companion file together.
    # On a first open it correctly discards any pre-existing sync timestamp.
    if [[ "$scenario" == offline-forum-prepare ]]; then
        python3 -c 'import sys; open(sys.argv[1], "xb").close()' "$FORUM_FIXTURE"
    elif [[ "$scenario" == offline-forum-edit ]]; then
        # Only this disposable simulator fixture models a completed first pull.
        python3 - "$FORUM_FIXTURE" <<'PYSEED'
import sqlite3, sys
from contextlib import closing
from pathlib import Path
with closing(sqlite3.connect(Path(sys.argv[1]).as_uri() + "?mode=rw", uri=True)) as db, db:
    db.execute("INSERT INTO _vapor_meta(key, value) VALUES ('paired_last_sync', '1765000600')")
PYSEED
    fi
    # Keep the first launch and its fresh signed-out receipt on one clock.
    launch=""
    if [[ "$scenario" != onboarding ]]; then
        launch="$(SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO="$scenario" \
            preview_control 120 launch "$TASK_DEVICE" "$BUNDLE_ID")"
        printf '%s\n' "$launch"
    fi
    python3 -IB - "$CHECKPOINT" "$OUT_DIR/$checkpoint_name.json" "$scenario" "$TASK_DEVICE" "$BUNDLE_ID" "$launch" <<'PY'
from pathlib import Path
import json, os, re, subprocess, sys, tempfile, time
source, dest = map(Path, sys.argv[1:3])
scenario = sys.argv[3]

def validate(data):
    d = json.loads(data)
    assert d['scenario'] == scenario, d
    assert d['passed'] is True, d
    assert type(d['networkAttempts']) is int and d['networkAttempts'] == 0, d
    assert d['keychainLoaded'] is False and d['pushRegistrationRequested'] is False, d
    return d

# A delayed simulator can acknowledge launch before the saved login list
# appears. Only a stateless, still-running preview may take the extra time.
# Identify the process at launch, at 60 seconds and again after its receipt.
def identity(pid, deadline=None):
    timeout = 5 if deadline is None else min(5, deadline - time.monotonic())
    if not pid or pid <= 1 or timeout <= 0:
        return None
    try:
        result = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", "lstart=", "-o", "comm="],
                                timeout=timeout, capture_output=True, text=True, check=True,
                                env=dict(os.environ, LC_ALL="C"))
    except (OSError, subprocess.SubprocessError):
        return None
    fields = result.stdout.strip().split(None, 5)
    if len(fields) != 6 or not Path(fields[-1]).is_absolute():
        return None
    return fields[:5], Path(fields[-1]).resolve()

def container(kind, deadline):
    remaining = min(15, deadline - time.monotonic())
    if remaining <= 0:
        sys.exit(f"No time left to verify the {scenario} container.")
    response = subprocess.run(["xcrun", "simctl", "get_app_container", device, bundle, kind],
                              capture_output=True, text=True, timeout=remaining, check=True)
    path = Path(response.stdout.strip())
    if not path.is_absolute():
        sys.exit("Unexpected simulator container path.")
    return path.resolve()

def slow_preview(pid, original, deadline):
    def current():
        record = json.loads((dest.parent / "runner.json").read_text())
        return (record.get("ownedSimulator") == device and record.get("previewBuild") == "Debug"
                and bundle == "town.vapor.ios" and original and identity(pid, deadline) == original)

    if not current():
        sys.exit(f"Cannot confirm the original live {scenario} process after 60 seconds.")

    # One read across both paths can stall. Keep the same launch and
    # deadline, even if its checkpoint arrives during the lookup.
    retried = False

    def lookup(kind):
        nonlocal retried
        try:
            return container(kind, deadline)
        except subprocess.TimeoutExpired:
            if retried:
                raise
            if not current():
                sys.exit(f"Lost the original live {scenario} process during the {kind} lookup.")
            retried = True
            print(f"::warning::Rechecking the {scenario} {kind} container for process {pid}.", flush=True)
            return container(kind, deadline)

    if (source.resolve() != lookup("data") / "Documents/preview-checkpoint.json"
            or original[1] != lookup("app") / "Vapor"):
        sys.exit(f"The {scenario} process or container changed.")
    print(f"::warning::No {scenario} checkpoint after 60s. Waiting for the same process {pid} (120s maximum).",
          flush=True)
    while not source.is_file():
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            sys.exit(f"No {scenario} checkpoint from process {pid} after 120s.")
        time.sleep(min(0.2, remaining))
    if source.is_symlink() or time.monotonic() > deadline or source.stat().st_mtime_ns < started_ns:
        sys.exit(f"Stale or late {scenario} checkpoint.")
    proof = source.read_bytes()
    checkpoint_pid = validate(proof).get("processIdentifier")
    if (type(checkpoint_pid) is not int or checkpoint_pid != pid or not current()
            or source.read_bytes() != proof or time.monotonic() > deadline):
        sys.exit(f"The {scenario} receipt did not come from the original live process.")
    return proof

def launch_onboarding():
    runner = dest.parent / "runner.json"
    record = json.loads(runner.read_bytes())
    if (record.get("ownedSimulator") != device or record.get("previewBuild") != "Debug"
            or not re.fullmatch(r"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}", device)
            or bundle != "town.vapor.ios"):
        sys.exit("First preview requires the task-owned Debug simulator.")
    home = source.parent.parent.resolve()
    expected = home / "Documents/preview-checkpoint.json"
    if not source.is_absolute() or source.resolve() != expected or source.exists() or source.is_symlink():
        sys.exit("Expected a fresh onboarding checkpoint path.")

    # Share the existing 120s launch and 120s checkpoint allowances. A
    # successful acknowledgement still leaves at most 120s for the app.
    print("First preview: launching onboarding (240s including checkpoint)", flush=True)
    deadline = start + 240
    launch_ns = time.time_ns()
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        sys.exit("No time left to launch onboarding.")
    try:
        launched = subprocess.run(["xcrun", "simctl", "launch", device, bundle], check=True,
                                  timeout=remaining, stdout=subprocess.PIPE, text=True,
                                  env=dict(os.environ, SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO=scenario))
    except subprocess.TimeoutExpired as error:
        # No second launch and no waiting for a missing or late receipt.
        if time.monotonic() < deadline or not source.is_file():
            raise
        acknowledgement = error.stdout or b""
        if isinstance(acknowledgement, bytes):
            acknowledgement = acknowledgement.decode()
        timed_out = True
    else:
        timed_out = False
        acknowledgement = launched.stdout
        acknowledged = time.monotonic()
        deadline = min(deadline, acknowledged + 120)
    match = re.fullmatch(re.escape(bundle) + r": ([1-9][0-9]{0,9})", acknowledgement.strip())
    if not match and (not timed_out or acknowledgement.strip()):
        sys.exit("Unexpected onboarding launch acknowledgement.")
    pid = int(match[1]) if match else None
    delayed = None
    if not timed_out:
        original = identity(pid, deadline)
        while not source.is_file() and time.monotonic() < acknowledged + 60:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                sys.exit("No onboarding checkpoint within the first launch deadline.")
            time.sleep(min(0.2, remaining))
        if not source.is_file():
            delayed = slow_preview(pid, original, deadline)
        if time.monotonic() > deadline:
            sys.exit("Onboarding exceeded the first launch deadline.")
    end_ns = started_ns + int((deadline - start) * 1_000_000_000)
    stamp = source.lstat()
    if (not source.is_file() or source.is_symlink() or source.resolve() != expected or stamp.st_nlink != 1
            or not launch_ns <= stamp.st_mtime_ns <= end_ns):
        sys.exit("Stale, late or misplaced onboarding checkpoint.")
    proof = source.read_bytes()
    if delayed is not None and delayed != proof:
        sys.exit("Onboarding checkpoint changed after verification.")
    result = validate(proof)
    reported = result.get("processIdentifier")
    if (result.get("signedIn") is not False or result.get("hasError") is not False
            or type(result.get("accountCount")) is not int or result["accountCount"] != 0
            or type(reported) is not int or not 1 < reported <= 2**31 - 1
            or (pid is not None and pid != reported)):
        sys.exit("Expected signed-out onboarding from the launched process.")
    if timed_out:
        # Only verify an already-present receipt. A PID alone could belong
        # to another simulator, an earlier launch or a replaced process.
        verification = time.monotonic() + 45
        inventory = subprocess.run(["xcrun", "simctl", "list", "devices", "-j"],
                                   capture_output=True, timeout=15, check=True)
        devices = json.loads(inventory.stdout)["devices"].get(record["runtime"], [])
        matches = [row for row in devices if row.get("udid") == device]
        if len(matches) != 1 or matches[0].get("state") != "Booted" or matches[0].get("isAvailable") is not True:
            sys.exit("Could not confirm the booted onboarding simulator.")
        current = identity(reported, verification)
        if (not current or container("data", verification) != home
                or current[1] != container("app", verification) / "Vapor"
                or identity(reported, verification) != current or time.monotonic() > verification
                or source.is_symlink() or source.resolve() != expected
                or not os.path.samestat(source.lstat(), stamp) or source.stat().st_mtime_ns != stamp.st_mtime_ns
                or source.read_bytes() != proof):
            sys.exit("Onboarding receipt no longer matches the live simulator app.")
        launched_at = time.mktime(time.strptime(" ".join(current[0]), "%a %b %d %H:%M:%S %Y"))
        if not launch_ns // 10**9 <= launched_at <= stamp.st_mtime_ns // 10**9:
            sys.exit("Onboarding process started outside the launch window.")
        print("::warning::Launch acknowledgement timed out. Verified the timely signed-out onboarding checkpoint.", flush=True)
        record["firstLaunchAcknowledgementTimedOut"] = True
        runner.write_text(json.dumps(record, indent=2) + "\n")
    return proof

# On a busy runner the stateless Apps preview can still be running without
# a checkpoint after a minute. Allow one fresh launch of that fixture.
# A crash, an assertion, or a missing stateful checkpoint always fails.
device, bundle = sys.argv[4:6]
start = time.monotonic()
started_ns = time.time_ns()
stateless = scenario in {"onboarding", "tasks", "no-macs", "offline-mac", "empty-sessions", "empty-pool", "pool"}
proof = launch_onboarding() if scenario == "onboarding" else None
if stateless and proof is None:
    match = re.fullmatch(re.escape(bundle) + r": ([1-9][0-9]{0,9})", sys.argv[6])
    pid = int(match[1]) if match else None
    original = identity(pid)
for attempt in range(2):
    if proof is not None:
        break
    deadline = (start if stateless else time.monotonic()) + 60
    while not source.is_file() and time.monotonic() < deadline:
        time.sleep(0.2)
    if source.is_file():
        break
    if stateless:
        proof = slow_preview(pid, original, start + 120)
        break
    if attempt or scenario not in {"apps-empty", "apps-items", "apps-design", "apps-share"}:
        sys.exit(f"No iOS app checkpoint for {scenario} after {attempt + 1} launch(es)")
    print(f"::warning::No checkpoint for {scenario} after 60 seconds. Relaunching the fixture once.")
    subprocess.run(["xcrun", "simctl", "terminate", device, bundle], check=True, timeout=30)
    if source.is_file():
        # The app can finish while simctl is stopping it. Fail on a bad
        # result, then require a new checkpoint from the app we capture.
        validate(source.read_bytes())
        source.unlink()
    subprocess.run(["xcrun", "simctl", "launch", device, bundle], check=True, timeout=30,
                   env=dict(os.environ, SIMCTL_CHILD_VAPOR_IOS_PREVIEW_SCENARIO=scenario))
data = proof if proof is not None else source.read_bytes()
dest.write_bytes(data)
d = validate(data)
elapsed = time.monotonic() - start
if elapsed > 5:
    print(f"Waited {elapsed:.1f}s for {scenario}")
print('Verified iOS projection:', d['scenario'], flush=True)
if scenario == "offline-forum-prepare":
    sys.exit(0)  # Database setup only. Capture the actual edit and reopen below.

# SwiftUI can publish the checkpoint before the simulator draws its first frame.
# A first capture timeout is the signal to extend the single retry. Time to
# the app checkpoint does not predict whether simctl can read the display.
# Never repeat the action or accept an unfinished file from the timed out call.
image = dest.with_suffix(".png")
with tempfile.TemporaryDirectory(dir=dest.parent) as scratch:
    stalled = False
    retried_validation = False
    capture_timeout = 20
    # Run 52228410949 exhausted both 20s and 90s on apps-empty.
    # Only the fresh capture after a timeout gets the longer deadline.
    capture_retry_timeout = 120
    validation_retry_timeout = 90
    blank_delay = 0.4
    for frame in range(8):
        candidate = Path(scratch, f"screen-{frame}.png")
        try:
            subprocess.run(["xcrun", "simctl", "io", device, "screenshot", candidate],
                           check=True, timeout=capture_timeout)
        except subprocess.TimeoutExpired:
            if stalled or frame == 7:
                sys.exit(f"Simulator screenshot timed out for {scenario} on capture {frame + 1} after {capture_timeout}s")
            print(f"::warning::Simulator screenshot timed out for {scenario}. Retrying only the capture for up to {capture_retry_timeout}s.", flush=True)
            stalled = True
            capture_timeout = capture_retry_timeout
            continue
        capture_timeout = 20
        # A busy runner can stall the local decoder after capture succeeded.
        # Reopen that exact file at byte zero. Never relaunch or recapture on
        # a validator timeout, and never retry an invalid image.
        # On the first frame, starting ImageIO has outlasted both 10s and
        # 30s. Bound the decoder retry separately from the simulator.
        for deadline in (10, validation_retry_timeout):
            try:
                with candidate.open("rb") as png:
                    code = subprocess.run([os.environ["VAPOR_IOS_FRAME_CHECK"]], stdin=png, timeout=deadline).returncode
                break
            except subprocess.TimeoutExpired:
                if retried_validation:
                    # Preserve the bytes for diagnosis, never as a passing checkpoint.
                    candidate.replace(image.with_name("failed-" + image.name))
                    sys.exit(f"Frame validation timed out for {scenario} on capture {frame + 1} after {deadline}s")
                retried_validation = True
                print(f"::warning::Frame validation stalled for {scenario}. Checking the same capture again.", flush=True)
        if code == 0:
            if stalled and (source.is_symlink() or source.read_bytes() != data or dest.read_bytes() != data):
                sys.exit(f"Preview checkpoint changed while retrying the screenshot for {scenario}.")
            candidate.replace(image)
            if frame:
                print(f"First visible frame for {scenario} on capture {frame + 1}")
            break
        if code != 75 or frame == 7:
            candidate.replace(image.with_name("failed-" + image.name))
        if code != 75:
            sys.exit(f"Could not verify the iPhone screenshot for {scenario} (exit {code})")
        if frame < 7:
            # On a busy simulator all eight captures can see only the status bar.
            # Give the first draw up to 18s of backoff, only after blank frames.
            time.sleep(blank_delay)
            blank_delay = min(4, blank_delay * 2)
    else:
        sys.exit(f"Blank iPhone screenshot for {scenario} after eight captures")
PY
    previous_pair="$pair"
done
echo "iOS preview checkpoints verified; live push delivery remains unqualified."
if [[ "${1:-}" == "ci" ]]; then
    run_ios_tests ci
fi
