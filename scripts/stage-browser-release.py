#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Admit one source-pinned Browser release before bundling the parent app."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import subprocess
import tempfile
import unicodedata
import urllib.parse
import urllib.request
import zipfile

REPOSITORY = "vaportown/vapor-browser"
API = "https://api.github.com/repos/" + REPOSITORY
MAX_ARCHIVE = 100 * 1024 * 1024


def validate_pin(pin):
    required = {"version", "build", "sourceCommit", "assetId", "sha256", "teamId"}
    if not isinstance(pin, dict) or set(pin) != required:
        raise ValueError("Browser release pin has missing or unexpected fields")
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", str(pin["version"])):
        raise ValueError("Browser release must be an exact stable version")
    if (not re.fullmatch(r"[1-9][0-9]*", str(pin["build"]))
            or not re.fullmatch(r"[0-9a-f]{40}", str(pin["sourceCommit"]))
            or not re.fullmatch(r"[0-9a-f]{64}", str(pin["sha256"]))
            or type(pin["assetId"]) is not int or pin["assetId"] <= 0
            or not re.fullmatch(r"[A-Z0-9]{10}", str(pin["teamId"]))):
        raise ValueError("Browser release identity pin is incomplete")
    return pin


def release_url(version, name):
    return f"https://github.com/{REPOSITORY}/releases/download/v{version}/{name}"


class HTTPSReleaseRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, newurl):
        target = urllib.parse.urlsplit(newurl)
        if (target.scheme != "https" or target.username or target.password
                or target.hostname not in {"github.com", "api.github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"}):
            raise ValueError("Unexpected release download redirect")
        return super().redirect_request(request, fp, code, message, headers, newurl)


RETRYABLE_STATUS = {403, 429, 500, 502, 503, 504}


def fetch_bytes(url, limit, attempts=4):
    """Fetch with backoff: rate limits and edge errors on hosted runners are transient."""
    import time
    import urllib.error
    for attempt in range(attempts):
        try:
            return _fetch_once(url, limit)
        except urllib.error.HTTPError as error:
            if error.code not in RETRYABLE_STATUS or attempt == attempts - 1:
                raise
        except (urllib.error.URLError, TimeoutError):
            if attempt == attempts - 1:
                raise
        time.sleep(2 ** attempt * 2)
    raise AssertionError("unreachable")


def _fetch_once(url, limit):
    request = urllib.request.Request(url, headers={"User-Agent": "Vapor-release-admission", "Accept": "application/vnd.github+json"})
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token and urllib.parse.urlsplit(url).hostname == "api.github.com":
        # Hosted runners share IPs that exhaust the anonymous API quota. Unredirected,
        # so the token never follows a download redirect to an asset host.
        request.add_unredirected_header("Authorization", f"Bearer {token}")
    with urllib.request.build_opener(HTTPSReleaseRedirect()).open(request, timeout=30) as response:
        body = response.read(limit + 1)
    if len(body) > limit:
        raise ValueError("Release response exceeds its admission bound")
    return body


def validate_release(pin, release, tag):
    version = pin["version"]
    if (release.get("tag_name") != "v" + version or release.get("draft") is not False
            or release.get("prerelease") is not False or release.get("immutable") is not True
            or not release.get("published_at")):
        raise ValueError("Browser release is not the pinned immutable published stable release")
    if tag.get("type") != "commit" or tag.get("sha") != pin["sourceCommit"]:
        raise ValueError("Browser release tag does not resolve to its admitted source")
    name = f"VaporBrowser-{version}-macos.zip"
    assets = release.get("assets", [])
    matches = [asset for asset in assets if asset.get("name") == name]
    sums = [asset for asset in assets if asset.get("name") == "SHA256SUMS"]
    if len(matches) != 1 or len(sums) != 1:
        raise ValueError("Browser release must have unique ZIP and checksum assets")
    asset, checksum_asset = matches[0], sums[0]
    if (asset.get("id") != pin["assetId"] or asset.get("digest") != "sha256:" + pin["sha256"]
            or asset.get("state") != "uploaded" or type(asset.get("size")) is not int
            or not 0 < asset["size"] <= MAX_ARCHIVE
            or asset.get("browser_download_url") != release_url(version, name)
            or checksum_asset.get("browser_download_url") != release_url(version, "SHA256SUMS")):
        raise ValueError("Browser release asset differs from its admitted identity")
    return asset


def validate_checksums(pin, text):
    rows = {}
    for line in text.splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})\s+\*?([^/\\]+)", line.strip())
        if not match or match[2] in rows:
            raise ValueError("Malformed or duplicate release checksum")
        rows[match[2]] = match[1]
    if rows.get(f"VaporBrowser-{pin['version']}-macos.zip") != pin["sha256"]:
        raise ValueError("Browser checksum file does not match the admitted digest")


