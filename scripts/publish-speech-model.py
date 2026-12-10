#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Publish a byte-verified speech-model draft as an immutable, non-latest release."""
import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path
from runpy import run_path

MODEL = run_path(str(Path(__file__).with_name("stage-speech-model.py")))
REPO = "vaportown/vapor-mac"
PARAKEET = MODEL["PARAKEET"]
API = f"repos/{REPO}"


def gh(*args, input_text=None):
    return subprocess.check_output(["gh", *args], input=input_text, text=True)


def api(path):
    return json.loads(gh("api", f"{API}/{path}"))


def list_items(path):
    pages = json.loads(gh("api", "--paginate", "--slurp", f"{API}/{path}?per_page=100"))
    return [item for page in pages for item in page]


def release(tag):
    return next((item for item in list_items("releases") if item["tag_name"] == tag), None)


def staged_assets(directory, model=PARAKEET):
    files = MODEL["inventory"](model)
    expected = {f["asset"]: (f["bytes"], f["sha256"]) for f in files}
    for name, _, size, digest in model.cards:
        expected[name] = size, digest
    # These two small assets must match this checkout just as the model bytes match their pins.
    notice = model.notice.read_bytes()
    for name, contents in [("NOTICE.md", notice), ("model.json", MODEL["manifest_bytes"](files, model))]:
        expected[name] = len(contents), hashlib.sha256(contents).hexdigest()
    if {p.name for p in directory.iterdir()} != set(expected):
        raise ValueError("Staging has missing or extra assets")
    for name, (size, digest) in expected.items():
        path = directory / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size != size:
            raise ValueError(f"Incorrect local asset type or size for {name}")
        with path.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
                raise ValueError(f"Incorrect local SHA-256 for {name}")
    return expected


def missing_assets(expected, assets):
    seen = set()
    for item in assets:
        name = item["name"]
        if name in seen or name not in expected:
            raise ValueError("Unexpected or duplicate remote model asset")
        size, digest = expected[name]
        if item["state"] != "uploaded" or item["size"] != size or item.get("digest") != f"sha256:{digest}":
            raise ValueError(f"Remote asset conflicts with verified bytes for {name}")
        seen.add(name)
    return sorted(set(expected) - seen)


def publish(directory, sha, model=PARAKEET):
    tag = model.tag
    if not re.fullmatch("[0-9a-f]{40}", sha) or api(f"compare/{sha}...main")["status"] not in ("ahead", "identical"):
        raise ValueError("The checked-out model source must have landed on main")
    # Reading the repository-wide setting requires admin. This workload verifies the
    # immutable published result and GitHub's release attestation with contents access.
    if not api("releases/latest").get("immutable"):
        raise ValueError("The current application release must be immutable")
    expected = staged_assets(directory, model)
    item = release(tag)
    refs = [ref for ref in api(f"git/matching-refs/tags/{tag}") if ref["ref"] == f"refs/tags/{tag}"]
    if refs and item is None:
        raise ValueError("An existing tag without its model release requires reconciliation")
    if item is None:
        # The release list can lag a successful creation. Use GitHub's response,
        # which names the exact draft and source that subsequent checks validate.
        payload = {"tag_name": tag, "target_commitish": sha, "draft": True, "prerelease": False,
                   "make_latest": "false", "name": model.title,
                   "body": (directory / "NOTICE.md").read_text(encoding="utf-8")}
        item = json.loads(gh("api", "--method", "POST", f"{API}/releases", "--input", "-",
                             input_text=json.dumps(payload)))
    if item is None or item["tag_name"] != tag:
        raise ValueError("Could not identify the model release")
    if item["draft"]:
        if item["prerelease"]:
            raise ValueError("An existing prerelease draft does not match this stable model")
        if item["target_commitish"] != sha or any(ref["object"]["sha"] != sha for ref in refs):
            raise ValueError("Existing draft or tag belongs to another source")
        for name in missing_assets(expected, list_items(f"releases/{item['id']}/assets")):
            gh("release", "upload", tag, str(directory / name), "--repo", REPO)
        if missing_assets(expected, list_items(f"releases/{item['id']}/assets")):
            raise ValueError("Draft is incomplete")
        gh("release", "edit", tag, "--draft=false", "--prerelease=false", "--latest=false", "--repo", REPO)
    published = api(f"releases/{item['id']}")
    if (published["tag_name"] != tag or published["draft"] or published["prerelease"] or not published.get("immutable")
            or missing_assets(expected, list_items(f"releases/{item['id']}/assets"))):
        raise ValueError("Published model failed immutable release admission")
    source = published["target_commitish"]
    if (not re.fullmatch("[0-9a-f]{40}", source)
            or api(f"git/ref/tags/{tag}")["object"]["sha"] != source
            or api(f"compare/{source}...main")["status"] not in ("ahead", "identical")):
        raise ValueError("The published tag is not bound to its reviewed source on main")
    gh("release", "verify", tag, "--repo", REPO)
    if api("releases/latest")["tag_name"] == tag:
        raise ValueError("The speech model became the latest application release")
    print(f"Verified {len(expected)} immutable assets in {published['html_url']}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("sha")
    parser.add_argument("--model", choices=MODEL["MODELS"], default=PARAKEET.name)
    args = parser.parse_args()
    publish(args.directory, args.sha, MODEL["MODELS"][args.model])
