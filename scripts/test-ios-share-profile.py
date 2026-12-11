#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

from contextlib import redirect_stdout
import io
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit


share = runpy.run_path(str(Path(__file__).with_name("ios-share-profile.py")))
team = share["TEAM"]


class DistributionProfileTests(unittest.TestCase):
    def test_inventory_reports_only_exact_bundle_capabilities_and_app_store_counts(self):
        inspect = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))["share_inventory"]
        visited = []

        def read(path):
            url = urlsplit(path)
            query = parse_qs(url.query)
            visited.append(url.path)
            if url.path == "/v1/bundleIds":
                identifier = query["filter[identifier]"][0]
                return {"data": [{"id": "fixture", "attributes": {"identifier": identifier}}] if identifier == share["APP"] else []}
            if url.path == "/v1/bundleIds/fixture/bundleIdCapabilities":
                self.assertEqual(query, {"fields[bundleIdCapabilities]": ["capabilityType"]})
                return {"data": [{"attributes": {"capabilityType": "APP_GROUPS"}}], "links": {"next": "next-page"}}
            self.assertEqual(url.path, "/v1/bundleIds/fixture/profiles")
            self.assertEqual(query, {"fields[profiles]": ["profileState,profileType"]})
            return {"data": [{"attributes": {"profileState": "ACTIVE", "profileType": kind}}
                             for kind in ("IOS_APP_DEVELOPMENT", "IOS_APP_STORE")]}

        output = io.StringIO()
        with patch.dict(inspect.__globals__, {"api": read}), redirect_stdout(output):
            inspect(None)
        self.assertEqual(len(visited), 4)
        self.assertIn("App Groups enabled=True", output.getvalue())
        self.assertIn("Push Notifications enabled=unknown (additional pages)", output.getvalue())
        self.assertIn("active App Store profiles=1", output.getvalue())
        self.assertIn(share["SHARE"] + ": Apple has no matching registration.", output.getvalue())

    @unittest.skipUnless(sys.platform == "darwin", "uses the Apple signing tool and its own public signature")
    def test_extracts_a_signing_leaf_from_real_signed_code(self):
        leaf, serial = share["signed_leaf"]("/usr/bin/codesign")
        self.assertTrue(leaf)
        self.assertGreater(share["serial_number"](serial), 0)

    def test_distribution_pin_checks_both_the_signer_and_profile(self):
        check = share["check_signer"]
        leaf = b"fixture signed leaf"
        profile = {"DeveloperCertificates": [leaf]}
        check(profile, leaf, "0A17", "a17")
        check(profile, leaf, "0A17", "")
        for certificates, serial, expected in [
            ([], "0A17", ""), ([b"other"], "0A17", ""), ([leaf], "FF", "0A17"),
            ([leaf, b"other"], "0A17", "0A17"), ([leaf], "0A17", "   "),
            ([leaf], "0A17", "00:no-serial"), ([leaf], "0A17", "0"*65),
        ]:
            with self.subTest(certificates=certificates, serial=serial, expected=expected), self.assertRaises(ValueError):
                check({"DeveloperCertificates": certificates}, leaf, serial, expected)

    def test_store_profiles_and_signed_roles(self):
        for extension, identifier in [(False, share["APP"]), (True, share["SHARE"])]:
            ent = dict(share["entitlements"](extension), **{"application-identifier": team + "." + identifier,
                       "com.apple.developer.team-identifier": team, "get-task-allow": False, "beta-reports-active": True})
            profile = {"TeamIdentifier": [team], "Entitlements": ent}
            share["validate"](ent, extension, identifier)
            share["validate_profile"](profile, extension, identifier)
            for extra in [{"ProvisionedDevices": []}, {"ProvisionedDevices": ["test-device"]}, {"ProvisionsAllDevices": True},
                          {"TeamIdentifier": ["another-team"]}, {"Entitlements": ent | {"beta-reports-active": False}}]:
                with self.subTest(extra=extra), self.assertRaises(ValueError):
                    share["validate_profile"](profile | extra, extension, identifier)
            invalid = [{"get-task-allow": True}, {share["GROUPS"]: []}, {"application-identifier": "wrong"}]
            if extension:
                invalid += [{"aps-environment": "production"}, {share["GROUPS"]: [share["GROUP"], share["MODELS"]]}]
            for change in invalid:
                with self.subTest(change=change), self.assertRaises(ValueError):
                    share["validate"](ent | change, extension, identifier)


if __name__ == "__main__":
    unittest.main()
