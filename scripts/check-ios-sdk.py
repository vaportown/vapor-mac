#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Check the SDK Xcode recorded in the built app and its extensions."""
import argparse
from pathlib import Path
import plistlib
import re

# App Store Connect, April 2027. MinimumOSVersion controls device support separately.
MINIMUM = 27


def check_app(app, platform):
    for bundle in [app, *sorted(app.glob("PlugIns/*.appex"))]:
        with (bundle / "Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        xcode = info.get("DTXcode")
        sdk = info.get("DTSDKName")
        # Xcode encodes 27.1 as 2710. SDK names include the platform, such as iphoneos27.1.
        version = re.fullmatch(re.escape(platform) + r"([0-9]{2})(?:\.[0-9]+){1,2}", sdk) if isinstance(sdk, str) else None
        tools = re.fullmatch(r"([0-9]{2})[0-9]{2}", xcode) if isinstance(xcode, str) else None
        if not version or not tools or min(int(version[1]), int(tools[1])) < MINIMUM:
            raise ValueError(f"{bundle.name} needs Xcode {MINIMUM}+ and {platform} {MINIMUM}+. "
                             f"Found DTXcode={xcode!r}, DTSDKName={sdk!r}.")
        print(f"{bundle.name} built with {sdk} (DTXcode {xcode}).")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("platform", choices=["iphoneos", "iphonesimulator"])
    args = parser.parse_args()
    check_app(args.app, args.platform)
