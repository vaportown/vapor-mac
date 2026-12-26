#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT
"""Sign the pinned Vapor Music bundle without executing anything from it."""

import base64
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import secrets
import shlex
import subprocess
import sys
import tarfile
import tempfile

APP = "Vapor Music.app"
TEAM = "8AAP53VTW3"
BUNDLE = "town.vapor.music"
RELEASE = "Vapor-Music-darwin-arm64"
FRAMEWORKS = ("Electron Framework", "Mantle", "ReactiveObjC", "Squirrel")
HELPERS = tuple("Vapor Music Helper" + suffix for suffix in ("", " (GPU)", " (Plugin)", " (Renderer)"))
ELECTRON = "Frameworks/Electron Framework.framework/Versions/A/"
LEAVES = (
    "Resources/pty",
    "Frameworks/Squirrel.framework/Versions/A/Resources/ShipIt",
    ELECTRON + "Libraries/libffmpeg.dylib",
    ELECTRON + "Libraries/libvk_swiftshader.dylib",
    ELECTRON + "Helpers/app_shim_loader",
    ELECTRON + "Helpers/chrome_crashpad_handler",
)
EXECUTABLES = {
    *LEAVES,
    "MacOS/Vapor Music",
    *(f"Frameworks/{name}.framework/Versions/A/{name}" for name in FRAMEWORKS),
    *(f"Frameworks/{name}.app/Contents/MacOS/{name}" for name in HELPERS),
}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def run(*args, quiet=False):
    # An exception containing a command line could include a keychain password.
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL if quiet else None)
    if result.returncode:
        raise SystemExit(f"{args[0]} failed with exit code {result.returncode}")
    return result.stdout.decode()


def unpack(archive, output):
    """Allow only ordinary files and the relative links in Electron frameworks."""
    links = {}
    for name in FRAMEWORKS:
        root = f"{APP}/Contents/Frameworks/{name}.framework/"
        links[root + "Versions/Current"] = "A"
        for item in [name, "Resources"] + (["Helpers", "Libraries"] if name == "Electron Framework" else []):
            links[root + item] = "Versions/Current/" + item

    unpack_app(archive, output, APP, links)


def unpack_app(archive, output, app, links):
    output.mkdir()
    with tarfile.open(archive, "r:gz") as source:
        members = source.getmembers()
        require(len(members) < 2000 and sum(m.size for m in members) < 1 << 30, "Oversized package")
        seen = set()
        for member in members:
            parts = PurePosixPath(member.name).parts
            require(parts and parts[0] == app and ".." not in parts, "Unrelated file")
            require(member.name.casefold() not in seen, "Duplicate file")
            seen.add(member.name.casefold())
            require(member.isfile() or member.isdir() or
                    (member.issym() and links.get(member.name) == member.linkname), "Unexpected link or device")
        source.extractall(output, members=members, filter="data")


def inspect_bundle(app, version):
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == BUNDLE and info["CFBundleExecutable"] == "Vapor Music", "Wrong app")
    require(info["CFBundleShortVersionString"] == info["CFBundleVersion"] == version, "Wrong version")
    require(info["ElectronAsarIntegrity"]["Resources/app.asar"]["algorithm"] == "SHA256", "Missing ASAR seal")
    require((contents / "Resources/app.asar").is_file(), "Missing ASAR")
    executables = set()
    for item in contents.rglob("*"):
        if item.is_symlink():
            require(item.resolve(strict=True).is_relative_to(contents.resolve()), "Link outside bundle")
        elif item.is_file() and item.stat().st_mode & 0o111:
            with item.open("rb") as binary:
                require(binary.read(8) == bytes.fromhex("cffaedfe0c000001"), "Expected arm64 Mach-O")
            executables.add(str(item.relative_to(contents)))
    require(executables == EXECUTABLES, "Unexpected Electron or PTY executable layout")
    run("codesign", "--verify", "--deep", "--strict", app)


def sign_bundle(app, sign, private):
    # Sign inside out. Only Electron app processes need permission to JIT.
    jit = private / "jit.plist"
    jit.write_bytes(plistlib.dumps({"com.apple.security.cs.allow-jit": True}))
    contents = app / "Contents"
    for relative in LEAVES:
        run(*sign, "--options", "runtime", contents / relative)
    for name in FRAMEWORKS:
        run(*sign, "--options", "runtime", contents / "Frameworks" / (name + ".framework"))
    helpers = [contents / "Frameworks" / (name + ".app") for name in HELPERS]
    for bundle in [*helpers, app]:
        run(*sign, "--options", "runtime", "--entitlements", jit, bundle)
    requirement = f'anchor apple generic and certificate leaf[subject.OU] = "{TEAM}" and identifier "{BUNDLE}"'
    run("codesign", "--verify", "--deep", "--strict", "-R=" + requirement, app)
    run("codesign", "--verify", "--strict", f'-R=anchor apple generic and certificate leaf[subject.OU] = "{TEAM}"',
        contents / "Resources/pty")


