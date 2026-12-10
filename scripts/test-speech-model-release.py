#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

import hashlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from runpy import run_path
from unittest.mock import patch

PUBLISH = run_path(str(Path(__file__).with_name("publish-speech-model.py")))
STAGE = PUBLISH["MODEL"]


class SpeechModelReleaseTests(unittest.TestCase):
    def test_inventory_matches_the_existing_conversion(self):
        files = STAGE["inventory"]()
        self.assertEqual(sum(f["bytes"] for f in files), 632165199)
        self.assertEqual(max(f["bytes"] for f in files), 594211328)
        self.assertEqual(len(files), len({f["asset"] for f in files}))
        self.assertEqual(next(f["sha256"] for f in files if f["path"] == "README.md"),
                         "9e9e26b6da628a0dc34b9c55f2029e486fc02304ccd7f83825333572ae11c158")

    def test_native_voice_activity_assets_keep_their_source_rights_and_download_identity(self):
        model = STAGE["SILERO"]
        files = STAGE["inventory"](model)
        self.assertEqual(sum(f["bytes"] for f in files if ".mlmodelc/" in f["path"]), 1_063_425)
        self.assertEqual({f["path"] for f in files if ".mlmodelc/" not in f["path"]}, {"README.md", "LICENSE.txt"})
        upstream_license = next(f for f in files if f["path"] == "LICENSE.txt")
        self.assertEqual(upstream_license["sha256"], "2e63e9a38b6e8fc0c7bc37ce174caca1862870856c6daf5697cfb785e925520b")
        self.assertEqual(model.license, "MIT")
        self.assertNotEqual(model.tag, STAGE["PARAKEET"].tag)
        self.assertEqual(json.loads(STAGE["manifest_bytes"](files, model))["revision"], model.revision)
        previous = STAGE["manifest_bytes"](STAGE["inventory"]())
        # This signed manifest already ships in the first immutable speech release.
        self.assertEqual(hashlib.sha256(previous).hexdigest(), "d3eb1af30d87b034a01f59ca32d9ed0c0fa141f60bcf98b3d827644d5ab47847")

    def test_staging_checks_size_and_digest_during_the_copy(self):
        data = b"pinned model"
        digest = hashlib.sha256(data).hexdigest()
        for source in [data, data[:-1], data + b"extra", data[::-1]]:
            with self.subTest(source=source), tempfile.TemporaryDirectory() as temp:
                destination = Path(temp) / "asset"
                if source == data:
                    STAGE["copy_verified"](io.BytesIO(source), destination, len(data), digest)
                    self.assertEqual(destination.read_bytes(), data)
                else:
                    with self.assertRaises(ValueError):
                        STAGE["copy_verified"](io.BytesIO(source), destination, len(data), digest)

    def test_keyword_model_keeps_two_license_texts_and_both_source_cards(self):
        model = STAGE["KEYWORDS"]
        files = STAGE["inventory"](model)
        by_path = {file["path"]: file for file in files}
        self.assertEqual(sum(file["bytes"] for file in files), 102_850_009)
        self.assertEqual({path for path in by_path if ".mlmodelc/" not in path},
                         {"README.md", "NVIDIA.md", "Apache-2.0.txt", "CC-BY-4.0.txt", "tokenizer.json", "vocab.json"})
        self.assertEqual({path.split("/")[0] for path in by_path if ".mlmodelc/" in path},
                         {"MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc"})
        self.assertEqual(by_path["AudioEncoder.mlmodelc/weights/weight.bin"]["sha256"],
                         "af0734b4a5d7465ad9e8bb170f0c53c5e6b91ebb75a9bdf88d3f59ae4ad6aebd")
        self.assertEqual(model.license, "CC-BY-4.0 AND Apache-2.0")
        silero = STAGE["SILERO"]
        self.assertEqual(hashlib.sha256(STAGE["manifest_bytes"](STAGE["inventory"](silero), silero)).hexdigest(),
                         "fba6172fa8dcd8b75cebbc3d179e5e7e5905b3ad25cdedeecebf65341fb934e7")

    def test_retry_resumes_only_a_matching_draft_and_verifies_before_publication(self):
        source = "a" * 40
        expected = {"one": (1, "1"), "two": (2, "2")}
        assets = [{"name": "one", "state": "uploaded", "size": 1, "digest": "sha256:1"}]
        draft = {"id": 7, "tag_name": PUBLISH["PARAKEET"].tag, "draft": True, "prerelease": True, "target_commitish": source}
        calls = []

        def api(path):
            if path.startswith("compare/"):
                return {"status": "identical"}
            if path == "releases/latest":
                return {"tag_name": "v1.2.3", "immutable": True}
            if path.startswith("git/matching-refs/"):
                return []
            if path.startswith("git/ref/tags/"):
                return {"object": {"sha": source}}
            if path == "releases/7":
                return dict(draft, prerelease=False, immutable=True, html_url="test release")
            self.fail(path)

        def gh(*args):
            calls.append(args)
            if args[:2] == ("release", "upload"):
                name = Path(args[3]).name
                size, digest = expected[name]
                assets.append(dict(name=name, size=size, digest=f"sha256:{digest}", state="uploaded"))
            if args[:2] == ("release", "edit"):
                self.assertEqual(len(assets), 2)
                self.assertIn("--latest=false", args)
                self.assertIn("--prerelease=false", args)
                draft["draft"] = False

        scope = PUBLISH["publish"].__globals__
        with patch.dict(scope, dict(gh=gh, release=lambda _: draft, api=api, list_items=lambda _: assets,
                                    staged_assets=lambda *_: expected)):
            with self.assertRaisesRegex(ValueError, "prerelease draft"):
                PUBLISH["publish"](Path("/stage"), source)
            self.assertEqual(calls, [])
            draft["prerelease"] = False
            PUBLISH["publish"](Path("/stage"), source)
            self.assertEqual(sum(c[:2] == ("release", "upload") for c in calls), 1)
            self.assertEqual(calls[-1][:2], ("release", "verify"))
            calls.clear()
            PUBLISH["publish"](Path("/stage"), source)
            self.assertEqual([c[:2] for c in calls], [("release", "verify")])

    def test_created_draft_uses_its_receipt_when_release_listing_is_stale(self):
        source = "a" * 40
        draft = dict(id=7, tag_name=PUBLISH["PARAKEET"].tag, draft=True, prerelease=True, target_commitish=source)
        scope = PUBLISH["publish"].__globals__
        def api(path):
            if path.startswith("compare/"):
                return {"status": "identical"}
            if path == "releases/latest":
                return {"immutable": True}
            if path.startswith("git/matching-refs/"):
                return []
            self.fail(path)

        def create(*args, input_text):
            self.assertEqual(args, ("api", "--method", "POST", f"{PUBLISH['API']}/releases", "--input", "-"))
            self.assertEqual(json.loads(input_text), {
                "tag_name": PUBLISH["PARAKEET"].tag, "target_commitish": source, "draft": True, "prerelease": False,
                "make_latest": "false", "name": "Parakeet Ultra speech model", "body": "Fixture notice",
            })
            return json.dumps(draft)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "NOTICE.md").write_text("Fixture notice")
            with patch.dict(scope, dict(release=lambda _: None, api=api, staged_assets=lambda *_: {},
                                        gh=create)):
                with self.assertRaisesRegex(ValueError, "prerelease draft"):
                    PUBLISH["publish"](root, source)

    def test_unrecognized_partial_duplicate_or_changed_remote_assets_are_refused(self):
        expected = {"one": (5, "a")}
        valid = dict(name="one", size=5, state="uploaded", digest="sha256:a")
        for remote in [[valid, valid], [dict(valid, name="other")], [dict(valid, size=7)],
                       [dict(valid, digest="sha256:b")], [dict(valid, state="starter")]]:
            with self.subTest(remote=remote), self.assertRaises(ValueError):
                PUBLISH["missing_assets"](expected, remote)


if __name__ == "__main__":
    unittest.main()
