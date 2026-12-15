#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Tests for the provisioning gate. The kernel tests run on macOS only; the rest run anywhere."""
import copy
import datetime
import importlib.util
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("verify_provisioning", ROOT / "scripts/verify-provisioning.py")
assert SPEC and SPEC.loader
GATE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GATE)

NOW = datetime.datetime(2026, 12, 8, tzinfo=datetime.timezone.utc)
TEAM = "8AAP53VTW3"
BUNDLE = "town.vapor.mac"
TIME_SENSITIVE = "com.apple.developer.usernotifications.time-sensitive"
GROUPS = "com.apple.security.application-groups"


def committed():
    with GATE.ENTITLEMENTS.open("rb") as source:
        return GATE.decode_profile(GATE.PROFILE), plistlib.load(source)


class ProfileTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.profile, cls.entitlements = committed()

    def run_check(self, profile=None, entitlements=None, bundle=BUNDLE, **kwargs):
        return GATE.check(profile or self.profile, entitlements or self.entitlements, bundle, now=NOW, **kwargs)

    def test_committed_profile_grants_committed_entitlements(self):
        log = GATE.check_repo()
        self.assertIn(f"granted {TIME_SENSITIVE}", log)
        self.assertEqual(self.profile["UUID"], "127f8b16-5a66-4efc-a21c-21a42cc5a7d9")
        self.assertEqual(self.profile["Entitlements"]["com.apple.application-identifier"], f"{TEAM}.{BUNDLE}")
        self.assertIs(self.entitlements[TIME_SENSITIVE], True)

    def test_bundle_identifier_is_read_from_the_bundler(self):
        self.assertEqual(GATE.bundle_id_from_script(GATE.BUNDLE_SCRIPT.read_text()), BUNDLE)

    def test_the_profile_certificate_passes_and_any_other_fails(self):
        leaf = bytes(self.profile["DeveloperCertificates"][0])
        self.assertTrue(any("signing certificate" in line for line in self.run_check(leaf_der=leaf, signing_team=TEAM)))
        with self.assertRaisesRegex(GATE.ProvisioningError, "not in the profile"):
            self.run_check(leaf_der=leaf + b"\0")
        with self.assertRaisesRegex(GATE.ProvisioningError, "signed by team"):
            self.run_check(leaf_der=leaf, signing_team="ABCDE12345")

    def test_ungranted_restricted_entitlements_fail(self):
        for key, value in [("com.apple.developer.aps-environment", "production"),
                           ("com.apple.developer.icloud-services", ["CloudKit"]),
                           ("com.apple.private.tcc.allow", ["kTCCServiceMicrophone"]),
                           ("keychain-access-groups", ["ABCDE12345.shared"])]:
            with self.subTest(key=key), self.assertRaisesRegex(GATE.ProvisioningError, "does not grant"):
                self.run_check(entitlements={**self.entitlements, key: value})

    def test_wildcard_grants_cover_matching_claims(self):
        groups = [f"{TEAM}.town.vapor.mac", f"{TEAM}.town.vapor.mac.speech-session"]
        self.run_check(entitlements={**self.entitlements, "keychain-access-groups": groups})
        with self.assertRaisesRegex(GATE.ProvisioningError, "does not grant"):
            self.run_check(entitlements={**self.entitlements, "keychain-access-groups": groups + ["OTHER12345.shared"]})

    def test_profile_without_the_time_sensitive_grant_fails(self):
        profile = copy.deepcopy(self.profile)
        del profile["Entitlements"][TIME_SENSITIVE]
        with self.assertRaisesRegex(GATE.ProvisioningError, TIME_SENSITIVE):
            self.run_check(profile=profile)
        profile["Entitlements"][TIME_SENSITIVE] = False
        with self.assertRaisesRegex(GATE.ProvisioningError, TIME_SENSITIVE):
            self.run_check(profile=profile)

    def test_app_must_claim_time_sensitive(self):
        entitlements = dict(self.entitlements)
        del entitlements[TIME_SENSITIVE]
        with self.assertRaisesRegex(GATE.ProvisioningError, "does not claim"):
            self.run_check(entitlements=entitlements)

    def test_identifiers_must_match_bundle_and_team(self):
        with self.assertRaisesRegex(GATE.ProvisioningError, "application identifier"):
            self.run_check(bundle="town.vapor.browser")
        for key, value in [("com.apple.application-identifier", f"{TEAM}.town.vapor.browser"),
                           ("com.apple.developer.team-identifier", "ABCDE12345")]:
            with self.subTest(key=key), self.assertRaises(GATE.ProvisioningError):
                self.run_check(entitlements={**self.entitlements, key: value})
        for key in ["com.apple.application-identifier", "com.apple.developer.team-identifier"]:
            entitlements = dict(self.entitlements)
            del entitlements[key]
            with self.subTest(missing=key), self.assertRaises(GATE.ProvisioningError):
                self.run_check(entitlements=entitlements)

    def test_expiry_and_profile_kind(self):
        for days in [-1, 0, 364]:
            profile = copy.deepcopy(self.profile)
            profile["ExpirationDate"] = (NOW + datetime.timedelta(days=days)).replace(tzinfo=None)
            with self.subTest(days=days), self.assertRaisesRegex(GATE.ProvisioningError, "expires"):
                self.run_check(profile=profile)
        for change in [{"ProvisionsAllDevices": False}, {"ProvisionedDevices": ["00008103-000000000000001E"]},
                       {"Platform": ["iOS"]}, {"TeamIdentifier": ["ABCDE12345"]}, {"TeamIdentifier": []}]:
            with self.subTest(change=change), self.assertRaises(GATE.ProvisioningError):
                self.run_check(profile={**copy.deepcopy(self.profile), **change})

    def test_app_groups(self):
        self.assertIn(f"granted app group {TEAM}.com.hraness.models", self.run_check())
        profile = copy.deepcopy(self.profile)
        del profile["Entitlements"][GROUPS]
        with self.assertRaisesRegex(GATE.ProvisioningError, "does not grant app group"):
            self.run_check(profile=profile)
        with self.assertRaisesRegex(GATE.ProvisioningError, "does not grant app group"):
            self.run_check(entitlements={**self.entitlements, GROUPS: ["group.com.hraness.models"]})
        profile = copy.deepcopy(self.profile)
        profile["Entitlements"][GROUPS] = [f"{TEAM}.*", "group.com.hraness.models"]
        log = self.run_check(profile=profile, entitlements={
            **self.entitlements, GROUPS: [f"{TEAM}.com.hraness.models", "group.com.hraness.models"]})
        self.assertIn("granted app group group.com.hraness.models", log)

    def test_launch_line_reports_validation(self):
        self.assertTrue(GATE.validated("Vapor launch check: ok cs_flags=0x22011311 entitlements_validated=yes"))
        for line in ["Vapor launch check: ok cs_flags=0x22011311 entitlements_validated=no",
                     "Vapor launch check: ok cs_flags=0x22011311",
                     "Vapor launch check: ok entitlements_validated=yesno"]:
            self.assertFalse(GATE.validated(line), line)

    def test_unrestricted_claims_need_no_grant(self):
        self.run_check(entitlements={**self.entitlements, "com.apple.security.cs.disable-library-validation": True})


