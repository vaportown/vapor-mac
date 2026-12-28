#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

"""Exercise the hosted SDK metadata check without credentials or networking."""
import io
import json
from pathlib import Path
import runpy
import subprocess
import unittest
from unittest.mock import patch


SDK = runpy.run_path(str(Path(__file__).with_name("check-app-core-sdk.py")))
PIN = json.loads((SDK["ROOT"] / "Resources/Builtins/app-core-release.json").read_bytes())
TAG = "repos/vaportown/vapor/releases/tags/" + PIN["tag"]


def unavailable():
    return subprocess.CalledProcessError(1, "gh", stderr=(
        b"error connecting to api.github.com\ncheck your internet connection or https://githubstatus.com\n"
    ))


@patch.dict("os.environ", {"GH_TOKEN": "fixture"}, clear=True)
@patch("sys.stderr", new=io.StringIO())
@patch("time.sleep")
@patch("subprocess.check_output")
class SDKReleaseTests(unittest.TestCase):
    def test_retries_the_same_read_after_connection_failure_and_timeout(self, read, sleep):
        read.side_effect = [unavailable(), subprocess.TimeoutExpired("gh", 45), b'{"immutable":true}']
        self.assertEqual(SDK["github_metadata"](TAG), {"immutable": True})
        self.assertEqual(read.call_count, 3)
        self.assertEqual(sleep.call_count, 2)
        for call in read.call_args_list:
            self.assertEqual(call.args[0], ["gh", "api", "--hostname", "github.com", TAG])
            self.assertEqual(call.kwargs["timeout"], 45)

    def test_stops_after_three_failures(self, read, sleep):
        read.side_effect = unavailable()
        with self.assertRaises(subprocess.CalledProcessError):
            SDK["github_metadata"](TAG)
        self.assertEqual(read.call_count, 3)
        self.assertEqual(sleep.call_count, 2)

    def test_retries_a_service_outage_but_stops_on_access_denial(self, read, sleep):
        read.side_effect = [
            subprocess.CalledProcessError(1, "gh", stderr=b"gh: Service Unavailable (HTTP 503)"),
            subprocess.CalledProcessError(1, "gh", stderr=b"gh: Forbidden (HTTP 403)"),
        ]
        with self.assertRaises(subprocess.CalledProcessError) as raised:
            SDK["github_metadata"](TAG)
        self.assertIn(b"HTTP 403", raised.exception.stderr)
        self.assertEqual(read.call_count, 2)
        sleep.assert_called_once()

    def test_missing_release_and_malformed_metadata_fail_immediately(self, read, sleep):
        read.side_effect = [subprocess.CalledProcessError(1, "gh", stderr=b"gh: Not Found (HTTP 404)"), b"{"]
        with self.assertRaises(subprocess.CalledProcessError):
            SDK["github_metadata"](TAG)
        with self.assertRaises(json.JSONDecodeError):
            SDK["github_metadata"](TAG)
        self.assertEqual(read.call_count, 2)
        sleep.assert_not_called()

    def test_recovery_does_not_excuse_an_incorrect_archive_digest(self, read, sleep):
        release = dict(immutable=True, draft=False, prerelease=False,
                       assets=[dict(name="VaporAppCore.xcframework.zip", digest="sha256:" + "0" * 64)])
        read.side_effect = [unavailable(), json.dumps(release).encode(), json.dumps({"sha": PIN["source_commit"]}).encode()]
        with patch("sys.argv", ["check-app-core-sdk.py", "--release"]), \
                self.assertRaisesRegex(SystemExit, "Published asset checksum differs from pin: VaporAppCore"):
            SDK["main"]()
        self.assertEqual(read.call_count, 3)
        sleep.assert_called_once()


if __name__ == "__main__":
    unittest.main()
