#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT
"""Sign the reviewed Vapor desktop build. Never execute candidate code here."""

import hashlib
import importlib.util
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

spec = importlib.util.spec_from_file_location("signing", Path(__file__).with_name("sign-vapor-music.py"))
signing = importlib.util.module_from_spec(spec)
spec.loader.exec_module(signing)
require, run = signing.require, signing.run

# Keep the bundled LaunchAgent's existing identity. The standalone
# package links its own vapord to vapor and never copies this daemon.
HELPERS = {"vapor": "town.vapor.vapor", "vapord": "vapord",
           "vapor-plugin-host": "town.vapor.vapor-plugin-host"}
SOURCE = "Resources/VaporSource.txt"
APP = "Vapor.app"
BUNDLE = "town.vapor.app"
FEED = "https://vapor.town/mac/appcast.xml"
PUBLIC_KEY = "q3Sn8WkrC5wZWxnaTYiCt/EMw2ioJXjHJ+vm21jgf2Q="
FRAMEWORK = "Frameworks/Sparkle.framework"
ROOT = FRAMEWORK + "/Versions/B/"
XPC = ("Installer", "Downloader")
SPARKLE = {
    ROOT + "Autoupdate", ROOT + "Sparkle", ROOT + "Updater.app/Contents/MacOS/Updater",
    *(ROOT + f"XPCServices/{name}.xpc/Contents/MacOS/{name}" for name in XPC),
}
SETTINGS = ("SURequireSignedFeed", "SURequireFeedBundleIdentifier", "SUVerifyUpdateBeforeExtraction",
            "SUEnableAutomaticChecks", "SUAutomaticallyUpdate")


def unpack(archive, output):
    prefix = f"{APP}/Contents/{FRAMEWORK}/"
    links = {prefix + "Versions/Current": "B"}
    for name in ("Sparkle", "XPCServices", "Updater.app", "Autoupdate", "Resources",
                 "Headers", "PrivateHeaders", "Modules"):
        links[prefix + name] = "Versions/Current/" + name
    signing.unpack_app(archive, output, APP, links)


def inspect_bundle(app, version, build):
    contents = app / "Contents"
    require(not os.path.lexists(contents / SOURCE), "The signer records the reviewed source")
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == BUNDLE and info["CFBundleExecutable"] == "Vapor", "Wrong app")
    require(info["CFBundleShortVersionString"] == version and info["CFBundleVersion"] == build, "Wrong version")
    require(info["SUFeedURL"] == FEED and info["SUPublicEDKey"] == PUBLIC_KEY and
            all(info.get(key) is True for key in SETTINGS), "Wrong updater settings")
    trail, = (contents / "Helpers").glob("vapor-trail-*")
    require(re.fullmatch(r"vapor-trail-[0-9]+\.[0-9]+\.[0-9]+", trail.name), "Wrong Trail helper")
    helpers = {"vapor", "vapord", "vapor-plugin-host", trail.name}
    require({p.name for p in (contents / "Helpers").iterdir()} == helpers, "Unexpected helper")
    expected = {*SPARKLE, "MacOS/Vapor", *("Helpers/" + name for name in helpers)}
    executables = set()
    for item in contents.rglob("*"):
        if item.is_symlink():
            require(item.resolve(strict=True).is_relative_to(contents.resolve()), "Link outside bundle")
        elif item.is_file() and item.stat().st_mode & 0o111:
            relative = str(item.relative_to(contents))
            executables.add(relative)
            with item.open("rb") as binary:
                magic = binary.read(8)
                require(magic == bytes.fromhex("cffaedfe0c000001") or
                        (relative in SPARKLE and magic[:4] == bytes.fromhex("cafebabe")), "Expected Mach-O")
    require(executables == expected, "Unexpected executable layout")
    run("codesign", "--verify", "--deep", "--strict", app)


