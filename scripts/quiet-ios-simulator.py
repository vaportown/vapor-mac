#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Keep services the iPhone journeys never use from starting in a new simulator.

quiet-ios-simulator.py DEVICE          write the list, before the first boot
quiet-ios-simulator.py DEVICE --check  warn if the booted simulator ignored it

On the three CPUs of a standard runner, taps, screenshots, and launches stalled. With every
service on, 6 of 44 journeys failed there (six CI runs, December 28 and 29, 2026). With this
list, 1 of 45 failed (runs 52577804473 and 52605333886, December 29, 2026).
"""
import plistlib
import re
import subprocess
import sys
from pathlib import Path

# The simulator's launchd reads this file when it starts. That is a detail of CoreSimulator,
# so --check looks whether it still holds. In iOS 27.2 `simctl boot --disabledJob` writes the
# same file under /private/tmp, where nothing reads it.
ROOT = Path("/private/var/tmp")

# Labels from the runtime's LaunchDaemons and LaunchAgents, without "com.apple.". launchd skips
# a label that a runtime doesn't have. The journeys use SpringBoard, notifications, the keyboard,
# and sharing. The app can also ask for contacts, calendars, photos, and location, so their
# services stay on too.
#
# chronod matters most. It runs widgets, Live Activities, and controls, and the app has none. With
# chronod running and the other 66 off, 14 of 45 journeys failed (runs 52600902351 and
# 52605333886). A list of only chronod is untested.
OFF = """
    assistantd assistant_service assistant_cdmd siriactionsd siriinferenced siriknowledged sirittsd
    intelligencecontextd intelligenceflowd intelligenceplatformd intelligencetasksd knowledgeconstructiond
    suggestd proactiveeventtrackerd spotlightknowledged spotlightknowledged.updater searchtoold hybridsearchd
    parsecd parsec-fbf modelcatalogd triald translationd
    healthd healthappd healthcontentd healtheventsd healthrecordsd finhealthd fitnesscoachingd
    fitnessintelligenced activitysharingd
    Maps.geocorrectiond Maps.mapspushd Maps.mapssyncd maps.destinationd weatherd newsd homed tipsd
    email.maild icloudmailagent cloudphotod cloudphotod.sync photoanalysisd mediaanalysisd mediaanalysisd.service
    amsaccountsd amsengagementd amsondevicestoraged itunesstored itunescloudd bookdatastored gamed gamesaved
    ScreenTimeAgent ScreenTimeSettingsAgent UsageTrackingAgent FamilyControlsAgent familycircled familynotification
    managedappdistributiond devicemanagementclient.managedappsd remotemanagementd
    chronod apsd syslogd
""".split()


def write(device, root=ROOT):
    folder = root / f"com.apple.CoreSimulator.SimDevice.{device}"
    folder.mkdir(mode=0o700, exist_ok=True)
    with open(folder / "disabled.plist", "wb") as file:
        plistlib.dump({f"com.apple.{label}": True for label in OFF}, file)


def check(device):
    """Warn, and never fail: a journey can pass with every service on, only less often.

    It finds a service by its program. A few run a program with another name and go unseen.
    """
    try:
        # A command line can hold bytes that aren't UTF-8.
        listing = subprocess.run(["ps", "-axwwo", "pid=,ppid=,command="], capture_output=True,
                                 text=True, errors="replace", timeout=30, check=True).stdout
    except (OSError, subprocess.SubprocessError) as error:
        print(f"::warning::Couldn't read which services the simulator runs: {error}", flush=True)
        return
    rows = [row for row in (line.split(None, 2) for line in listing.splitlines()) if len(row) == 3]
    # Every service is a child of the simulator's own launchd, which names the device.
    parents = {pid for pid, _, command in rows if "launchd_sim" in command and device in command}
    programs = {found[1] for _, parent, command in rows if parent in parents
                and (found := re.search(r"/RuntimeRoot/(?:\S*/)?(\S+)", command))}
    running = sorted(programs & {label.rsplit(".", 1)[-1] for label in OFF})
    if not programs:
        print("::warning::Couldn't find the simulator's services in the process list.", flush=True)
    elif running:
        print(f"::warning::The simulator runs {len(running)} services that the list switches off: {' '.join(running)}", flush=True)
    else:
        print(f"The simulator runs none of the {len(OFF)} services on the list.", flush=True)


if __name__ == "__main__":
    device, *options = sys.argv[1:] or [""]
    if not re.fullmatch(r"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}", device) or options not in ([], ["--check"]):
        sys.exit("Expected the UUID of a simulator, and --check or nothing after it.")
    check(device) if options else write(device)
