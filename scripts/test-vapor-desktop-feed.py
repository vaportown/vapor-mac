#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT
"""Ask the bundled Sparkle framework to find this release from a disposable older build."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import threading


def check(app, feed, build, expected_url, *, companion=False):
    data = feed.read_bytes()

    class Appcast(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/appcast.xml":
                return self.send_error(404)
            self.send_response(200)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    with tempfile.TemporaryDirectory() as directory, ThreadingHTTPServer(("127.0.0.1", 0), Appcast) as server:
        # Keep the production public key, bundle ID, and signature requirements.
        # The probe uses only the local feed. It cannot download or install an update.
        older = Path(directory) / "Vapor.app"
        contents = older / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        if companion:
            # Recreate only the old checker's identity, key and version, in a
            # temporary bundle. The test fixture itself has no update channel.
            if info["CFBundleIdentifier"] != "town.vapor.mac" or "SUFeedURL" in info:
                raise ValueError("Expected the isolated companion fixture.")
            info["SUPublicEDKey"] = "q3Sn8WkrC5wZWxnaTYiCt/EMw2ioJXjHJ+vm21jgf2Q="
        info.update(CFBundleVersion="164" if companion else "0",
                    CFBundleShortVersionString="0.14.121" if companion else "0.0.1",
                    SUFeedURL=f"http://127.0.0.1:{server.server_port}/appcast.xml",
                    SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False)
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        subprocess.run(["ditto", app / "Contents/Frameworks", contents / "Frameworks"], check=True)
        probe = contents / "MacOS/Vapor"
        subprocess.run(["clang", "-fobjc-arc", "-fmodules", "-F", contents / "Frameworks",
                        "-framework", "AppKit", "-framework", "Sparkle", "-Wl,-rpath,@executable_path/../Frameworks",
                        Path(__file__).with_name("probe-vapor-desktop.m"), "-o", probe], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", older], check=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            result = subprocess.check_output([probe], timeout=30, text=True).strip()
            if result != f"{build} {expected_url}":
                raise ValueError(f"Sparkle selected an unexpected release: {result}")
            print("Sparkle selected", result)
        finally:
            server.shutdown()


if __name__ == "__main__":
    if os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        raise SystemExit("Use the fresh qualification runner.")
    if sys.argv[1:] == ["--companion"]:
        check(Path(os.environ["RUNNER_TEMP"]) / "packaging/Vapor.app",
              Path("Resources/DesktopSwitch/appcast.xml"), "165",
              "notice https://vapor.town/docs/mac-app#switch", companion=True)
        raise SystemExit(0)
    if sys.argv[1:]:
        raise SystemExit("Unexpected argument.")
    version, build = os.environ["DESKTOP_VERSION"], os.environ["VAPOR_MAC_BUILD"]
    url = f"https://github.com/vaportown/vapor/releases/download/desktop-v{version}-{build}/Vapor-{version}-macos.zip"
    check(Path("/Applications/Vapor.app"), Path("dist/appcast.xml"), build, url)
