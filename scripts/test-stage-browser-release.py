#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Exercise release admission with synthetic HTTP, archives and native receipts."""
import copy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile

sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("admission", Path(__file__).with_name("stage-browser-release.py"))
ADMISSION = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ADMISSION)
EMBEDDED_SPEC = importlib.util.spec_from_file_location("embedded", Path(__file__).with_name("verify-embedded-browser.py"))
EMBEDDED = importlib.util.module_from_spec(EMBEDDED_SPEC)
EMBEDDED_SPEC.loader.exec_module(EMBEDDED)


class AdmissionTests(unittest.TestCase):
    def fixture(self):
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w") as archive:
            archive.writestr("VaporBrowser.app/Contents/Info.plist", plistlib.dumps({
                "CFBundleIdentifier": "town.vapor.browser", "CFBundleExecutable": "vapor-browser",
                "CFBundleShortVersionString": "0.3.3", "CFBundleVersion": "6"}))
            archive.writestr("VaporBrowser.app/Contents/MacOS/vapor-browser", "synthetic fixture; never executed")
        body = data.getvalue()
        pin = {"version": "0.3.3", "build": "6", "sourceCommit": "a" * 40, "assetId": 123,
               "sha256": hashlib.sha256(body).hexdigest(), "teamId": "TESTTEAM01"}
        url = ADMISSION.release_url("0.3.3", "VaporBrowser-0.3.3-macos.zip")
        release = {"tag_name": "v0.3.3", "draft": False, "prerelease": False, "immutable": True, "published_at": "2026-12-05T00:00:00Z",
                   "assets": [{"id": 123, "name": "VaporBrowser-0.3.3-macos.zip", "state": "uploaded",
                               "digest": "sha256:" + pin["sha256"], "size": len(body), "browser_download_url": url},
                              {"name": "SHA256SUMS", "browser_download_url": ADMISSION.release_url("0.3.3", "SHA256SUMS")}]}
        responses = {
            ADMISSION.API + "/releases/tags/v0.3.3": json.dumps(release).encode(),
            ADMISSION.API + "/git/ref/tags/v0.3.3": json.dumps({"object": {"type": "commit", "sha": pin["sourceCommit"]}}).encode(),
            ADMISSION.release_url("0.3.3", "SHA256SUMS"): (pin["sha256"] + "  VaporBrowser-0.3.3-macos.zip\n").encode(),
            url: body}
        return pin, release, responses

    def native(self, argv, **kwargs):
        if argv[0] == "ditto":
            with zipfile.ZipFile(argv[3]) as archive:
                archive.extractall(argv[4])
            (Path(argv[4]) / "VaporBrowser.app/Contents/MacOS/vapor-browser").chmod(0o755)
        text = ""
        if argv[:2] == ["codesign", "--display"]:
            text = "Identifier=town.vapor.browser\nTeamIdentifier=TESTTEAM01\nAuthority=Developer ID Application: Fixture\n"
        elif argv[0] == "spctl":
            text = "accepted\nsource=Notarized Developer ID\n"
        return subprocess.CompletedProcess(argv, 0, stdout="", stderr=text)

    def test_valid_admission_uses_exact_source_digest_and_native_receipts(self):
        pin, _, responses = self.fixture()
        calls = []
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "staged/VaporBrowser.app"
            def run(argv, **kwargs):
                calls.append(argv[:3])
                return self.native(argv, **kwargs)
            receipt = ADMISSION.stage(pin, output, lambda url, limit: responses[url], run)
            self.assertEqual(receipt["sourceCommit"], pin["sourceCommit"])
            self.assertTrue((output / "Contents/Info.plist").is_file())
            self.assertIn(["codesign", "--verify", "--deep"], calls)
            self.assertIn(["xcrun", "stapler", "validate"], calls)
            self.assertIn(["spctl", "--assess", "--type"], calls)

    def test_api_token_is_sent_only_to_the_api_host_and_never_redirected(self):
        from unittest import mock
        seen = []

        class Opener:
            def open(self, request, timeout):
                seen.append(request)
                return io.BytesIO(b"{}")

        with mock.patch.dict("os.environ", {"GH_TOKEN": "fixture-token"}, clear=False), \
                mock.patch.object(ADMISSION.urllib.request, "build_opener", return_value=Opener()):
            ADMISSION.fetch_bytes(ADMISSION.API + "/releases/tags/v0.3.3", 1024)
            ADMISSION.fetch_bytes(ADMISSION.release_url("0.3.3", "SHA256SUMS"), 1024)
        api, download = seen
        self.assertEqual(api.unredirected_hdrs.get("Authorization"), "Bearer fixture-token")
        self.assertNotIn("Authorization", api.headers)
        self.assertIsNone(download.get_header("Authorization"))

    def test_transient_errors_are_retried_and_permanent_ones_are_not(self):
        from unittest import mock
        import urllib.error
        failures = [urllib.error.HTTPError("u", 503, "busy", {}, None), urllib.error.URLError("reset")]

        class Flaky:
            calls = 0
            def open(self, request, timeout):
                Flaky.calls += 1
                if failures:
                    raise failures.pop(0)
                return io.BytesIO(b"ok")

        with mock.patch.object(ADMISSION.urllib.request, "build_opener", return_value=Flaky()), \
                mock.patch("time.sleep") as sleep:
            self.assertEqual(ADMISSION.fetch_bytes(ADMISSION.API + "/x", 16), b"ok")
            self.assertEqual(Flaky.calls, 3)
            self.assertEqual(sleep.call_count, 2)

        class Missing:
            calls = 0
            def open(self, request, timeout):
                Missing.calls += 1
                raise urllib.error.HTTPError("u", 404, "missing", {}, None)

        with mock.patch.object(ADMISSION.urllib.request, "build_opener", return_value=Missing()), \
                mock.patch("time.sleep"), self.assertRaises(urllib.error.HTTPError):
            ADMISSION.fetch_bytes(ADMISSION.API + "/x", 16)
        self.assertEqual(Missing.calls, 1, "A 404 is not transient.")

    def test_metadata_and_tag_mismatch_fail_before_output_creation(self):
        pin, release, _ = self.fixture()
        for field, value in [("draft", True), ("prerelease", True), ("immutable", False), ("immutable", None), ("tag_name", "v0.3.2")]:
            changed = copy.deepcopy(release)
            changed[field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                ADMISSION.validate_release(pin, changed, {"type": "commit", "sha": pin["sourceCommit"]})
        for changed in [dict(pin, assetId=999), dict(pin, sha256="0" * 64)]:
            with self.assertRaises(ValueError):
                ADMISSION.validate_release(changed, release, {"type": "commit", "sha": pin["sourceCommit"]})
        with self.assertRaises(ValueError):
            ADMISSION.validate_release(pin, release, {"type": "commit", "sha": "b" * 40})

    def test_annotated_tag_is_dereferenced_to_admitted_commit(self):
        pin, _, responses = self.fixture()
        responses[ADMISSION.API + "/git/ref/tags/v0.3.3"] = json.dumps({"object": {"type": "tag", "sha": "c" * 40}}).encode()
        responses[ADMISSION.API + "/git/tags/" + "c" * 40] = json.dumps({"object": {"type": "commit", "sha": pin["sourceCommit"]}}).encode()
        with tempfile.TemporaryDirectory() as directory:
            ADMISSION.stage(pin, Path(directory) / "app", lambda url, limit: responses[url], self.native)

    def test_changed_download_or_checksums_cannot_be_staged(self):
        pin, _, responses = self.fixture()
        for url in [ADMISSION.release_url("0.3.3", "VaporBrowser-0.3.3-macos.zip"), ADMISSION.release_url("0.3.3", "SHA256SUMS")]:
            altered = dict(responses)
            altered[url] = b"replaced artifact"
            with tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / "app"
                with self.assertRaises(ValueError):
                    ADMISSION.stage(pin, output, lambda path, limit: altered[path], self.native)
                self.assertFalse(output.exists())

    def test_failed_signature_team_or_notarization_preserves_output(self):
        pin, _, responses = self.fixture()
        for failed in ["codesign", "team", "stapler", "spctl"]:
            def run(argv, **kwargs):
                result = self.native(argv, **kwargs)
                if failed == "team" and argv[:2] == ["codesign", "--display"]:
                    result.stderr = result.stderr.replace("TESTTEAM01", "WRONGTEAM0")
                elif argv[0] == failed or (failed == "stapler" and argv[0] == "xcrun"):
                    result.returncode = 1
                return result
            with self.subTest(failed=failed), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / "app"
                with self.assertRaises(ValueError):
                    ADMISSION.stage(pin, output, lambda url, limit: responses[url], run)
                self.assertFalse(output.exists())

    def test_existing_stage_is_never_overwritten(self):
        pin, _, _ = self.fixture()
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "app"
            output.mkdir()
            (output / "preserved").write_text("existing artifact")
            with self.assertRaises(ValueError):
                ADMISSION.stage(pin, output, lambda *_: self.fail("must fail before network"))
            self.assertEqual((output / "preserved").read_text(), "existing artifact")

    def test_release_wrapper_rejects_helper_overrides_before_parent_mutation(self):
        wrapper = Path(__file__).with_name("release-bundle-app.sh")
        for override in [["--skip-builtins"], ["--browser-app", "/fixture/unreviewed.app"]]:
            with self.subTest(override=override), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / "Vapor.app"
                output.mkdir()
                sentinel = output / "preserved"
                sentinel.write_text("existing parent artifact")
                result = subprocess.run(["bash", str(wrapper), "--out", str(output)] + override,
                    capture_output=True, text=True, check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("reviewed pin", result.stderr)
                self.assertEqual(sentinel.read_text(), "existing parent artifact")

    def test_embedded_verification_detects_resigning_and_link_or_mode_changes(self):
        for mutation in ["binary", "signature", "link", "mode", "root-mode", "extra", None]:
            with self.subTest(mutation=mutation), tempfile.TemporaryDirectory() as directory:
                source = Path(directory) / "source.app"
                binary = source / "Contents/MacOS/vapor-browser"
                binary.parent.mkdir(parents=True)
                source.chmod(0o755)  # The root-mode case must change permissions even under umask 077.
                binary.write_bytes(b"admitted signed executable")
                binary.chmod(0o755)
                signature = source / "Contents/_CodeSignature/CodeResources"
                signature.parent.mkdir()
                signature.write_bytes(b"admitted signature data")
                (source / "Current").symlink_to("Contents")
                embedded = Path(directory) / "embedded.app"
                shutil.copytree(source, embedded, symlinks=True)
                if mutation == "binary": (embedded / "Contents/MacOS/vapor-browser").write_bytes(b"resigned bytes")
                elif mutation == "signature": (embedded / "Contents/_CodeSignature/CodeResources").write_bytes(b"new signature")
                elif mutation == "link":
                    (embedded / "Current").unlink()
                    (embedded / "Current").symlink_to("Contents/MacOS")
                elif mutation == "mode": (embedded / "Contents/MacOS/vapor-browser").chmod(0o644)
                elif mutation == "root-mode": embedded.chmod(0o700)
                elif mutation == "extra": (embedded / "unadmitted").write_text("extra file")
                if mutation is None:
                    EMBEDDED.verify(source, embedded)
                else:
                    with self.assertRaises(ValueError): EMBEDDED.verify(source, embedded)

    def test_archive_traversal_and_escaping_links_fail_closed(self):
        for name, target in [("../outside", None), ("VaporBrowser.app/../../outside", None), ("VaporBrowser.app/link", "../../outside")]:
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "invalid.zip"
                with zipfile.ZipFile(path, "w") as archive:
                    entry = zipfile.ZipInfo(name)
                    if target is not None:
                        entry.external_attr = (stat.S_IFLNK | 0o777) << 16
                    archive.writestr(entry, target or "invalid")
                with self.assertRaises(ValueError):
                    ADMISSION.validate_archive(path)

    def test_unreviewed_or_prerelease_pin_is_rejected(self):
        pin, _, _ = self.fixture()
        for changed in [dict(pin, version="0.3.3-rc.1"), dict(pin, sha256="pending"), dict(pin, assetId=True), dict(pin, extra="override")]:
            with self.assertRaises(ValueError):
                ADMISSION.validate_pin(changed)

    def test_chained_links_and_writes_through_links_are_rejected(self):
        cases = [
            {"VaporBrowser.app/Contents/x/y": "..", "VaporBrowser.app/Contents/x/z": "y/../../../escaped"},
            {"VaporBrowser.app/Contents/a": "b", "VaporBrowser.app/Contents/b": "a"},
            {"VaporBrowser.app/Contents/x/z": "../real"},
        ]
        for links in cases:
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "unsafe.zip"
                with zipfile.ZipFile(path, "w") as archive:
                    archive.writestr("VaporBrowser.app/Contents/Info.plist", "fixture")
                    for name, target in links.items():
                        entry = zipfile.ZipInfo(name)
                        entry.external_attr = (stat.S_IFLNK | 0o777) << 16
                        archive.writestr(entry, target)
                    archive.writestr("VaporBrowser.app/Contents/x/z/payload", "unsafe write")
                with self.assertRaises(ValueError):
                    ADMISSION.validate_archive(path)

    def test_normal_framework_links_remain_supported(self):
        base = "VaporBrowser.app/Contents/Frameworks/Fixture.framework/"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "framework.zip"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("VaporBrowser.app/Contents/Info.plist", "fixture")
                archive.writestr(base + "Versions/B/Fixture", "fixture framework")
                for name, target in {"Versions/Current": "B", "Fixture": "Versions/Current/Fixture"}.items():
                    entry = zipfile.ZipInfo(base + name)
                    entry.external_attr = (stat.S_IFLNK | 0o777) << 16
                    archive.writestr(entry, target)
            ADMISSION.validate_archive(path)

    def test_case_and_unicode_aliases_cannot_hide_link_parents(self):
        for link, member in [("x", "X"), ("caf\u00e9", "cafe\u0301")]:
            with self.subTest(member=member), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "aliased.zip"
                with zipfile.ZipFile(path, "w") as archive:
                    archive.writestr("VaporBrowser.app/Contents/Info.plist", "fixture")
                    entry = zipfile.ZipInfo("VaporBrowser.app/Contents/" + link)
                    entry.external_attr = (stat.S_IFLNK | 0o777) << 16
                    archive.writestr(entry, "../real")
                    archive.writestr("VaporBrowser.app/Contents/" + member + "/payload", "unsafe write")
                with self.assertRaises(ValueError):
                    ADMISSION.validate_archive(path)


if __name__ == "__main__":
    unittest.main()
