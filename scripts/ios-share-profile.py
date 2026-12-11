#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Qualify the two fixed App Store profiles needed by the iOS prompt share extension."""
import argparse
import json
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile


TEAM = "8AAP53VTW3"
APP = "town.vapor.ios"
SHARE = APP + ".share"
GROUP = "group.town.vapor.prompt-share"
MODELS = "group.com.hraness.models"
GROUPS = "com.apple.security.application-groups"


def entitlements(extension):
    return {GROUPS: [GROUP]} if extension else {GROUPS: [MODELS, GROUP], "aps-environment": "production"}


def prepare(folder):
    folder.mkdir(parents=True, exist_ok=False)
    targets = {}
    for extension, name, identifier in [(False, "Vapor", APP), (True, "Share", SHARE)]:
        sources = folder / name
        sources.mkdir()
        source = ("import UIKit\nfinal class ShareController: UIViewController {}\n" if extension else
                  "import UIKit\n@main final class AppDelegate: UIResponder, UIApplicationDelegate {}\n")
        (sources / "Main.swift").write_text(source)
        (folder / (name + ".entitlements")).write_bytes(plistlib.dumps(entitlements(extension)))
        info = {"CFBundleShortVersionString": "$(MARKETING_VERSION)", "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)"}
        if extension:
            info["NSExtension"] = {
                "NSExtensionPointIdentifier": "com.apple.share-services",
                "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).ShareController",
                "NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsText": True}},
            }
        else:
            info["UILaunchScreen"] = {}
        target = {
            "type": "app-extension" if extension else "application", "platform": "iOS", "sources": [name],
            "info": {"path": name + "/Info.plist", "properties": info},
            "settings": {"base": {"PRODUCT_BUNDLE_IDENTIFIER": identifier, "PRODUCT_NAME": name,
                                   "DEVELOPMENT_TEAM": TEAM, "CODE_SIGN_STYLE": "Automatic",
                                   "CODE_SIGN_ENTITLEMENTS": name + ".entitlements", "REGISTER_APP_GROUPS": "YES",
                                   "MARKETING_VERSION": "1.0.0", "CURRENT_PROJECT_VERSION": "1",
                                   "SKIP_INSTALL": "YES" if extension else "NO"}},
        }
        if not extension:
            target["dependencies"] = [{"target": "Share", "embed": True}]
        targets[name] = target
    spec = {"name": "ShareProfiles", "options": {"deploymentTarget": {"iOS": "17.0"}}, "targets": targets,
            "schemes": {"Vapor": {"build": {"targets": {"Vapor": "all"}}, "archive": {"config": "Release"}}}}
    (folder / "project.json").write_text(json.dumps(spec))


def bundles(app):
    return [(True, app / "PlugIns/Share.appex", SHARE), (False, app, APP)]


def record(app):
    for extension, bundle, _ in bundles(app):
        with tempfile.NamedTemporaryFile(suffix=".plist") as source:
            source.write(plistlib.dumps(entitlements(extension)))
            source.flush()
            subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", source.name, bundle], check=True)


def validate(ent, extension, identifier):
    if (ent.get("application-identifier") != TEAM + "." + identifier
            or ent.get("com.apple.developer.team-identifier") != TEAM
            or ent.get("get-task-allow", False) is not False
            or sorted(ent.get(GROUPS, [])) != sorted(entitlements(extension)[GROUPS])
            or (extension and "aps-environment" in ent)
            or (not extension and ent.get("aps-environment") != "production")):
        raise ValueError("Unexpected distribution entitlement grant for " + identifier)


def validate_profile(profile, extension, identifier):
    if (profile.get("TeamIdentifier") != [TEAM] or "ProvisionedDevices" in profile
            or profile.get("ProvisionsAllDevices", False) is not False
            or profile.get("Entitlements", {}).get("beta-reports-active") is not True):
        raise ValueError("Expected an App Store distribution profile for " + identifier)
    validate(profile["Entitlements"], extension, identifier)


def serial_number(value):
    if not re.fullmatch(r"[0-9A-Fa-f]{1,64}", value):
        raise ValueError("Expected a hexadecimal distribution certificate serial number")
    return int(value, 16)


def allowed_signers(value, expected):
    entries = value.split(",")
    if not expected or not 1 <= len(entries) <= 50:
        raise ValueError("The pre-change allowlist requires a pinned distribution certificate")
    serials = {serial_number(entry) for entry in entries}
    if len(serials) != len(entries) or serial_number(expected) not in serials:
        raise ValueError("The pre-change allowlist must contain the pinned signer and have unique serials")
    return serials


def check_signer(profile, leaf, serial, expected, allowed_serials=""):
    allowed = profile.get("DeveloperCertificates", [])
    if not leaf or leaf not in allowed:
        raise ValueError("Signed leaf certificate is absent from the distribution profile")
    if expected and serial_number(serial) != serial_number(expected):
        raise ValueError("Distribution signer differs from the requested certificate")
    if allowed_serials:
        original = allowed_signers(allowed_serials, expected)
        if not 1 <= len(allowed) <= 50 or any(serial_number(certificate_serial(cert)) not in original for cert in allowed):
            raise ValueError("Distribution profile expands the pre-change certificate allowlist")
    elif expected and allowed != [leaf]:
        raise ValueError("Distribution profile differs from the requested certificate")


def signed_leaf(bundle):
    with tempfile.TemporaryDirectory() as directory:
        prefix = Path(directory) / "signer"
        subprocess.run(["codesign", "-d", f"--extract-certificates={prefix}", bundle], check=True)
        leaf = (Path(directory) / "signer0").read_bytes()
    return leaf, certificate_serial(leaf)


def certificate_serial(leaf):
    output = subprocess.check_output(["openssl", "x509", "-inform", "DER", "-noout", "-serial"], input=leaf)
    serial = output.decode("ascii").strip().removeprefix("serial=")
    serial_number(serial)
    return serial


def verify(app, expected_serial="", allowed_serials=""):
    first_leaf = None
    for extension, bundle, identifier in bundles(app):
        subprocess.run(["codesign", "--verify", "--strict", bundle], check=True)
        signed = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", bundle],
                                         stderr=subprocess.PIPE)
        validate(plistlib.loads(signed[signed.index(b"<?xml"):]), extension, identifier)
        profile = subprocess.check_output(["security", "cms", "-D", "-i", bundle / "embedded.mobileprovision"])
        profile = plistlib.loads(profile)
        validate_profile(profile, extension, identifier)
        leaf, serial = signed_leaf(bundle)
        check_signer(profile, leaf, serial, expected_serial, allowed_serials)
        if first_leaf is not None and leaf != first_leaf:
            raise ValueError("App and extension use different distribution certificates")
        first_leaf = leaf
        print(f"Verified {identifier} distribution profile, signed entitlements and signer serial {serial}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=["prepare", "record", "verify"])
    parser.add_argument("path", type=Path)
    parser.add_argument("--expected-serial", default="", help="Hexadecimal serial from the existing App Store signing certificate")
    parser.add_argument("--allowed-serials", default="", help="Comma-separated certificate serials in the original profile")
    args = parser.parse_args()
    if args.operation == "verify":
        verify(args.path, args.expected_serial, args.allowed_serials)
    elif args.expected_serial or args.allowed_serials:
        parser.error("Certificate pins apply to verify")
    else:
        {"prepare": prepare, "record": record}[args.operation](args.path)