def validate_archive(path):
    with zipfile.ZipFile(path) as archive:
        seen, links, members, spellings, total = set(), {}, [], {}, 0
        def canonical(parts):
            return tuple(unicodedata.normalize("NFD", part).casefold() for part in parts)

        for entry in archive.infolist():
            name = entry.filename
            parts = PurePosixPath(name).parts
            if (not parts or parts[0] != "VaporBrowser.app" or ".." in parts
                    or "\\" in name or "\x00" in name or name in seen):
                raise ValueError("Browser ZIP has an escaping or duplicate member")
            seen.add(name)
            # Model the default macOS volume's case/normalization equivalence,
            # including implicit parent directories, before extracting anything.
            for length in range(1, len(parts) + 1):
                prefix = tuple(parts[:length])
                key = canonical(prefix)
                if key in spellings and spellings[key] != prefix:
                    raise ValueError("Browser ZIP has case or Unicode-aliased paths")
                spellings[key] = prefix
            members.append(canonical(parts))
            total += entry.file_size
            if total > 512 * 1024 * 1024:
                raise ValueError("Browser ZIP exceeds its extraction bound")
            if stat.S_ISLNK(entry.external_attr >> 16):
                if entry.file_size > 4096:
                    raise ValueError("Browser ZIP symbolic link is too long")
                target = archive.read(entry).decode("utf-8")
                if target.startswith("/") or "\\" in target or "\x00" in target:
                    raise ValueError("Browser ZIP has an escaping symbolic link")
                links[canonical(parts)] = canonical(target.split("/"))

        def resolve(parts, visiting=frozenset()):
            resolved = []
            for part in parts:
                if part in ("", "."):
                    continue
                if part == "..":
                    if len(resolved) <= 1:
                        raise ValueError("Browser ZIP symbolic link escapes the app")
                    resolved.pop()
                    continue
                candidate = tuple(resolved + [part])
                if candidate in links:
                    if candidate in visiting:
                        raise ValueError("Browser ZIP has a cyclic symbolic link")
                    resolved = list(resolve(tuple(resolved) + links[candidate], visiting | {candidate}))
                else:
                    resolved.append(part)
            if not resolved or resolved[0] != "vaporbrowser.app":
                raise ValueError("Browser ZIP resolves outside its app")
            return tuple(resolved)

        for link in links:
            resolve(link)
        destinations = set()
        for parts in members:
            parent = resolve(parts[:-1]) if len(parts) > 1 else ()
            if parent != tuple(parts[:-1]):
                raise ValueError("Browser ZIP writes through a symbolic link parent")
            destination = parent + (parts[-1],)
            if destination in destinations:
                raise ValueError("Browser ZIP has aliased member destinations")
            destinations.add(destination)
        if "VaporBrowser.app/Contents/Info.plist" not in seen:
            raise ValueError("Browser ZIP has no app metadata")


def checked(command, run):
    result = run(command, capture_output=True, text=True, check=False)
    if result.returncode:
        raise ValueError("Browser admission failed: " + " ".join(command[:3]))
    return result.stdout + result.stderr


def verify_app(app, pin, run):
    with (app / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    executable = app / "Contents/MacOS/vapor-browser"
    if (info.get("CFBundleIdentifier") != "town.vapor.browser"
            or info.get("CFBundleExecutable") != "vapor-browser"
            or info.get("CFBundleShortVersionString") != pin["version"]
            or str(info.get("CFBundleVersion")) != str(pin["build"])
            or not executable.is_file() or not os.access(executable, os.X_OK)):
        raise ValueError("Browser app metadata or executable differs from its pin")
    checked(["codesign", "--verify", "--deep", "--strict", str(app)], run)
    identity = checked(["codesign", "--display", "--verbose=4", str(app)], run)
    if (f"TeamIdentifier={pin['teamId']}" not in identity.splitlines()
            or "Identifier=town.vapor.browser" not in identity.splitlines()
            or "Authority=Developer ID Application:" not in identity):
        raise ValueError("Browser signing identity differs from its admitted team")
    checked(["xcrun", "stapler", "validate", str(app)], run)
    assessment = checked(["spctl", "--assess", "--type", "execute", "--verbose=2", str(app)], run)
    if "source=Notarized Developer ID" not in assessment:
        raise ValueError("Browser Gatekeeper assessment is not notarized Developer ID")


def stage(pin, output, fetch=fetch_bytes, run=subprocess.run):
    pin = validate_pin(pin)
    if output.exists() or output.is_symlink():
        raise ValueError("Browser staging output already exists; it will not be replaced")
    release = json.loads(fetch(API + "/releases/tags/v" + pin["version"], 1024 * 1024))
    ref = json.loads(fetch(API + "/git/ref/tags/v" + pin["version"], 64 * 1024))["object"]
    if ref.get("type") == "tag":
        ref = json.loads(fetch(API + "/git/tags/" + ref["sha"], 64 * 1024))["object"]
    asset = validate_release(pin, release, ref)
    validate_checksums(pin, fetch(release_url(pin["version"], "SHA256SUMS"), 64 * 1024).decode("utf-8"))
    with tempfile.TemporaryDirectory(prefix="vapor-browser-admission-") as temporary:
        root = Path(temporary)
        archive = fetch(asset["browser_download_url"], MAX_ARCHIVE)
        if len(archive) != asset["size"] or hashlib.sha256(archive).hexdigest() != pin["sha256"]:
            raise ValueError("Downloaded Browser ZIP failed its pinned digest or length")
        archive_path = root / "Browser.zip"
        archive_path.write_bytes(archive)
        validate_archive(archive_path)
        unpacked = root / "unpacked"
        checked(["ditto", "-x", "-k", str(archive_path), str(unpacked)], run)
        app = unpacked / "VaporBrowser.app"
        verify_app(app, pin, run)
        output.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(app, output, symlinks=True)
    return {**pin, "repository": REPOSITORY, "assetUrl": asset["browser_download_url"], "output": str(output)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pin", type=Path, required=True)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--check-pin", action="store_true", help="Validate reviewed identity metadata without networking")
    args = parser.parse_args()
    pin = validate_pin(json.loads(args.pin.read_text()))
    if args.check_pin:
        print(json.dumps(pin, sort_keys=True))
        return
    if args.output is None:
        parser.error("--output is required for staging")
    receipt = stage(pin, args.output)
    print(json.dumps(receipt, sort_keys=True))


if __name__ == "__main__":
    main()