def notarize(package, target, key, key_id):
    result = json.loads(run("xcrun", "notarytool", "submit", package, "--key", key, "--key-id", key_id,
                            "--wait", "--output-format", "json"))
    print(f"{target.name} submission {result['id']} {result['status']}", flush=True)
    require(result["status"] == "Accepted", "Apple rejected the submission")
    run("xcrun", "stapler", "staple", target)
    run("xcrun", "stapler", "validate", target)


def sign_release(app, private, *, sign_code=sign_bundle, release=RELEASE, volume="Vapor Music", source="MUSIC_SOURCE"):
    # Keep credentials out of child environments and remove the temporary keychain
    # before any artifact upload. Vapor uses an individual App Store Connect key.
    require(os.environ.pop("APPLE_TEAM_ID") == TEAM, "Unexpected Apple team")
    p12 = private / "identity.p12"
    p12.write_bytes(base64.b64decode(os.environ.pop("APPLE_DEVELOPER_ID_P12_BASE64")))
    p12.chmod(0o600)
    password = os.environ.pop("APPLE_DEVELOPER_ID_P12_PASSWORD")
    key_id = os.environ.pop("APPLE_NOTARY_KEY_ID")
    raw = os.environ.pop("APPLE_NOTARY_KEY_P8")
    key = private / "AuthKey.p8"
    key.write_bytes(raw.replace("\\n", "\n").encode() if "BEGIN PRIVATE KEY" in raw else base64.b64decode(raw))
    key.chmod(0o600)
    keychain = private / "signing.keychain-db"
    secret = secrets.token_urlsafe(32)
    search = ("security", "list-keychains", "-d", "user")
    original = shlex.split(run(*search))
    run("security", "create-keychain", "-p", secret, keychain, quiet=True)
    try:
        run("security", "set-keychain-settings", "-lut", "7200", keychain)
        run("security", "unlock-keychain", "-p", secret, keychain, quiet=True)
        run("security", "import", p12, "-P", password, "-T", "/usr/bin/codesign", "-f", "pkcs12",
            "-k", keychain, quiet=True)
        p12.unlink()
        run("security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", secret,
            keychain, quiet=True)
        # codesign looks up identities on the caller's search list even when
        # security can find them by inspecting a keychain directly.
        run(*search, "-s", keychain, *original)
        lookup = ("security", "find-identity", "-v", "-p", "codesigning")
        available = run(*lookup, keychain)
        matches = re.findall(rf'([A-F0-9]{{40}}) "Developer ID Application: [^"]+ \({TEAM}\)"', available)
        require(len(matches) == 1, "Expected one Developer ID Application signing identity")
        require(matches[0] in run(*lookup), "Developer ID is missing from the user search list")
        sign = ("codesign", "--force", "--timestamp", "--sign", matches[0])
        sign_code(app, sign, private)
        dist = Path("dist")
        dist.mkdir()
        archive = private / "submit.zip"
        run("ditto", "-c", "-k", "--keepParent", app, archive)
        notarize(archive, app, key, key_id)
        run("spctl", "--assess", "--type", "execute", app)
        run("ditto", "-c", "-k", "--keepParent", app, dist / (release + ".zip"))
        (app.parent / "Applications").symlink_to("/Applications")
        dmg = dist / (release + ".dmg")
        run("hdiutil", "create", "-volname", volume, "-srcfolder", app.parent, "-format", "UDZO", dmg)
        run(*sign, dmg)
        run("codesign", "--verify", "--strict", dmg)
        notarize(dmg, dmg, key, key_id)
        (dist / "source.txt").write_text(os.environ[source] + "\n")
    finally:
        try:
            run(*search, "-s", *original)
        finally:
            run("security", "delete-keychain", keychain)


if __name__ == "__main__":
    temp = Path(os.environ["RUNNER_TEMP"])
    stage = temp / "music-stage"
    if sys.argv[1:] == ["prepare"]:
        unpack(temp / "candidate/music.tar.gz", stage)
        inspect_bundle(stage / APP, os.environ["MUSIC_VERSION"])
    elif sys.argv[1:] == ["sign"]:
        require(os.environ["GITHUB_REPOSITORY"] == "vaportown/vapor-mac" and
                os.environ["GITHUB_REF"] == "refs/heads/main" and os.environ["GITHUB_REF_PROTECTED"] == "true" and
                os.environ["GITHUB_EVENT_NAME"] == "workflow_dispatch", "Use the manual workflow on protected main")
        with tempfile.TemporaryDirectory(dir=temp) as directory:
            sign_release(stage / APP, Path(directory))
    else:
        sys.exit("Choose prepare or sign.")
