#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

from pathlib import Path
import runpy
import unittest


share = runpy.run_path(str(Path(__file__).with_name("ios-share-profile.py")))
team = share["TEAM"]


class DistributionProfileTests(unittest.TestCase):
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
