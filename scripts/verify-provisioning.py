#!/usr/bin/env python3
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Fail closed before shipping a Developer ID app that macOS would refuse to launch.

macOS kills an app at exec when it claims a restricted entitlement (for example
com.apple.developer.usernotifications.time-sensitive) that its embedded provisioning
profile does not grant for its exact signing certificate. Sparkle would deliver such an
app to every user, so the signed release runs both checks below before notarization.

  repo         Compare Resources/Vapor.provisionprofile with Resources/Vapor.entitlements
               and the bundle identifier in scripts/bundle-app.sh. Runs on Linux.
  app APP      Check the Developer ID signed bundle: its embedded profile, the entitlements
               in its signature, and its signing leaf certificate. Then confirm this Mac's
               kernel kills an ad-hoc copy claiming the same entitlements, and run `launch`.
  launch APP   Exec the bundle's main executable with --launch-check. A process the kernel
               kills (exit 137) or any other failure fails the build.
  unsigned APP Check an ad-hoc build carries no profile, then run `launch`.
"""
import datetime
import hashlib
import pathlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
PROFILE = ROOT / "Resources/Vapor.provisionprofile"
ENTITLEMENTS = ROOT / "Resources/Vapor.entitlements"
BUNDLE_SCRIPT = ROOT / "scripts/bundle-app.sh"
# Installed copies keep launching only while the profile is valid; refuse to ship one near expiry.
MIN_REMAINING = datetime.timedelta(days=365)
# Claims the shipped feature depends on; dropping one silently loses time-sensitive delivery.
REQUIRED = {"com.apple.developer.usernotifications.time-sensitive": True}
APP_GROUPS = "com.apple.security.application-groups"
LAUNCH_OK = "Vapor launch check: ok"


class ProvisioningError(ValueError):
    pass


def decode_profile(path):
    """Return the property list signed inside a provisioning profile (CMS SignedData)."""
    path = pathlib.Path(path)
    if shutil.which("openssl"):
        result = subprocess.run(
            ["openssl", "cms", "-verify", "-noverify", "-inform", "DER", "-in", str(path)],
            capture_output=True,
        )
    elif shutil.which("security") and sys.platform == "darwin":
        # Decode against a disposable keychain so `security cms -D` never imports
        # signer certificates into the user's login keychain.
        with tempfile.TemporaryDirectory() as scratch:
            temp_keychain = pathlib.Path(scratch) / "decode.keychain-db"
            created = subprocess.run(
                ["security", "create-keychain", "-p", "", str(temp_keychain)],
                capture_output=True,
            )
            if created.returncode != 0:
                raise ProvisioningError(
                    f"cannot create temporary keychain to decode {path}: "
                    f"{created.stderr.decode(errors='replace').strip()}"
                )
            try:
                unlocked = subprocess.run(
                    ["security", "unlock-keychain", "-p", "", str(temp_keychain)],
                    capture_output=True,
                )
                if unlocked.returncode != 0:
                    raise ProvisioningError(
                        f"cannot unlock temporary keychain to decode {path}: "
                        f"{unlocked.stderr.decode(errors='replace').strip()}"
                    )
                result = subprocess.run(
                    ["security", "cms", "-D", "-k", str(temp_keychain), "-i", str(path)],
                    capture_output=True,
                )
            finally:
                subprocess.run(
                    ["security", "delete-keychain", str(temp_keychain)],
                    capture_output=True,
                )
    else:
        raise ProvisioningError("decoding a provisioning profile needs `openssl` or `security`")
    if result.returncode != 0 or not result.stdout:
        raise ProvisioningError(f"cannot decode {path}: {result.stderr.decode(errors='replace').strip()}")
    try:
        return plistlib.loads(result.stdout)
    except Exception as error:
        raise ProvisioningError(f"{path} does not hold a property list: {error}") from error


def restricted(key):
    """Every claim outside com.apple.security.* needs a profile grant (fail closed)."""
    return not key.startswith("com.apple.security.")


def pattern_matches(pattern, value):
    if not isinstance(pattern, str) or not isinstance(value, str):
        return False
    if pattern.endswith("*"):
        return value.startswith(pattern[:-1])
    return pattern == value


def granted(allowed, claimed):
    """Whether a profile entitlement value covers the app's claimed value."""
    if isinstance(claimed, bool):
        return claimed is False or allowed is True
    patterns = allowed if isinstance(allowed, list) else [allowed]
    values = claimed if isinstance(claimed, list) else [claimed]
    if not all(isinstance(value, str) for value in values):
        return False
    return all(any(pattern_matches(pattern, value) for pattern in patterns) for value in values)


