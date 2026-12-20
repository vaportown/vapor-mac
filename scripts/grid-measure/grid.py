# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""One disposable hosted comparison. Reuse the ordinary optimized XCTest and launcher."""
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import resource
import runpy
import signal
import subprocess
import sys
import tempfile
import time


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PATCH = HERE / "replay.diff"
CHECK = runpy.run_path(str(HERE / "check_receipt.py"))
BASE = "229d626cf487be13f01019f79398ab92fa882505"
REF = "refs/heads/perf/grid-visibility-measure-1220"
TEST = "VaporAppTests.GridReserve/testWhileOpen"
PATHS = {
    "Sources/VaporApp/MainWindow/SessionGridView.swift",
    "Sources/VaporApp/SessionSummaryViewport.swift",
    "Tests/VaporAppTests/Scroll/ReaderDisplayPassTests.swift",
}
# Two opposite process orders for the normal and reversal motions. Keep bitmap and
# assistive traversal separate from the time comparisons.
TRIALS = [
    (name, width, index)
    for index in (0, 1)
    for name in ("reversal", "distance")
    for width in (960, 1280)
] + [(name, 960, 0) for name in ("edit", "summary", "paint", "voice")]


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True, timeout=5).strip()


def digest(path):
    sha = sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            sha.update(block)
    return sha.hexdigest()


def save(path, data):
    with path.open("x") as file:
        json.dump(data, file, allow_nan=False, separators=(",", ":"))
        file.write("\n")


def verify(stage):
    assert os.environ["GITHUB_EVENT_NAME"] == "workflow_dispatch"
    assert os.environ["GITHUB_REF"] == REF
    assert os.environ["GITHUB_REPOSITORY"] == "vaportown/vapor-mac"
    sha = git("rev-parse", "HEAD")
    assert sha == os.environ["SOURCE_SHA"] == os.environ["GITHUB_SHA"]
    # The checkout is shallow. Read the single parent from the commit itself.
    headers = git("cat-file", "commit", "HEAD").split("\n\n", 1)[0]
    assert re.findall(r"^parent ([a-f0-9]{40})$", headers, re.M) == [BASE]
    manifest = json.loads((HERE / "manifest.json").read_bytes())
    assert manifest["base"] == BASE and manifest["patch"] == digest(PATCH)
    assert manifest["files"].keys() == PATHS
    assert set(git("diff", "--name-only", "HEAD").splitlines()) == (PATHS if stage == "after" else set())
    for path, hashes in manifest["files"].items():
        assert not (ROOT / path).is_symlink()
        assert digest(ROOT / path) == hashes[stage]
    return dict(manifest, sha=sha, test=TEST)


def prepare(folder):
    manifest = verify("before")
    options = ["apply", "--unidiff-zero", "--whitespace=error"]
    names = [line.split("\t")[2] for line in git(*options, "--numstat", PATCH).splitlines()]
    assert sorted(names) == sorted(PATHS)
    git(*options, "--check", PATCH)
    git(*options, PATCH)
    assert verify("after") == manifest
    folder.mkdir()
    save(folder / "sources.json", manifest)
    with (folder.parent / "provenance.txt").open("a") as file:
        file.write("Synthetic grid observer compiled in both arms, disabled during the visible reader\n")
        file.write("Instrumentation SHA256 " + manifest["patch"] + "\n")


def executable(products):
    binary = products / "VaporAppTests.xctest/Contents/MacOS/VaporAppTests"
    for path in [binary, products / "VaporAppTests.xctest/Contents/Info.plist",
                 products / "PackageFrameworks/Sparkle.framework/Versions/B/Sparkle",
                 products / "mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"]:
        assert path.is_file() and path.stat().st_size > 0
    assert os.access(binary, os.X_OK)
    return digest(binary)


def environment(home, mode, name, width):
    # Start empty. The shared launcher will reapply its own allowlist as well.
    return dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", DEVELOPER_DIR=os.environ["DEVELOPER_DIR"],
                HOME=home, TMPDIR=home, CFFIXED_USER_HOME=home, LANG="en_US.UTF-8", VAPOR_TASK_ID="",
                VAPOR_MAC_STATE_PATH=home + "/state", VAPOR_MAC_LOG_PATH=home + "/log",
                VAPOR_MAC_MARKS_PATH=home + "/marks", VAPOR_MAC_PENDING_DISPATCHES_PATH=home + "/pending",
                DO_NOT_TRACK="1", VAPOR_TELEMETRY_DISABLED="1", VAPOR_MODELS_DIR=home + "/models",
                VAPOR_GRID_WORK=f"{mode}-{name}-{width}")