@unittest.skipUnless(shutil.which("openssl"), "needs openssl to make a fixture profile")
class DecodeTests(unittest.TestCase):
    def _fixture_cert_hashes(self):
        if sys.platform != "darwin" or not shutil.which("security"):
            return None
        result = subprocess.run(
            ["security", "find-certificate", "-a", "-c", "fixture", "-Z"],
            capture_output=True,
            text=True,
        )
        self.assertIn(
            result.returncode,
            (0, 44),
            f"security find-certificate failed ({result.returncode}): {result.stderr.strip()}",
        )
        return [line.strip() for line in result.stdout.splitlines() if line.startswith("SHA-1 hash:")]

    def _keychain_list(self):
        if sys.platform != "darwin" or not shutil.which("security"):
            return None
        result = subprocess.run(
            ["security", "list-keychains"],
            check=True,
            capture_output=True,
            text=True,
        )
        return [line.strip() for line in result.stdout.splitlines() if line.strip()]

    @staticmethod
    def _make_signed_fixture(scratch, profile):
        fixture = copy.deepcopy(profile)
        fixture["Name"] = "Fixture"
        (scratch / "content.plist").write_bytes(plistlib.dumps(fixture))
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=fixture",
                        "-days", "1", "-keyout", scratch / "key.pem", "-out", scratch / "cert.pem"],
                       check=True, capture_output=True)
        subprocess.run(["openssl", "cms", "-sign", "-nodetach", "-binary", "-outform", "DER",
                        "-in", scratch / "content.plist", "-signer", scratch / "cert.pem",
                        "-inkey", scratch / "key.pem", "-out", scratch / "fixture.provisionprofile"],
                       check=True, capture_output=True)
        return scratch / "fixture.provisionprofile"

    def test_fixture_profile_round_trips_and_garbage_fails(self):
        profile, _ = committed()
        before_certs = self._fixture_cert_hashes()
        with tempfile.TemporaryDirectory() as scratch:
            scratch = pathlib.Path(scratch)
            signed = self._make_signed_fixture(scratch, profile)
            self.assertEqual(GATE.decode_profile(signed)["Name"], "Fixture")
            if before_certs is not None:
                self.assertEqual(
                    self._fixture_cert_hashes(),
                    before_certs,
                    "decode_profile must never import signer certificates into the macOS keychain",
                )
            (scratch / "garbage.provisionprofile").write_bytes(b"not a profile")
            with self.assertRaises(GATE.ProvisioningError):
                GATE.decode_profile(scratch / "garbage.provisionprofile")

    @unittest.skipUnless(
        sys.platform == "darwin" and shutil.which("security"),
        "needs macOS security CLI to exercise fallback",
    )
    def test_security_fallback_decodes_without_touching_login_keychain(self):
        profile, _ = committed()
        before_certs = self._fixture_cert_hashes()
        before_keychains = self._keychain_list()
        real_which = shutil.which

        def hide_openssl(cmd, *args, **kwargs):
            if cmd == "openssl":
                return None
            return real_which(cmd, *args, **kwargs)

        with tempfile.TemporaryDirectory() as scratch:
            scratch = pathlib.Path(scratch)
            signed = self._make_signed_fixture(scratch, profile)
            with mock.patch.object(GATE.shutil, "which", side_effect=hide_openssl):
                self.assertEqual(GATE.decode_profile(signed)["Name"], "Fixture")
            self.assertEqual(
                self._fixture_cert_hashes(),
                before_certs,
                "security fallback must never import signer certificates into the macOS keychain",
            )
            self.assertEqual(
                self._keychain_list(),
                before_keychains,
                "security fallback must never alter the user's keychain search list",
            )


