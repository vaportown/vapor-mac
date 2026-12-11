#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

from contextlib import redirect_stdout
import base64
import datetime
import io
import plistlib
import subprocess
import tempfile
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlsplit


share = runpy.run_path(str(Path(__file__).with_name("ios-share-profile.py")))
team = share["TEAM"]


class DistributionProfileTests(unittest.TestCase):
    def test_inventory_reports_the_active_main_profile_certificate_from_resource_linkage(self):
        inspect = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))["share_inventory"]
        visited = []

        def read(path, **kwargs):
            url = urlsplit(path)
            query = parse_qs(url.query)
            visited.append(url.path)
            if url.path == "/v1/bundleIds":
                identifier = query["filter[identifier]"][0]
                return {"data": [{"id": "fixture", "attributes": {"identifier": identifier}}] if identifier == share["APP"] else []}
            if url.path == "/v1/bundleIds/fixture/bundleIdCapabilities":
                self.assertEqual(query, {"fields[bundleIdCapabilities]": ["capabilityType"]})
                return {"data": [{"attributes": {"capabilityType": "APP_GROUPS"}}], "links": {"next": "next-page"}}
            if url.path == "/v1/profiles/current/relationships/certificates":
                self.assertEqual(query, {"limit": ["200"]})
                return {"data": [{"type": "certificates", "id": "existing-cert"}]}
            if url.path == "/v1/certificates/existing-cert":
                self.assertEqual(query, {"fields[certificates]": ["serialNumber"]})
                return {"data": {"type": "certificates", "id": "existing-cert",
                                 "attributes": {"serialNumber": "71a0b4"}}}
            self.assertEqual(url.path, "/v1/bundleIds/fixture/profiles")
            self.assertEqual(query, {"fields[profiles]": ["profileState,profileType,uuid,profileContent"], "limit": ["200"]})
            return {"data": [
                {"id": identifier, "attributes": {"profileState": state, "profileType": kind}}
                for identifier, state, kind in [("dev", "ACTIVE", "IOS_APP_DEVELOPMENT"),
                                               ("expired", "INVALID", "IOS_APP_STORE"),
                                               ("current", "ACTIVE", "IOS_APP_STORE")]]}

        output = io.StringIO()
        with patch.dict(inspect.__globals__, {"api": read}), redirect_stdout(output):
            inspect(None)
        self.assertEqual(len(visited), 6)
        self.assertIn("profile ID=current; certificate ID=existing-cert; serial=71A0B4", output.getvalue())
        self.assertIn("App Groups enabled=True", output.getvalue())
        self.assertIn("Push Notifications enabled=unknown (additional pages)", output.getvalue())
        self.assertIn("active App Store profiles=1", output.getvalue())
        self.assertIn(share["SHARE"] + ": Apple has no matching registration.", output.getvalue())

    def test_bundle_scoped_managed_profile_supplies_its_only_public_signer(self):
        report = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))["report_main_profile_signer"]
        uuid = "11111111-1111-4111-a111-111111111111"
        with tempfile.TemporaryDirectory() as directory:
            key, cert = (str(Path(directory, n)) for n in ("fixture.key", "fixture.pem"))
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=Fixture",
                            "-days", "1", "-set_serial", "0xAB1234", "-keyout", key, "-out", cert],
                           check=True, capture_output=True)
            der = subprocess.check_output(["openssl", "x509", "-in", cert, "-outform", "DER"])
            second = subprocess.check_output(["openssl", "req", "-new", "-x509", "-key", key, "-subj", "/CN=Second fixture",
                                              "-days", "1", "-set_serial", "0xCD1234", "-outform", "DER"])
            profile = {"UUID": uuid, "TeamIdentifier": [team], "DeveloperCertificates": [der],
                       "ExpirationDate": datetime.datetime(2050, 1, 1),
                       "Entitlements": {"application-identifier": team + "." + share["APP"],
                                        "com.apple.developer.team-identifier": team, "beta-reports-active": True,
                                        "get-task-allow": False}}
            for override in ({}, {"DeveloperCertificates": [der, second]}, {"TeamIdentifier": ["wrong"]}, {"UUID": "different"},
                             {"DeveloperCertificates": [der, der]}, {"ProvisionedDevices": []},
                             {"ExpirationDate": datetime.datetime(2000, 1, 1)},
                             {"Entitlements": profile["Entitlements"] | {"get-task-allow": True}},
                             {"Entitlements": profile["Entitlements"] | {"application-identifier": team + ".other"}}):
                with self.subTest(override=list(override)):
                    encoded = subprocess.run(["openssl", "cms", "-sign", "-stream", "-nodetach", "-binary", "-outform", "DER",
                                              "-signer", cert, "-inkey", key], input=plistlib.dumps(profile | override),
                                             check=True, capture_output=True).stdout
                    content = base64.encodebytes(encoded).decode().replace("\n", " \t\r\n")
                    row = {"id": "managed", "attributes": {"uuid": uuid, "profileContent": content}}
                    out = io.StringIO()
                    def eligible(path, **kwargs):
                        self.assertEqual(override.get("DeveloperCertificates"), [der, second])
                        url = urlsplit(path)
                        self.assertEqual(url.path, "/v1/certificates")
                        self.assertEqual(parse_qs(url.query)["filter[serialNumber]"], ["AB1234,CD1234"])
                        return {"data": [{"type": "certificates", "id": "first", "attributes": {"serialNumber": "ab1234"}},
                                         {"type": "certificates", "id": "unrelated", "attributes": {"serialNumber": "FE"}}]}

                    with patch.dict(report.__globals__, {"api": eligible}), redirect_stdout(out):
                        report([row], False)
                    self.assertNotIn(content, out.getvalue())
                    self.assertEqual("embedded certificate serial=AB1234" in out.getvalue(), not override)
                    self.assertEqual("signer not identified" in out.getvalue(), bool(override))
                    if override.get("DeveloperCertificates") == [der, second]:
                        self.assertIn("eligible public certificate serials=AB1234,CD1234", out.getvalue())
                        self.assertIn("eligible certificate ID=first; serial=AB1234", out.getvalue())
                        self.assertNotIn("unrelated", out.getvalue())
                    if override:
                        self.assertIn("UUID=" + uuid, out.getvalue())

    def test_real_apple_profile_cms_verifies_before_checking_the_app_identity(self):
        inventory = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))
        profile = Path(__file__).resolve().parents[1] / "Resources" / "Vapor.provisionprofile"
        base64_profile = base64.b64encode(profile.read_bytes()).decode()
        with self.assertRaisesRegex(ValueError, "profile UUID differs"):
            inventory["embedded_signer_serials"]({"profileContent": base64_profile, "uuid": "unrelated"})

    def test_invalid_payload_reports_a_safe_stage_and_recovers_from_managed_relationship_404(self):
        report = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))["report_main_profile_signer"]
        uuid = "11111111-1111-4111-a111-111111111111"
        row = {"id": "managed", "attributes": {"uuid": uuid, "profileContent": "private%payload"}}

        def read(path, **kwargs):
            url = urlsplit(path)
            if url.path == "/v1/profiles/managed/relationships/certificates":
                self.assertTrue(kwargs.get("missing_ok"))
                return None
            self.assertEqual(url.path, "/v1/profiles")
            query = parse_qs(url.query)
            self.assertEqual(query["filter[id]"], ["managed"])
            self.assertEqual(query["include"], ["bundleId,certificates"])
            return {"data": [{"type": "profiles", "id": "managed",
                              "attributes": {"uuid": uuid, "profileType": "IOS_APP_STORE", "profileState": "ACTIVE"},
                              "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": "app"}},
                                                "certificates": {"data": [{"type": "certificates", "id": "existing"}],
                                                                 "meta": {"paging": {"total": 1}}}}}],
                    "included": [{"type": "bundleIds", "id": "app", "attributes": {"identifier": share["APP"]}},
                                 {"type": "certificates", "id": "existing", "attributes": {"serialNumber": "00f1"}}]}

        output = io.StringIO()
        with patch.dict(report.__globals__, {"api": read}), redirect_stdout(output):
            report([row], False)
        self.assertIn("UUID=" + uuid, output.getvalue())
        self.assertIn("invalid base64", output.getvalue())
        self.assertIn("certificate ID=existing; serial=00F1", output.getvalue())
        self.assertNotIn("private", output.getvalue())

        def mismatched(path, **kwargs):
            result = read(path, **kwargs)
            if result:
                result["included"][0]["attributes"]["identifier"] = "other.app"
            return result

        output = io.StringIO()
        with patch.dict(report.__globals__, {"api": mismatched}), redirect_stdout(output):
            report([row], False)
        self.assertIn("signer not identified", output.getvalue())
        self.assertNotIn("certificate ID=", output.getvalue())

    def test_incomplete_or_ambiguous_profile_and_certificate_lists_do_not_identify_a_signer(self):
        inspect = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))["share_inventory"]
        profile = {"id": "current", "attributes": {"profileState": "ACTIVE", "profileType": "IOS_APP_STORE"}}
        certificate = {"type": "certificates", "id": "existing-cert"}
        for profiles, certificates in [
            ({"data": [profile], "links": {"next": "another-page"}}, None),
            ({"data": [profile, dict(profile, id="other")]}, None),
            ({"data": []}, None),
            ({"data": [profile]}, {"data": [certificate], "links": {"next": "another-page"}}),
            ({"data": [profile]}, {"data": [certificate, dict(certificate, id="second-cert")]}),
            ({"data": [profile]}, {"data": []}),
            ({"data": [profile]}, {"data": [{"type": "profiles", "id": "wrong-type"}]}),
            ({"data": [profile]}, {"data": [{"type": "certificates"}]}),
        ]:
            def read(path, **kwargs):
                url = urlsplit(path)
                if url.path == "/v1/bundleIds":
                    identifier = parse_qs(url.query)["filter[identifier]"][0]
                    return {"data": [{"id": "app", "attributes": {"identifier": identifier}}]
                            if identifier == share["APP"] else []}
                if url.path == "/v1/bundleIds/app/bundleIdCapabilities":
                    return {"data": []}
                if url.path == "/v1/bundleIds/app/profiles":
                    return profiles
                self.assertEqual(url.path, "/v1/profiles/current/relationships/certificates")
                self.assertIsNotNone(certificates)
                return certificates

            output = io.StringIO()
            with self.subTest(profiles=profiles, certificates=certificates), patch.dict(inspect.__globals__, {"api": read}), redirect_stdout(output):
                inspect(None)
                self.assertIn("signer not identified", output.getvalue())
                self.assertNotIn("certificate ID=", output.getvalue())

    def test_certificate_serial_must_belong_to_the_linked_identity(self):
        report = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))["report_main_profile_signer"]
        certificate = {"type": "certificates", "id": "selected", "attributes": {"serialNumber": "ab"}}
        for record in [dict(certificate, id="other"), dict(certificate, type="profiles"),
                       dict(certificate, attributes={}), dict(certificate, attributes={"serialNumber": "non-hex"})]:
            def read(path, **kwargs):
                if path == "/v1/profiles/current/relationships/certificates?limit=200":
                    return {"data": [{"type": "certificates", "id": "selected"}]}
                self.assertEqual(urlsplit(path).path, "/v1/certificates/selected")
                self.assertEqual(parse_qs(urlsplit(path).query), {"fields[certificates]": ["serialNumber"]})
                return {"data": record}

            output = io.StringIO()
            with self.subTest(record=record), patch.dict(report.__globals__, {"api": read}), redirect_stdout(output):
                report([{"id": "current"}], False)
                self.assertIn("signer not identified", output.getvalue())
                self.assertNotIn("certificate ID=", output.getvalue())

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

    def test_original_allowed_serials_pin_the_actual_leaf_and_both_profile_candidates(self):
        check = share["check_signer"]
        def serial(der):
            return {b"used": "A1", b"old": "B2", b"new": "C3"}[der]
        with patch.dict(check.__globals__, {"certificate_serial": serial}):
            check({"DeveloperCertificates": [b"used", b"old"]}, b"used", "A1", "a1", "00a1,b2")
            for certs, expected, allowed in [([b"used", b"new"], "A1", "A1,B2"), ([b"used"], "B2", "A1,B2"),
                                            ([b"used"], "", "A1,B2"), ([b"used"], "A1", "B2"),
                                            ([b"used"], "A1", "A1,"), ([b"used"], "A1", "GG")]:
                with self.subTest(certs=certs, expected=expected, allowed=allowed), self.assertRaises(ValueError):
                    check({"DeveloperCertificates": certs}, b"used", "A1", expected, allowed)

    def test_only_apple_managed_certificate_metadata_type_error_is_optional(self):
        helper = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))["api"]
        detail = b'{"errors":[{"code":"ENTITY_ERROR","detail":"The Certificate type is not valid."}]}'
        for path, method, optional, message, ignored in [
            ("/v1/certificates/APPLESIGN1?fields=test", "GET", True, detail, True),
            ("/v1/certificates/APPLESIGN1", "GET", False, detail, False),
            ("/v1/certificates/APPLESIGN1", "GET", True, b'{"errors":[]}', False),
            ("/v1/certificates/APPLESIGN1", "GET", True, b'{"errors":[{"code":"FORBIDDEN"}]}', False),
            ("/v1/profiles", "POST", True, detail, False),
        ]:
            error = HTTPError("https://api.example.invalid", 409, "Conflict", {}, io.BytesIO(message))
            with self.subTest(path=path, method=method, optional=optional, message=message), patch.dict(helper.__globals__, {"token": lambda: "fixture"}), patch("urllib.request.urlopen", side_effect=error):
                if ignored:
                    self.assertIsNone(helper(path, method, missing_ok=optional))
                else:
                    with self.assertRaises(SystemExit):
                        helper(path, method, missing_ok=optional)

    def test_explicit_profile_issue_only_posts_once_and_verifies_exact_bundle_and_certificate(self):
        module = runpy.run_path(str(Path(__file__).with_name("ios-profile-issuance.py")))
        issue = module["issue"]
        cert_id, bundle_id = "APPLESIGN1", "APPLEBUND1"
        uuid = "11111111-1111-4111-a111-111111111111"
        name = f"Vapor {share['SHARE']} App Store {cert_id}"
        record = {"type": "profiles", "id": "profile", "attributes": {"profileContent": "fixture", "uuid": uuid,
                  "name": name, "profileState": "ACTIVE", "profileType": "IOS_APP_STORE"}}
        saved = []
        writes = []

        def provider(path, method="GET", body=None, **kwargs):
            url = urlsplit(path)
            if method == "POST":
                self.assertEqual(path, "/v1/profiles")
                self.assertIs(kwargs.get("retry"), False)
                self.assertEqual(body["data"]["relationships"], {"bundleId": {"data": {"type": "bundleIds", "id": bundle_id}},
                                 "certificates": {"data": [{"type": "certificates", "id": cert_id}]}})
                self.assertEqual(body["data"]["attributes"], {"name": name, "profileType": "IOS_APP_STORE"})
                writes.append(path)
                saved.append(record)
                return {"data": {"id": "profile"}}
            self.assertEqual(method, "GET")
            if url.path == "/v1/certificates/" + cert_id:
                self.assertTrue(kwargs.get("missing_ok"))
                return None
            if url.path == "/v1/bundleIds":
                self.assertEqual(parse_qs(url.query)["filter[identifier]"], [share["SHARE"]])
                return {"data": [{"id": bundle_id, "type": "bundleIds", "attributes": {"identifier": share["SHARE"]}}]}
            self.assertEqual(url.path, "/v1/bundleIds/" + bundle_id + "/profiles")
            return {"data": saved}

        grants = share["entitlements"](True) | {"application-identifier": team + "." + share["SHARE"],
                                                 "com.apple.developer.team-identifier": team, "beta-reports-active": True}
        receipt = {"TeamIdentifier": [team], "Entitlements": grants, "DeveloperCertificates": [b"fixture"]}
        def verified(attrs, identifier):
            self.assertEqual(attrs, record["attributes"])
            self.assertEqual(identifier, share["SHARE"])
            return receipt

        with patch.dict(issue.__globals__, {"api": provider}), patch.dict(module["apple"], {
            "verified_store_profile": verified, "profile_certificate_serials": lambda _p: ["A1"]
        }), redirect_stdout(io.StringIO()):
            issue("share", cert_id, "A1", "A1,B2")
            issue("share", cert_id, "A1", "A1,B2")
            with self.assertRaisesRegex(ValueError, "not bound"):
                issue("share", cert_id, "B2", "A1,B2")
            grants[share["GROUPS"]] = ["unrelated"]
            with self.assertRaisesRegex(ValueError, "entitlement"):
                issue("share", cert_id, "A1", "A1,B2")
        self.assertEqual(writes, ["/v1/profiles"])

    def test_nested_code_and_its_app_share_the_same_leaf_even_without_an_explicit_pin(self):
        import plistlib

        verify = share["verify"]
        sample = plistlib.dumps({"DeveloperCertificates": [b"extension", b"app"]})
        common = {"validate": lambda *args: None, "validate_profile": lambda *args: None}
        with patch.dict(verify.__globals__, common), patch("subprocess.run"), patch("subprocess.check_output", return_value=sample):
            with patch.dict(verify.__globals__, {"signed_leaf": lambda p: (b"app", "FA")}), redirect_stdout(io.StringIO()):
                verify(Path("/fixture/Vapor.app"))
            distinct = lambda path: (b"extension", "EA") if path.suffix == ".appex" else (b"app", "FA")
            with patch.dict(verify.__globals__, {"signed_leaf": distinct}), redirect_stdout(io.StringIO()), self.assertRaises(ValueError):
                verify(Path("/fixture/Vapor.app"))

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