def launch(products, env, deadline):
    limit = min(35, deadline - time.monotonic())
    if limit < 1:
        raise TimeoutError()
    # Keep both this launcher and its XCTest child under a single wall deadline.
    with subprocess.Popen([sys.executable, "-IB", "scripts/run-scroll-test.py", products, TEST],
                          cwd=ROOT, env=env, start_new_session=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as child:
        try:
            output = child.communicate(timeout=limit)[0]
        except subprocess.TimeoutExpired:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            child.wait(timeout=3)
            raise TimeoutError() from None
        return child.returncode, output.decode(errors="replace")


def sample(products, binary, folder, index, mode, name, width, deadline):
    filename = f"{index}-{mode}.json"
    status = dict(name=name, width=width, index=index, mode=mode)
    output = ""
    try:
        assert executable(products) == binary
        pressure = int(subprocess.check_output(["/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"],
                                                timeout=4, text=True))
        assert pressure in (1, 2)
        with tempfile.TemporaryDirectory() as home:
            env = environment(home, mode, name, width)
            start = datetime.now(timezone.utc).isoformat()
            before = resource.getrusage(resource.RUSAGE_CHILDREN)
            load = list(os.getloadavg())
            t = time.monotonic()
            code, output = launch(products, env, deadline)
            elapsed = time.monotonic() - t
            after = resource.getrusage(resource.RUSAGE_CHILDREN)
        assert code == 0 and "Executed 1 test, with 0 failures" in output and "testWhileOpen" in output
        receipt = CHECK["validate"](CHECK["decode"](output), mode, name, width)
        process = dict(elapsed=elapsed, user=after.ru_utime - before.ru_utime,
                       kernel=after.ru_stime - before.ru_stime, load=load,
                       finalLoad=list(os.getloadavg()), pressure=pressure)
        receipt.update(binary=binary, process=process, start=start, index=index)
        save(folder / filename, receipt)
        status.update(result="accepted", steps=len(receipt["steps"]))
        return status, receipt["steps"]
    except (AssertionError, ValueError, TypeError, KeyError, OverflowError, RecursionError,
            OSError, subprocess.SubprocessError) as error:
        # Never save or forward the raw output, including on XCTest launch errors.
        status.update(result="rejected", reason=type(error).__name__)
        status["lines"] = sorted(set(re.findall(
            r"ReaderDisplayPassTests\.swift:([0-9]{1,4}): error:", output)))[:12]
        try:
            partial = CHECK["decode"](output)
        except (ValueError, TypeError, AssertionError, OverflowError, RecursionError):
            return status, None
        other = folder.with_name(folder.name + "-incomplete")
        other.mkdir(exist_ok=True)
        save(other / filename, dict(result="incomplete", binary=binary, measurement=partial))
        return status, None


def same_trajectory(a, b):
    if not a or not b or len(a) != len(b):
        return False
    return all(all(x[k] == y[k] for k in ("phase", "positions", "columns", "selected", "visible", "rebound"))
               and all(abs(x[k] - y[k]) <= 1 for k in ("y", "clipY")) for x, y in zip(a, b))


def replay(products, folder):
    deadline = time.monotonic() + 210
    assert verify("after") == json.loads((folder / "sources.json").read_bytes())
    binary = executable(products)
    provenance = (folder.parent / "provenance.txt").read_text()
    assert re.findall(r"^Test binary SHA256 ([0-9a-f]{64})$", provenance, re.M) == [binary]
    statuses = []
    for name, width, index in TRIALS:
        if deadline <= time.monotonic():
            break
        group = folder / f"proxy-{name}-{width}-ci"
        group.mkdir(exist_ok=True)
        modes = ("original", "prior") if (index + int(width == 1280)) % 2 == 0 else ("prior", "original")
        a, b = [sample(products, binary, group, index, mode, name, width, deadline) for mode in modes]
        status = dict(first=a[0], second=b[0], matched=same_trajectory(a[1], b[1]))
        statuses.append(status)
        print(json.dumps(status), flush=True)
    save(folder / "pairs.json", dict(binary=binary, expected=len(TRIALS), pairs=statuses))
    assert len(statuses) == len(TRIALS) and all(row["matched"] for row in statuses)
    assert executable(products) == binary and time.monotonic() <= deadline


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions must be enabled")
    os.umask(0o077)
    folder = Path(os.environ["RUNNER_TEMP"]) / "release-scroll/grid"
    if sys.argv[1:] == ["prepare"]:
        prepare(folder)
    elif len(sys.argv) == 3 and sys.argv[1] == "replay":
        replay(Path(sys.argv[2]).resolve(strict=True), folder)
    else:
        raise SystemExit("Expected prepare or replay and a product directory")