def sign_bundle(app, sign, private):
    contents = app / "Contents"
    source = os.environ.get("DESKTOP_SOURCE", "")
    require(re.fullmatch("[0-9a-f]{40}", source), "Expected the pinned desktop commit")
    # Seal the signer's pin in the same app and Sparkle archive as the runtime.
    require((contents / "Resources").is_dir() and not (contents / "Resources").is_symlink(), "Missing resources")
    with (contents / SOURCE).open("x") as stamp:
        stamp.write(source + "\n")
    framework = contents / ROOT
    # Replace candidate signatures, including their entitlements. The app is not sandboxed.
    for target in [*(framework / "XPCServices" / (name + ".xpc") for name in XPC),
                   framework / "Autoupdate", framework / "Updater.app", contents / FRAMEWORK,
                   *sorted((contents / "Helpers").iterdir()), app]:
        identifier = HELPERS.get(target.name) if target.parent == contents / "Helpers" else None
        identity = ("--identifier", identifier, "--pagesize", "16384") if identifier else ()
        run(*sign, "--options", "runtime", *identity, target)
        requirement = f'anchor apple generic and certificate leaf[subject.OU] = "{signing.TEAM}"'
        if target == app:
            requirement += f' and identifier "{BUNDLE}"'
        elif identifier:
            requirement += f' and identifier "{identifier}"'
        run("codesign", "--verify", "--strict", "-R=" + requirement, target)
    run("codesign", "--verify", "--deep", "--strict", app)


# spec[impl update.apps.own-channel]
def appcast(version, build, archive, signature):
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) and re.fullmatch(r"[1-9][0-9]*", build),
            "Invalid version")
    require(re.fullmatch(r"[A-Za-z0-9+/]{86}==", signature), "Invalid signature")
    url = f"https://github.com/vaportown/vapor/releases/download/desktop-v{version}-{build}/{archive.name}"
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Vapor</title>
    <sparkle:bundleIdentifier>{BUNDLE}</sparkle:bundleIdentifier>
    <item>
      <title>Vapor {version}</title>
      <sparkle:version>{build}</sparkle:version>
      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <enclosure url="{url}" length="{archive.stat().st_size}" type="application/octet-stream" sparkle:edSignature="{signature}"/>
    </item>
  </channel>
</rss>
"""


def sign_feed(tool, version, build, release):
    # Use stdin. Neither the command line nor the child environment contains a private key.
    key = os.environ.pop("SPARKLE_ED25519_PRIVATE_KEY").strip().encode() + b"\n"

    def sparkle(*args):
        result = subprocess.run([tool, "--ed-key-file", "-", *args], input=key, capture_output=True)
        require(result.returncode == 0, "Sparkle signing or verification failed")
        return result.stdout.decode().strip()

    dist = Path("dist")
    archive = dist / (release + ".zip")
    signature = sparkle("-p", archive)
    sparkle("--verify", archive, signature)
    feed = dist / "appcast.xml"
    feed.write_text(appcast(version, build, archive, signature))
    sparkle("-p", feed)
    sparkle("--verify", feed)
    files = (archive, dist / (release + ".dmg"), feed, dist / "source.txt")
    (dist / "SHA256SUMS").write_text("".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in files))


if __name__ == "__main__":
    temp = Path(os.environ["RUNNER_TEMP"])
    stage = temp / "desktop-stage"
    version, build = os.environ["DESKTOP_VERSION"], os.environ["VAPOR_MAC_BUILD"]
    release = "Vapor-" + version + "-macos"
    if sys.argv[1:] == ["prepare"]:
        unpack(temp / "candidate/desktop.tar.gz", stage)
        inspect_bundle(stage / APP, version, build)
    else:
        require(os.environ["GITHUB_REPOSITORY"] == "vaportown/vapor-mac" and
                os.environ["GITHUB_REF"] == "refs/heads/main" and os.environ["GITHUB_REF_PROTECTED"] == "true" and
                os.environ["GITHUB_EVENT_NAME"] == "workflow_dispatch", "Use the manual workflow on protected main")
        if sys.argv[1:] == ["sign"]:
            with tempfile.TemporaryDirectory(dir=temp) as directory:
                signing.sign_release(stage / APP, Path(directory), sign_code=sign_bundle,
                                     release=release, volume="Vapor", source="DESKTOP_SOURCE")
        elif sys.argv[1:] == ["feed"]:
            sign_feed(temp / "sparkle/bin/sign_update", version, build, release)
        else:
            sys.exit("Choose prepare, sign, or feed.")
