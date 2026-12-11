#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT
"""Issue the two Vapor iOS App Store profiles using an explicitly selected, existing certificate."""

import argparse
import hashlib
from pathlib import Path
import re
import runpy
from urllib.parse import urlencode


apple = runpy.run_path(str(Path(__file__).with_name("ios-testflight.py")))
share = runpy.run_path(str(Path(__file__).with_name("ios-share-profile.py")))
api = apple["api"]


def list_profiles(bundle_id):
    query = urlencode({"fields[profiles]": "name,uuid,profileType,profileState,profileContent", "limit": 200})
    page = api("/v1/bundleIds/" + bundle_id + "/profiles?" + query)
    if page.get("links", {}).get("next"):
        raise ValueError("Incomplete bundle profile list")
    return page["data"]


def issue(target, cert_id, expected, allowed):
    if target not in ("share", "app"):
        raise ValueError("Unknown profile target")
    share["allowed_signers"](allowed, expected)
    if not re.fullmatch(r"[A-Z0-9]{10}", cert_id):
        raise ValueError("Invalid existing Apple certificate resource ID")
    extension = target == "share"
    bundle = share["SHARE"] if extension else share["APP"]
    cert = api("/v1/certificates/" + cert_id + "?" + urlencode({"fields[certificates]": "serialNumber"}), missing_ok=True)
    # The portal lists managed certificate IDs that Apple may hide from its public API.
    # The create request can reference only this existing ID. Verify the resulting signed profile.
    if cert is not None:
        record = cert["data"]
        if (record.get("id") != cert_id or record.get("type") != "certificates"
                or share["serial_number"](record["attributes"]["serialNumber"]) != share["serial_number"](expected)):
            raise ValueError("The existing certificate resource differs from the requested serial")
    query = urlencode({"filter[identifier]": bundle, "fields[bundleIds]": "identifier,platform"})
    page = api("/v1/bundleIds?" + query)
    matches = [row for row in page["data"] if row.get("type") == "bundleIds" and row["attributes"]["identifier"] == bundle]
    if len(matches) != 1 or page.get("links", {}).get("next"):
        raise ValueError("Cannot identify the exact bundle registration")
    bundle_id = matches[0]["id"]
    if not re.fullmatch(r"[A-Z0-9]{10}", bundle_id):
        raise ValueError("Invalid Apple bundle resource ID")

    name = f"Vapor {bundle} App Store {cert_id}"
    existing = [row for row in list_profiles(bundle_id) if row["attributes"].get("name") == name]
    if len(existing) > 1:
        raise ValueError("Multiple profiles have the requested name")
    if existing:
        record = existing[0]
    else:
        body = {"data": {"type": "profiles", "attributes": {"name": name, "profileType": "IOS_APP_STORE"},
                         "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bundle_id}},
                                           "certificates": {"data": [{"type": "certificates", "id": cert_id}]}}}}
        result = api("/v1/profiles", "POST", body, retry=False)
        created = result["data"]
        matches = [row for row in list_profiles(bundle_id) if row.get("id") == created.get("id")]
        if len(matches) != 1:
            raise ValueError("Created profile is not yet listed under the target bundle; repeat this operation to verify it")
        record = matches[0]
    attrs = record["attributes"]
    if (record.get("type") != "profiles" or not apple["RESOURCE_ID"].fullmatch(record["id"])
            or attrs.get("name") != name or attrs.get("profileState") != "ACTIVE" or attrs.get("profileType") != "IOS_APP_STORE"):
        raise ValueError("Expected an active App Store profile for the exact request")
    profile = apple["verified_store_profile"](attrs, bundle)
    share["validate_profile"](profile, extension, bundle)
    serials = [share["serial_number"](serial) for serial in apple["profile_certificate_serials"](profile)]
    if serials != [share["serial_number"](expected)]:
        raise ValueError("Issued profile is not bound to the selected existing certificate")
    # Xcode's manual export option identifies an existing signing certificate by its SHA-1 fingerprint.
    fingerprint = hashlib.sha1(profile["DeveloperCertificates"][0], usedforsecurity=False).hexdigest().upper()
    print(f"{bundle}: verified App Store profile ID={record['id']}; UUID={attrs['uuid']}; "
          f"signer={expected.upper()}; Xcode fingerprint={fingerprint}.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=["app", "share"], required=True)
    parser.add_argument("--certificate-id", required=True)
    parser.add_argument("--expected-serial", required=True)
    parser.add_argument("--allowed-serials", required=True)
    args = parser.parse_args()
    issue(args.target, args.certificate_id, args.expected_serial, args.allowed_serials)