def check(profile, entitlements, bundle_id, leaf_der=None, now=None, signing_team=None):
    """Raise ProvisioningError on any mismatch; return log lines describing what held."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    log = []
    teams = profile.get("TeamIdentifier") or []
    if len(teams) != 1 or not isinstance(teams[0], str):
        raise ProvisioningError(f"profile must name one team, found {teams!r}")
    team = teams[0]
    granted_entitlements = profile.get("Entitlements") or {}
    if "OSX" not in (profile.get("Platform") or []):
        raise ProvisioningError("profile is not for macOS (Platform lacks OSX)")
    if profile.get("ProvisionsAllDevices") is not True or profile.get("ProvisionedDevices"):
        raise ProvisioningError("profile is not a Developer ID profile (it must provision all devices)")
    expires = profile.get("ExpirationDate")
    if not isinstance(expires, datetime.datetime):
        raise ProvisioningError("profile has no ExpirationDate")
    if expires.tzinfo is None:
        expires = expires.replace(tzinfo=datetime.timezone.utc)
    if expires - now < MIN_REMAINING:
        raise ProvisioningError(f"profile expires {expires:%Y-%m-%d}, less than {MIN_REMAINING.days} days away")
    log.append(f"profile {profile.get('Name')!r} {profile.get('UUID')} team {team} expires {expires:%Y-%m-%d}")

    app_id = f"{team}.{bundle_id}"
    if granted_entitlements.get("com.apple.application-identifier") != app_id:
        raise ProvisioningError(f"profile grants application identifier "
                                f"{granted_entitlements.get('com.apple.application-identifier')!r}, bundle needs {app_id!r}")
    if granted_entitlements.get("com.apple.developer.team-identifier") != team:
        raise ProvisioningError("profile team-identifier entitlement does not match its TeamIdentifier")
    if entitlements.get("com.apple.application-identifier") != app_id:
        raise ProvisioningError(f"app claims application identifier "
                                f"{entitlements.get('com.apple.application-identifier')!r}, expected {app_id!r}")
    if entitlements.get("com.apple.developer.team-identifier") != team:
        raise ProvisioningError(f"app claims team identifier "
                                f"{entitlements.get('com.apple.developer.team-identifier')!r}, expected {team!r}")
    log.append(f"application identifier {app_id} matches CFBundleIdentifier {bundle_id}")

    for key, value in REQUIRED.items():
        if entitlements.get(key) != value:
            raise ProvisioningError(f"app does not claim {key}={value!r}")
    for key, value in sorted(entitlements.items()):
        if key == APP_GROUPS:
            continue
        if restricted(key):
            if key not in granted_entitlements or not granted(granted_entitlements[key], value):
                raise ProvisioningError(f"profile does not grant restricted entitlement {key}={value!r}; "
                                        "macOS would kill the app at launch")
            log.append(f"granted {key}")

    # App groups are validation-required on macOS: an unlisted group never stops launch, but macOS
    # then clears the entitlements-validated flag, and with it whether services that read the
    # profile (time-sensitive notifications) honour its grants. The profile must list every group.
    groups = entitlements.get(APP_GROUPS, [])
    if not isinstance(groups, list) or not all(isinstance(group, str) for group in groups):
        raise ProvisioningError(f"{APP_GROUPS} must be a list of strings")
    allowed_groups = granted_entitlements.get(APP_GROUPS, [])
    for group in groups:
        if not granted(allowed_groups, group):
            raise ProvisioningError(f"profile does not grant app group {group}; macOS would launch the app "
                                    "without validating its entitlements")
        log.append(f"granted app group {group}")

    if leaf_der is not None:
        leaf = hashlib.sha256(leaf_der).hexdigest()
        allowed = {hashlib.sha256(bytes(cert)).hexdigest() for cert in profile.get("DeveloperCertificates") or []}
        if leaf not in allowed:
            raise ProvisioningError(f"signing certificate sha256 {leaf} is not in the profile's DeveloperCertificates")
        log.append(f"signing certificate sha256 {leaf} is in the profile")
    if signing_team is not None and signing_team != team:
        raise ProvisioningError(f"app is signed by team {signing_team!r}, profile belongs to {team!r}")
    return log


def bundle_id_from_script(text):
    match = re.search(r"<key>CFBundleIdentifier</key>\s*<string>([^<]+)</string>", text)
    if not match:
        raise ProvisioningError("cannot read CFBundleIdentifier from scripts/bundle-app.sh")
    return match.group(1)


def check_repo():
    with ENTITLEMENTS.open("rb") as source:
        entitlements = plistlib.load(source)
    bundle_id = bundle_id_from_script(BUNDLE_SCRIPT.read_text(encoding="utf-8"))
    return check(decode_profile(PROFILE), entitlements, bundle_id)


def app_info(app):
    with (app / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    name = info.get("CFBundleExecutable")
    if not isinstance(name, str) or not name or pathlib.Path(name).name != name:
        raise ProvisioningError("invalid CFBundleExecutable")
    return info, app / "Contents/MacOS" / name


def signed_entitlements(app):
    output = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(app)],
                            capture_output=True, check=True).stdout
    return plistlib.loads(output) if output.strip() else {}


def signing_details(app):
    with tempfile.TemporaryDirectory() as scratch:
        prefix = pathlib.Path(scratch) / "cert"
        result = subprocess.run(["codesign", "-d", "--verbose=2", f"--extract-certificates={prefix}", str(app)],
                                capture_output=True, text=True, check=True)
        leaf = pathlib.Path(f"{prefix}0")
        if not leaf.is_file():
            raise ProvisioningError("signature carries no certificates (ad-hoc signed?)")
        team = re.search(r"(?m)^TeamIdentifier=(\S+)$", result.stderr)
        return leaf.read_bytes(), team.group(1) if team else None


def check_app(app):
    app = pathlib.Path(app).resolve(strict=True)
    embedded = app / "Contents/embedded.provisionprofile"
    if not embedded.is_file():
        raise ProvisioningError("signed app has no Contents/embedded.provisionprofile")
    if embedded.read_bytes() != PROFILE.read_bytes():
        raise ProvisioningError("embedded profile differs from Resources/Vapor.provisionprofile")
    info, _ = app_info(app)
    leaf, team = signing_details(app)
    return check(decode_profile(embedded), signed_entitlements(app), info["CFBundleIdentifier"],
                 leaf_der=leaf, signing_team=team)


def launch(app, timeout=60, require_validated=False):
    """Exec the main executable in its no-UI mode. AMFI rejects a bad signature here."""
    app = pathlib.Path(app).resolve(strict=True)
    _, executable = app_info(app)
    try:
        result = subprocess.run([str(executable), "--launch-check"], capture_output=True, text=True,
                                timeout=timeout, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired as error:
        raise ProvisioningError(f"--launch-check did not exit within {timeout} s") from error
    if result.returncode < 0:
        raise ProvisioningError(f"the kernel killed {executable.name} with signal {-result.returncode} at launch; "
                                "macOS rejected its signature, entitlements, or provisioning profile")
    lines = [line for line in result.stdout.splitlines() if line.startswith(LAUNCH_OK)]
    if result.returncode != 0 or not lines:
        raise ProvisioningError(f"--launch-check exited {result.returncode}: {(result.stdout + result.stderr).strip()}")
    if require_validated and not all(validated(line) for line in lines):
        # Not yet fatal: no release has shown the flag set with a profile that lists every claim.
        # Make this an error once one has.
        lines.append(f"warning: macOS launched the app without validating its entitlements: {lines[-1]}; "
                     "time-sensitive notifications may arrive at the active level")
    return lines


def validated(line):
    """Whether a launch-check line reports that macOS validated the entitlements against the profile."""
    return "entitlements_validated=yes" in line.split()


def kernel_canary(app, timeout=60):
    """Prove this Mac's kernel kills a restricted claim nothing grants, so a passing launch means something.

    Copies the app's executable into a scratch bundle, signs it ad hoc with the release
    entitlements (no certificate can satisfy the profile), and requires a signal at exec.
    """
    app = pathlib.Path(app).resolve(strict=True)
    info, executable = app_info(app)
    with tempfile.TemporaryDirectory() as scratch:
        canary = pathlib.Path(scratch) / "Canary.app"
        (canary / "Contents/MacOS").mkdir(parents=True)
        shutil.copy2(executable, canary / "Contents/MacOS" / executable.name)
        with (canary / "Contents/Info.plist").open("wb") as target:
            plistlib.dump({"CFBundleIdentifier": info["CFBundleIdentifier"],
                           "CFBundleExecutable": executable.name}, target)
        shutil.copyfile(PROFILE, canary / "Contents/embedded.provisionprofile")
        subprocess.run(["codesign", "--force", "--sign", "-", "--options", "runtime",
                        "--entitlements", str(ENTITLEMENTS), str(canary)], capture_output=True, check=True)
        try:
            result = subprocess.run([str(canary / "Contents/MacOS" / executable.name), "--launch-check"],
                                    capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired as error:
            raise ProvisioningError("the kernel canary did not exit") from error
    if result.returncode >= 0:
        raise ProvisioningError(f"this Mac ran an ad-hoc build claiming restricted entitlements (exit {result.returncode}); "
                                "its kernel does not enforce them, so a passing launch check proves nothing")
    return [f"kernel canary: an ad-hoc build claiming the same entitlements was killed with signal {-result.returncode}"]


def main(argv):
    if len(argv) == 2 and argv[1] == "repo":
        log = check_repo()
    elif len(argv) == 3 and argv[1] == "app":
        log = check_app(argv[2]) + kernel_canary(argv[2]) + launch(argv[2], require_validated=True)
    elif len(argv) == 3 and argv[1] == "unsigned":
        if (pathlib.Path(argv[2]) / "Contents/embedded.provisionprofile").exists():
            raise ProvisioningError("an ad-hoc build must not embed the Developer ID profile")
        log = launch(argv[2])
    elif len(argv) == 3 and argv[1] == "launch":
        log = launch(argv[2])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    for line in log:
        print(f"provisioning: {line}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except (ProvisioningError, OSError, subprocess.CalledProcessError) as error:
        print(f"provisioning: error: {error}", file=sys.stderr)
        sys.exit(1)