LAUNCHER = r'''
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--launch-check") == 0) { puts("%s"); return %d; }
    return 3;
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("codesign"), "exercises the macOS kernel")
class KernelTests(unittest.TestCase):
    """The gate's exec check against real AMFI decisions, with fixture bundles."""

    def bundle(self, root, name, output=GATE.LAUNCH_OK, status=0):
        app = pathlib.Path(root) / f"{name}.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        source = pathlib.Path(root) / f"{name}.c"
        source.write_text(LAUNCHER % (output, status))
        subprocess.run(["xcrun", "clang", "-o", app / "Contents/MacOS/Vapor", source], check=True)
        with (app / "Contents/Info.plist").open("wb") as target:
            plistlib.dump({"CFBundleIdentifier": BUNDLE, "CFBundleExecutable": "Vapor"}, target)
        return app

    def sign(self, app, *arguments):
        subprocess.run(["codesign", "--force", "--sign", "-", *arguments, app], check=True, capture_output=True)

    def test_accepted_launch_passes(self):
        with tempfile.TemporaryDirectory() as root:
            app = self.bundle(root, "Plain")
            self.sign(app)
            self.assertEqual(GATE.launch(app), [GATE.LAUNCH_OK])

    def test_kernel_kill_fails_the_gate(self):
        # Restricted entitlements on an ad-hoc signature: AMFI kills the process at exec,
        # the same way it would for a Developer ID build whose profile does not match.
        with tempfile.TemporaryDirectory() as root:
            app = self.bundle(root, "Restricted")
            shutil.copyfile(GATE.PROFILE, app / "Contents/embedded.provisionprofile")
            self.sign(app, "--options", "runtime", "--entitlements", GATE.ENTITLEMENTS)
            self.assertEqual(GATE.signed_entitlements(app)[TIME_SENSITIVE], True)
            with self.assertRaisesRegex(GATE.ProvisioningError, "killed"):
                GATE.launch(app)
            with self.assertRaisesRegex(GATE.ProvisioningError, "no certificates"):
                GATE.check_app(app)

    def test_kernel_canary_requires_a_kill(self):
        with tempfile.TemporaryDirectory() as root:
            app = self.bundle(root, "Plain")
            self.sign(app)
            log = GATE.kernel_canary(app)
            self.assertTrue(log[0].startswith("kernel canary: an ad-hoc build claiming the same entitlements was killed"))
            original = GATE.ENTITLEMENTS
            unrestricted = pathlib.Path(root) / "unrestricted.entitlements"
            unrestricted.write_bytes(plistlib.dumps({"com.apple.security.automation.apple-events": True}))
            GATE.ENTITLEMENTS = unrestricted
            try:
                with self.assertRaisesRegex(GATE.ProvisioningError, "does not enforce"):
                    GATE.kernel_canary(app)
            finally:
                GATE.ENTITLEMENTS = original

    def test_wrong_output_or_status_fails(self):
        with tempfile.TemporaryDirectory() as root:
            for name, output, status in [("Silent", "", 0), ("Failing", GATE.LAUNCH_OK, 1)]:
                app = self.bundle(root, name, output, status)
                self.sign(app)
                with self.subTest(name=name), self.assertRaisesRegex(GATE.ProvisioningError, "exited"):
                    GATE.launch(app)

    def test_unsigned_mode_rejects_an_embedded_profile(self):
        with tempfile.TemporaryDirectory() as root:
            app = self.bundle(root, "Plain")
            shutil.copyfile(GATE.PROFILE, app / "Contents/embedded.provisionprofile")
            self.sign(app)
            with self.assertRaisesRegex(GATE.ProvisioningError, "must not embed"):
                GATE.main(["verify-provisioning.py", "unsigned", str(app)])


if __name__ == "__main__":
    unittest.main(verbosity=1)
