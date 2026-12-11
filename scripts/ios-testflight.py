#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""App Store Connect checks for the TestFlight workflow, using only the standard library and `openssl`.

  ios-testflight.py preflight --version V --build N      the app record exists and build N is unused
  ios-testflight.py entitlements APP                     the archived app carries production push and its App Group
  ios-testflight.py processed --version V --build N      wait for Apple to process the build, then test it internally

Needs ASC_KEY_ID, ASC_ISSUER_ID, and the key as ASC_KEY_P8_BASE64 (CI) or ASC_KEY_PATH (a local file) for the App Store
Connect commands. A key given in base64 lives in a private temporary file for this process only. Nothing here prints it.
"""
import argparse, atexit, base64, datetime, json, os, plistlib, re, subprocess, sys, tempfile, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path

BUNDLE_ID = "town.vapor.ios"
APP_GROUP = "group.com.hraness.models"
SHARE_GROUP = "group.town.vapor.prompt-share"
API = "https://api.appstoreconnect.apple.com"


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw(der: bytes) -> bytes:
    """An ECDSA signature from openssl (DER) as the 64 bytes JWT ES256 wants."""
    assert der[0] == 0x30
    i = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    parts = []
    for _ in range(2):
        assert der[i] == 0x02
        n = der[i + 1]
        parts.append(der[i + 2 : i + 2 + n].lstrip(b"\0").rjust(32, b"\0"))
        i += 2 + n
    return b"".join(parts)


_key_path = None


def key_path() -> str:
    global _key_path
    if _key_path is None:
        if os.environ.get("ASC_KEY_PATH"):
            _key_path = os.environ["ASC_KEY_PATH"]
        else:
            fd, _key_path = tempfile.mkstemp(suffix=".p8")  # mode 0600
            atexit.register(os.remove, _key_path)
            with os.fdopen(fd, "wb") as f:
                f.write(base64.b64decode(os.environ["ASC_KEY_P8_BASE64"]))
    return _key_path


def token() -> str:
    header = b64(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}).encode())
    now = int(time.time())
    claims = b64(json.dumps({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}).encode())
    signing_input = f"{header}.{claims}".encode()
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path()], input=signing_input,
                         capture_output=True, check=True).stdout
    return f"{header}.{claims}.{b64(der_to_raw(der))}"


def api(path: str, method: str = "GET", body=None):
    request = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body else None,
                                     headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json"})
    for attempt in range(4):
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                raw = response.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as error:
            if error.code >= 500 and attempt < 3:
                time.sleep(15 * (attempt + 1))
                continue
            detail = error.read().decode(errors="replace")[:400]
            hint = " The team key needs the Admin role (cloud signing)." if error.code in (401, 403) else ""
            sys.exit(f"::error::App Store Connect {method} {path.split('?')[0]} failed: {error.code} {detail}{hint}")
        except (urllib.error.URLError, TimeoutError) as error:
            if attempt < 3:
                time.sleep(15 * (attempt + 1))
                continue
            sys.exit(f"::error::App Store Connect {method} {path.split('?')[0]} unreachable: {error}")


def find_app() -> str:
    apps = api("/v1/apps?" + urllib.parse.urlencode({"filter[bundleId]": BUNDLE_ID}))["data"]
    if not apps:
        sys.exit(f"::error::No App Store Connect app has bundle ID {BUNDLE_ID}. Create the app record in App Store Connect first.")
    return apps[0]["id"]


def embedded_signer_serial(attributes):
    # The source is Apple's authenticated, bundle-scoped response. Verify the CMS
    # content signature; host TLS supplies provenance, so no local Apple CA store is needed.
    content = attributes["profileContent"]
    if not isinstance(content, str) or len(content) > 2_000_000:
        raise ValueError("invalid embedded profile")
    cms = base64.b64decode(content, validate=True)
    decoded = subprocess.run(["openssl", "cms", "-verify", "-binary", "-inform", "DER", "-noverify"],
                             input=cms, capture_output=True, check=True, timeout=10).stdout
    profile = plistlib.loads(decoded)
    expected_uuid = attributes.get("uuid")
    ent = profile.get("Entitlements", {})
    team = "8AAP53VTW3"
    expires = profile.get("ExpirationDate")
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    if (not isinstance(expected_uuid, str) or not re.fullmatch(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}", expected_uuid)
            or profile.get("UUID", "").upper() != expected_uuid.upper() or profile.get("TeamIdentifier") != [team]
            or not isinstance(expires, datetime.datetime) or expires <= now
            or "ProvisionedDevices" in profile or profile.get("ProvisionsAllDevices", False) is not False
            or ent.get("application-identifier") != team + "." + BUNDLE_ID
            or ent.get("com.apple.developer.team-identifier") != team or ent.get("get-task-allow", False) is not False
            or ent.get("beta-reports-active") is not True):
        raise ValueError("unexpected distribution profile")
    leaves = profile.get("DeveloperCertificates")
    if not isinstance(leaves, list) or len(leaves) != 1 or not isinstance(leaves[0], bytes) or not leaves[0]:
        raise ValueError("expected a single public distribution certificate")
    value = subprocess.run(["openssl", "x509", "-inform", "DER", "-noout", "-serial"],
                           input=leaves[0], capture_output=True, check=True, timeout=10).stdout.strip()
    match = re.fullmatch(rb"serial=([0-9a-fA-F]{1,40})", value)
    if not match:
        raise ValueError("invalid certificate serial")
    return match[1].decode("ascii").upper()


def report_main_profile_signer(active_profiles, more_profiles):
    if more_profiles or len(active_profiles) != 1:
        print(f"{BUNDLE_ID}: signer not identified; expected one active App Store profile in a complete list.")
        return
    profile_id = active_profiles[0]["id"]
    attrs = active_profiles[0].get("attributes", {})
    if "profileContent" in attrs and attrs["profileContent"] is not None:
        try:
            serial = embedded_signer_serial(attrs)
        except (ValueError, TypeError, AttributeError, plistlib.InvalidFileException, subprocess.SubprocessError):
            print(f"{BUNDLE_ID}: signer not identified; the bundle's embedded distribution profile did not verify.")
            return
        print(f"{BUNDLE_ID}: active App Store profile ID={profile_id}; embedded certificate serial={serial}.")
        return
    uuid = attrs.get("uuid")
    if isinstance(uuid, str) and re.fullmatch(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}", uuid):
        print(f"{BUNDLE_ID}: active App Store profile ID={profile_id}; UUID={uuid}.")
    path = "/v1/profiles/" + urllib.parse.quote(profile_id, safe="") + "/relationships/certificates?limit=200"
    certificates = api(path)
    linkage = certificates["data"]
    if (certificates.get("links", {}).get("next") or len(linkage) != 1
            or linkage[0].get("type") != "certificates" or not linkage[0].get("id")):
        print(f"{BUNDLE_ID}: signer not identified; expected one certificate in the complete profile relationship.")
        return
    certificate_id = linkage[0]["id"]
    query = urllib.parse.urlencode({"fields[certificates]": "serialNumber"})
    certificate = api("/v1/certificates/" + urllib.parse.quote(certificate_id, safe="") + "?" + query)["data"]
    serial = certificate.get("attributes", {}).get("serialNumber")
    if (certificate.get("type") != "certificates" or certificate.get("id") != certificate_id
            or not isinstance(serial, str) or not re.fullmatch(r"[0-9a-fA-F]{1,40}", serial)):
        print(f"{BUNDLE_ID}: signer not identified; expected the linked certificate's public serial number.")
        return
    print(f"{BUNDLE_ID}: active App Store profile ID={profile_id}; certificate ID={certificate_id}; serial={serial.upper()}.")


def share_inventory(_args):
    """Read only the release app and its share extension. Signed grants are checked separately at export."""
    for bundle in (BUNDLE_ID + ".share", BUNDLE_ID):
        query = urllib.parse.urlencode({"filter[identifier]": bundle, "fields[bundleIds]": "identifier,platform"})
        records = api("/v1/bundleIds?" + query)["data"]
        matches = [row for row in records if row["attributes"]["identifier"] == bundle]
        if not matches:
            print(f"{bundle}: Apple has no matching registration.")
            continue
        if len(matches) != 1:
            sys.exit(f"::error::Ambiguous Apple bundle registration for {bundle}.")
        identity = urllib.parse.quote(matches[0]["id"], safe="")
        base = "/v1/bundleIds/" + identity
        query = urllib.parse.urlencode({"fields[bundleIdCapabilities]": "capabilityType"})
        capabilities = api(base + "/bundleIdCapabilities?" + query)
        caps = {row["attributes"]["capabilityType"] for row in capabilities["data"]}
        missing = "unknown (additional pages)" if capabilities.get("links", {}).get("next") else "False"
        fields = "profileState,profileType"
        if bundle == BUNDLE_ID:
            fields += ",uuid,profileContent"
        query = urllib.parse.urlencode({"fields[profiles]": fields, "limit": 200})
        profiles = api(base + "/profiles?" + query)
        active = [row for row in profiles["data"] if row["attributes"].get("profileType") == "IOS_APP_STORE"
                  and row["attributes"].get("profileState") == "ACTIVE"]
        more_profiles = bool(profiles.get("links", {}).get("next"))
        suffix = " on the first page" if more_profiles else ""
        print(f"{bundle}: registered; App Groups enabled={'True' if 'APP_GROUPS' in caps else missing}; "
              f"Push Notifications enabled={'True' if 'PUSH_NOTIFICATIONS' in caps else missing}; "
              f"active App Store profiles={len(active)}{suffix}.")
        if bundle == BUNDLE_ID:
            report_main_profile_signer(active, more_profiles)


def builds(app: str, version: str, build: str):
    query = urllib.parse.urlencode({"filter[app]": app, "filter[version]": build, "filter[preReleaseVersion.version]": version})
    return api("/v1/builds?" + query)["data"]


def preflight(args):
    app = find_app()
    if builds(app, args.version, args.build):
        sys.exit(f"::error::Build {args.build} of {args.version} is already at App Store Connect. Bump CURRENT_PROJECT_VERSION in ios/project.yml.")
    print(f"App {app} exists; build {args.build} of {args.version} is unused.")


def entitlements(args):
    app = Path(args.app)
    for bundle, expected, identifier in [
        (app / "PlugIns/Share.appex", {"com.apple.security.application-groups": [SHARE_GROUP]}, BUNDLE_ID + ".share"),
        (app, {"com.apple.security.application-groups": [APP_GROUP, SHARE_GROUP],
               "aps-environment": "production"}, BUNDLE_ID),
    ]:
        info = plistlib.loads((bundle / "Info.plist").read_bytes())
        out = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", bundle], capture_output=True, check=True).stdout
        if info["CFBundleIdentifier"] != identifier or plistlib.loads(out[out.index(b"<?xml"):]) != expected:
            sys.exit(f"::error::Unexpected archive identity or entitlements for {identifier}.")
        subprocess.run(["codesign", "--verify", "--strict", bundle], check=True)
        print(f"Verified archived identity and entitlements for {identifier}.")


def processed(args):
    app = find_app()
    deadline = time.time() + args.timeout_minutes * 60
    while True:
        found = builds(app, args.version, args.build)
        state = found[0]["attributes"]["processingState"] if found else "NOT_YET_LISTED"
        print(f"build {args.build}: {state}")
        if state == "VALID":
            break
        if state in ("FAILED", "INVALID"):
            sys.exit(f"::error::Apple rejected the build while processing it ({state}). Read the email Apple sent.")
        if time.time() > deadline:
            sys.exit("::error::Apple is still processing the build; rerun this job later.")
        time.sleep(60)
    build_id = found[0]["id"]
    groups = api(f"/v1/apps/{app}/betaGroups?limit=50")["data"]
    internal = [g for g in groups if g["attributes"].get("isInternalGroup")]
    if not internal:
        sys.exit("::error::The app has no internal TestFlight group. Add one in App Store Connect.")
    for group in internal:
        if group["attributes"].get("hasAccessToAllBuilds"):
            print(f"{group['attributes']['name']}: receives every build.")
            continue
        api(f"/v1/betaGroups/{group['id']}/relationships/builds", "POST", {"data": [{"type": "builds", "id": build_id}]})
        print(f"{group['attributes']['name']}: build added.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    for name, fn in (("preflight", preflight), ("processed", processed)):
        p = sub.add_parser(name)
        p.add_argument("--version", required=True)
        p.add_argument("--build", required=True)
        if name == "processed":
            p.add_argument("--timeout-minutes", type=int, default=50)
        p.set_defaults(fn=fn)
    p = sub.add_parser("entitlements"); p.add_argument("app"); p.set_defaults(fn=entitlements)
    sub.add_parser("share-inventory").set_defaults(fn=share_inventory)
    args = parser.parse_args()
    args.fn(args)
