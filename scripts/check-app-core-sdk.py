#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Check that both generated Swift files match the immutable SDK consumed by SwiftPM."""
import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
FILES = {
    "vapor_app_core.swift": "Sources/VaporCoreBindings/vapor_app_core.swift",
    "VaporSurfaceTokens.swift": "Sources/VaporMacCore/VaporSurfaceTokens.swift",
    "VaporAppCore-NOTICES.txt": "Resources/Builtins/VaporAppCore-NOTICES.txt",
}


def github_metadata(endpoint):
    # GitHub-hosted runners share an anonymous API quota. The workflow supplies
    # its read-only token to gh for metadata; public asset downloads use no token.
    if os.environ.get("GH_TOKEN"):
        command = ["gh", "api", "--hostname", "github.com", endpoint]
        for delay in (1, 2, None):
            try:
                data = subprocess.check_output(command, stderr=subprocess.PIPE, timeout=45)
            except subprocess.CalledProcessError as error:
                message = error.stderr or b""
                transient = (b"error connecting to api.github.com" in message.splitlines()
                             or re.search(rb"\(HTTP (?:429|500|502|503|504)\)", message))
                if delay is None or not transient:
                    sys.stderr.write(message.decode(errors="replace"))
                    raise
            except subprocess.TimeoutExpired:
                if delay is None:
                    raise
            else:
                return json.loads(data)
            print(f"GitHub metadata unavailable. Retrying {endpoint} in {delay}s.", file=sys.stderr)
            time.sleep(delay)
    with urllib.request.urlopen("https://api.github.com/" + endpoint, timeout=45) as response:
        return json.load(response)


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--release", action="store_true", help="compare local sources with published release assets")
    options = args.parse_args()
    pin = json.loads((ROOT / "Resources/Builtins/app-core-release.json").read_bytes())
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", pin["tag"]):
        raise SystemExit("Invalid Rust SDK release tag")
    if not re.fullmatch(r"[0-9a-f]{40}", pin["source_commit"]):
        raise SystemExit("Invalid Rust SDK source commit")
    manifest = (ROOT / "Package.swift").read_text()
    declaration = re.search(
        r'\.binaryTarget\(\s*name:\s*"CVaporAppCore",\s*url:\s*"([^"]+)",\s*checksum:\s*"([^"]+)"\s*\)',
        manifest,
    )
    archive_url = f"https://github.com/vaportown/vapor/releases/download/{pin['tag']}/VaporAppCore.xcframework.zip"
    if declaration is None or declaration.groups() != (archive_url, pin["archive_sha256"]):
        raise SystemExit("SwiftPM binary target differs from Rust SDK release pin")
    if options.release:
        repo = "repos/vaportown/vapor"
        metadata = github_metadata(repo + "/releases/tags/" + pin["tag"])
        if not metadata.get("immutable") or metadata["draft"] or metadata["prerelease"]:
            raise SystemExit("Rust SDK requires an immutable stable release")
        if github_metadata(repo + "/commits/" + pin["tag"])["sha"] != pin["source_commit"]:
            raise SystemExit("Rust SDK tag source differs from pin")
        by_name = {asset["name"]: asset["digest"] for asset in metadata["assets"]}
        for name, digest in {"VaporAppCore.xcframework.zip": pin["archive_sha256"], **pin["sources"]}.items():
            if by_name.get(name) != "sha256:" + digest:
                raise SystemExit("Published asset checksum differs from pin: " + name)
    for digest in (pin["archive_sha256"], *pin["sources"].values()):
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise SystemExit("Invalid Rust SDK SHA-256")
    for name, path in FILES.items():
        local = (ROOT / path).read_bytes()
        if hashlib.sha256(local).hexdigest() != pin["sources"][name]:
            raise SystemExit(f"{path} differs from its SDK release pin")
        if options.release:
            url = "https://github.com/vaportown/vapor/releases/download/" + pin["tag"] + "/" + name
            with urllib.request.urlopen(url, timeout=45) as response:
                if response.read(len(local) + 1) != local:
                    raise SystemExit(f"{path} differs from release asset {name}")
    print("Generated Apple bindings and surface tokens match " + pin["tag"])


if __name__ == "__main__":
    main()
