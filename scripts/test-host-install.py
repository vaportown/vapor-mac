# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Exercise the installer with synthetic destinations and check native host restart entry points."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock

INSTALL = Path(__file__).with_name("install.sh").resolve()
HOST = "0.7.81"
HOST_PATCH = int(HOST.rsplit(".", 1)[1])
PREFLIGHT = False


def unchanged_locally(env, run):
    """Limit repeated version checks only on an unrelated local change."""
    if env.get("CI") or env.get("GITHUB_ACTIONS"):
        return False
    paths = ["scripts/install.sh", "scripts/test-host-install.py", "scripts/verify-repo.sh",
             "Sources/VaporMacCore/AccountHelpers.swift", "Tests/VaporMacCoreTests/DaemonFeaturesTests.swift",
             "Sources/VaporApp/PoolStore.swift"]
    try:
        for scope in (["origin/main", "HEAD"], ["--cached"], []):
            if run(["git", "diff", "--quiet", "--no-ext-diff", *scope, "--", *paths],
                   cwd=INSTALL.parents[1], timeout=10, check=False).returncode:
                return False
    except (OSError, subprocess.TimeoutExpired):
        return False
    return True


class PreflightTests(unittest.TestCase):
    def test_full_history_in_ci_and_on_uncertain_or_changed_inputs(self):
        clean = Mock(return_value=subprocess.CompletedProcess([], 0))
        self.assertTrue(unchanged_locally({}, clean))
        commands = [call[0][0] for call in clean.call_args_list]
        self.assertEqual([args[4:args.index("--")] for args in commands], [["origin/main", "HEAD"], ["--cached"], []])
        for args in commands:
            self.assertIn("scripts/install.sh", args)
            self.assertIn("scripts/test-host-install.py", args)
            self.assertIn("Sources/VaporMacCore/AccountHelpers.swift", args)
        for key in ["CI", "GITHUB_ACTIONS"]:
            self.assertFalse(unchanged_locally({key: "true"}, clean))
        for failure in [1, 128]:
            for changed in range(3):
                codes = [0] * changed + [failure] + [0] * (2 - changed)
                results = [subprocess.CompletedProcess([], code) for code in codes]
                self.assertFalse(unchanged_locally({}, Mock(side_effect=results)))
        for error in [FileNotFoundError(), subprocess.TimeoutExpired("git", 10)]:
            self.assertFalse(unchanged_locally({}, Mock(side_effect=error)))


class NativeHostRestarts(unittest.TestCase):
    def test_default_release_includes_automatic_summaries_and_the_notes_library(self):
        # Both pins can move together. v0.7.44 added automatic summaries, Notes
        # and Links. v0.7.45 added the Notes library used to recover a meeting.
        # v0.7.49 lets automatic summaries continue after an oversized turn.
        # v0.7.54 advertises reviewed one-time decisions for a paired phone.
        # v0.7.62 selects the vector candidates before sorting a large index.
        # v0.7.70 supports a private app proposal for a specific conversation.
        # v0.7.75 advertises summary model selection and routing review.
        # v0.7.76 checks weekly capacity before the first automatic summary.
        # v0.7.79 supports the explicit Ollama and OpenRouter commands in setup.
        # v0.7.80 recovers OpenCode drafts and keeps local choices separate from a pending charge.
        # v0.7.81 can offer another installed Ollama model after an incompatible choice.
        # This checks our default installer only. Connected hosts advertise
        # their own capabilities in /v2/meta, including on older backports.
        pin, = re.findall(r'^VAPOR_PINNED_RELEASE="v([^"]+)"$', INSTALL.read_text(), re.MULTILINE)
        self.assertRegex(pin, r"^(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}$")
        self.assertGreaterEqual(tuple(map(int, pin.split("."))), (0, 7, 81))
        self.assertEqual(pin, HOST)

    def test_apple_discovery_and_managed_host_fixtures_cover_the_installer_boundary(self):
        root = INSTALL.parents[1]
        helpers = (root / "Sources/VaporMacCore/AccountHelpers.swift").read_text()
        self.assertIn(f'let pinnedRelease = "v{HOST}"', helpers)
        fixture = (root / "Tests/VaporMacCoreTests/DaemonFeaturesTests.swift").read_text()
        patch, = re.findall(r"^    static let patch = (\d+)$", fixture, re.MULTILINE)
        self.assertEqual(f"0.7.{patch}", HOST)

    def test_only_the_explicit_local_reset_can_request_a_service_restart(self):
        # An unqualified kickstart on app launch can interrupt a live host. Check
        # that regression without ever letting a mutated test binary run launchctl.
        source = INSTALL.parents[1] / "Sources/VaporApp/PoolStore.swift"
        allowed = {
            "restartLocalVaporDaemon": "restartResetDaemon",
            "restartResetDaemon": "claimReset",
            '"/bin/launchctl"': "restartLocalVaporDaemon",
            '"kickstart"': "restartLocalVaporDaemon",
        }
        current = None
        for number, line in enumerate(source.read_text().splitlines(), 1):
            declaration = re.match(r"^    (?:[a-zA-Z]+ )*func (\w+)\(", line)
            if declaration:
                current = declaration[1]
                line = line[declaration.end():]
            if line.lstrip().startswith("//"):
                continue
            for entry, caller in allowed.items():
                if entry in line:
                    self.assertEqual(current, caller, f"{source.name}:{number} uses {entry} in {current}")


class Installation(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "destination"
        self.cmd = self.root / "commands"
        self.bin.mkdir()
        self.cmd.mkdir()
        self.env = dict(HOME=str(self.root), PATH=f"{self.cmd}:/usr/bin:/bin",
                        VAPOR_INSTALL_DIR=str(self.bin))
        self.program(self.cmd / "uname", "echo Darwin")
        self.program(self.cmd / "pgrep", 'exit "${RUNNING:-1}"')
        self.program(self.cmd / "launchctl", 'exit "${SERVICE_STATUS:-113}"')
        self.program(self.cmd / "curl", """
case "$*" in
  *127.0.0.1*) exit "${PROBE:-7}" ;;
  *vaportown/vapor/v@HOST@/scripts/install.sh*) ;;
  *vaportown/vapor-mac/releases/download/v1.2.3/*)
    echo "fixture  Vapor-1.2.3-macos.zip" > "$4"; exit ;;
  *) exit 3 ;;
esac
cat > "$4" <<'DOWNLOAD'
echo "$VAPOR_VERSION" > "$HOME/downloaded"
cat > "$VAPOR_INSTALL_DIR/vapor" <<'STUB'
#!/bin/sh
echo "$*" > "$HOME/service"
STUB
chmod +x "$VAPOR_INSTALL_DIR/vapor"
DOWNLOAD
exit "${DOWNLOAD_STATUS:-0}"
""".replace("@HOST@", HOST))

    def program(self, path, body):
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o700)

    def binaries(self, cli, daemon, update=False):
        for name, version in (("vapor", cli), ("vapord", daemon)):
            if version is None:
                continue
            help_code = 0 if name == "vapor" and update else 2
            self.program(self.bin / name, f"""
case "$1 $2" in
  "--version ")
    version='{version}'
    if test -f "$HOME/staged"; then version=$(cat "$HOME/staged"); fi
    echo "{name} $version" ;;
  "update --help") exit {help_code} ;;
  "update --version")
    printf '%s\\n' "$*" > "$HOME/updated"
    if test "${{UPDATE_STATUS:-0}}" = 0 && test "${{STAGE:-1}}" = 1; then printf '%s\\n' "$3" > "$HOME/staged"; fi
    exit "${{UPDATE_STATUS:-0}}" ;;
  *) exit 71 ;;
esac""")

    def install(self, success, **environment):
        result = subprocess.run(["/bin/sh", str(INSTALL), "--host-only"], env=self.env | environment,
                                capture_output=True, text=True, check=False, timeout=30)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def test_clean_target_uses_the_immutable_tag_and_checks_the_download(self):
        self.install(False, DOWNLOAD_STATUS="9")
        self.assertFalse((self.root / "downloaded").exists())
        self.install(True)
        self.assertEqual((self.root / "downloaded").read_text(), f"v{HOST}\n")
        self.assertFalse((self.root / "service").exists())

    def test_unmanaged_0710_with_active_work_stays_intact(self):
        self.binaries("0.7.10", "0.7.10")
        before = (self.bin / "vapord").read_bytes()
        message = self.install(False, RUNNING="0")
        self.assertIn("sessions and jobs", message)
        self.assertEqual((self.bin / "vapord").read_bytes(), before)
        self.assertFalse((self.root / "updated").exists())
        self.assertFalse((self.root / "downloaded").exists())

    def test_fresh_destination_cannot_claim_a_running_or_unknown_host(self):
        for env in [dict(RUNNING="0"), dict(RUNNING="2"), dict(PROBE="0"), dict(PROBE="28")]:
            self.install(False, **env)
        self.assertFalse((self.root / "downloaded").exists())

    def test_a_dangling_service_link_blocks_a_fresh_host(self):
        plist = self.root / "Library/LaunchAgents/town.vapor.vapord.plist"
        plist.parent.mkdir(parents=True)
        plist.symlink_to(self.root / "missing")
        self.assertIn("service already manages", self.install(False))
        self.assertTrue(plist.is_symlink())
        self.assertFalse((self.root / "downloaded").exists())

    def test_modern_cli_owns_updates_and_a_failure_does_not_run_the_installer(self):
        self.binaries("0.7.12", "0.7.12", update=True)
        self.install(False, UPDATE_STATUS="27")
        self.assertFalse((self.root / "downloaded").exists())
        self.install(True)
        self.assertEqual((self.root / "updated").read_text(), f"update --version {HOST} --yes\n")

    def test_managed_upgrade_waits_for_a_stopped_host_before_staging(self):
        self.binaries("0.7.14", "0.7.14", update=True)
        for environment in [dict(SERVICE_STATUS="0"), dict(SERVICE_STATUS="1"), dict(RUNNING="0"),
                            dict(RUNNING="2"), dict(PROBE="0"), dict(PROBE="28")]:
            with self.subTest(environment=environment):
                self.install(False, **environment)
                self.assertFalse((self.root / "updated").exists())
                self.assertFalse((self.root / "staged").exists())
        # A plist left on disk by a stopped, unloaded installation is normal.
        plist = self.root / "Library/LaunchAgents/town.vapor.vapord.plist"
        plist.parent.mkdir(parents=True)
        plist.touch()
        older = ["0.7.14", "0.7.17", "0.7.18", "0.7.19", "0.7.20", "0.7.21", "0.7.22", "0.7.23", "0.7.24-rc.1"]
        for patch in range(24, HOST_PATCH):
            older.extend([f"0.7.{patch}", f"0.7.{patch}+build.1",
                          f"0.7.{patch + 1}-rc.1", f"0.7.{patch + 1}-local.1.gabcdef"])
        if PREFLIGHT:
            # Earliest upgrade, absent GUI domain, historical prerelease,
            # previous stable and build, and both current prereleases.
            older = ["0.7.14", "0.7.17", "0.7.24-rc.1", *older[-4:]]
        for version in older:
            with self.subTest(version=version):
                self.binaries(version, version, update=True)
                self.install(True, SERVICE_STATUS="112" if version == "0.7.17" else "113")
                self.assertEqual((self.root / "staged").read_text(), HOST + "\n")
                (self.root / "staged").unlink()

    def test_stable_and_local_builds_wait_for_sessions_and_jobs_before_updating(self):
        versions = ["0.7.29", "0.7.30", "0.7.31", "0.7.32", "0.7.33", "0.7.33-local.1.gabcdef",
                    "0.7.34", "0.7.34-local.1.gabcdef", "0.7.35-local.1.gabcdef", "0.7.35",
                    "0.7.36", "0.7.37", "0.7.38", "0.7.39-local.1.gabcdef",
                    "0.7.39", "0.7.40-local.1.gabcdef", "0.7.40",
                    *(f"0.7.{patch}" for patch in range(45, HOST_PATCH)), HOST + "-local.1.gabcdef"]
        if PREFLIGHT:
            versions = [versions[0], *versions[-2:]]
        for version in versions:
            self.binaries(version, version, update=True)
            for environment in [dict(SERVICE_STATUS="0"), dict(SERVICE_STATUS="1"), dict(RUNNING="0"),
                                dict(RUNNING="2"), dict(PROBE="0"), dict(PROBE="28")]:
                with self.subTest(version=version, environment=environment):
                    self.assertIn("sessions and jobs", self.install(False, **environment))
                    for marker in ["updated", "staged", "downloaded"]:
                        self.assertFalse((self.root / marker).exists())

    def test_package_manager_success_without_a_staged_update_requires_action(self):
        self.binaries("0.7.12", "0.7.12", update=True)
        message = self.install(False, STAGE="0")
        self.assertIn("0.7.12", message)
        self.assertIn("installation method", message)
        self.assertFalse((self.root / "downloaded").exists())

    def test_empty_destination_does_not_shadow_another_cli_or_daemon(self):
        outside = self.root / "package-manager"
        outside.mkdir()
        for name in ["vapor", "vapord"]:
            with self.subTest(name=name):
                binary = outside / name
                self.program(binary, "exit 71")
                original = binary.read_bytes()
                message = self.install(False, PATH=f"{outside}:{self.env['PATH']}")
                self.assertIn(str(binary), message)
                self.assertEqual(binary.read_bytes(), original)
                self.assertFalse((self.root / "downloaded").exists())
                binary.unlink()
        default = self.root / ".local/bin"
        default.mkdir(parents=True)
        self.program(default / "vapord", "exit 71")
        self.assertIn(str(default / "vapord"), self.install(False))

    # spec[verify update.install.newer-only]
    def test_matching_current_and_newer_pairs_are_preserved(self):
        for version in [HOST, HOST + "+build.1", f"0.7.{HOST_PATCH + 1}", "0.8.0-rc.1"]:
            self.binaries(version, version, update=True)
            self.install(True, RUNNING="0", SERVICE_STATUS="0", PROBE="0")
        self.assertFalse((self.root / "updated").exists())
        self.assertFalse((self.root / "downloaded").exists())

    def install_app(self, success=True, *, race=False, options=(), **env):
        folder = self.root / "My Apps"
        self.program(self.cmd / "shasum", "echo fixture")
        self.program(self.cmd / "ditto", """
if [ "$1" = -x ]; then app=$4/Vapor.app; else app=$2; fi
mkdir -p "$app/Contents/MacOS"
echo '{"CFBundleIdentifier":"town.vapor.mac"}' > "$app/Contents/Info.plist"
echo replacement > "$app/Contents/MacOS/Vapor"
chmod +x "$app/Contents/MacOS/Vapor"
case "$app" in "$HOME/My Apps/"*) exit "${COPY_STATUS:-0}" ;; esac""")
        # Use the system call on macOS. Exercise the same two outcomes on Linux.
        if os.uname().sysname != "Darwin":
            self.program(self.cmd / "plutil", 'grep -q "town.vapor.mac" "$6" && echo town.vapor.mac')
            self.program(self.cmd / "stat", 'exec /usr/bin/stat -c "%d:%i" "$3"')
            publish = """
grep -q renamex_np
case "$6" in
  4) test ! -e "$5"; mv "$4" "$5" ;;
  2) mv "$5" "$4.old"; mv "$4" "$5"; mv "$4.old" "$4" ;;
  *) exit 1 ;;
esac"""
        else:
            publish = 'exec /usr/bin/osascript "$@"'
        if race:
            publish = """
mv "$5" "$HOME/original"
mkdir "$5"
echo keep > "$5/document"
""" + publish
        self.program(self.cmd / "osascript", "exit 1" if env.pop("FAIL_SWAP", False) else "set -e\n" + publish)
        # Match the documented pipe, with a disposable default even if argument parsing fails.
        script = INSTALL.read_text().replace('APP_DIR="/Applications"', 'APP_DIR="$HOME/default"')
        result = subprocess.run(["/bin/sh", "-s", "--", "--app-dir", folder, "--version", "1.2.3", *options],
                                input=script, env=self.env | env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        if not race:
            self.assertEqual(list(folder.iterdir()), [folder / "Vapor.app"])
        return result.stdout + result.stderr

    def test_fresh_host_and_service_start_are_separate_choices(self):
        for options in [(), ("--start-new-host",), ("--with-vapor",), ("--with-vapor", "--start-new-host")]:
            with self.subTest(options=options):
                self.install_app(options=options)
                if "--with-vapor" in options:
                    self.assertEqual((self.root / "downloaded").read_text(), f"v{HOST}\n")
                    (self.root / "downloaded").unlink()
                    (self.bin / "vapor").unlink()
                else:
                    self.assertFalse((self.root / "downloaded").exists())
                if len(options) == 2:
                    self.assertEqual((self.root / "service").read_text(), "daemon install\n")
                else:
                    self.assertFalse((self.root / "service").exists())

    def test_app_failure_keeps_the_whole_previous_bundle(self):
        self.install_app()
        binary = self.root / "My Apps/Vapor.app/Contents/MacOS/Vapor"
        self.program(binary, "echo original")
        before = binary.read_bytes()
        self.install_app(False, COPY_STATUS="9")
        self.assertEqual(binary.read_bytes(), before)
        self.install_app(False, FAIL_SWAP=True)
        self.assertEqual(binary.read_bytes(), before)

    def test_app_install_and_replacement_guide_a_manual_relaunch(self):
        self.install_app()
        app = self.root / "My Apps/Vapor.app"
        (app / "old-resource").touch()
        message = self.install_app()
        self.assertFalse((app / "old-resource").exists())
        self.assertEqual((app / "Contents/MacOS/Vapor").read_text(), "replacement\n")
        self.assertIn("quit Vapor", message)
        self.assertIn("Finder", message)

    def test_app_preserves_an_unexpected_item_displaced_by_the_swap(self):
        self.install_app()
        output = self.install_app(False, race=True)
        saved, = (self.root / "My Apps").glob(".vapor-install.*/Vapor.app")
        self.assertEqual((saved / "document").read_text(), "keep\n")
        self.assertIn(str(saved), output)
        self.assertNotIn("Installed Vapor", output)

    def test_app_destinations_must_be_bundles_and_not_links(self):
        folder = self.root / "My Apps"
        self.install_app()
        app = folder / "Vapor.app"
        target = app.rename(self.bin / "linked.app")
        app.symlink_to(target)
        self.install_app(False)
        self.assertTrue(app.is_symlink())
        app.unlink()
        target.rename(app)
        (app / "Contents/Info.plist").write_text('{"CFBundleIdentifier":"another.app"}')
        (app / "document").touch()
        self.install_app(False)
        self.assertTrue((app / "document").is_file())

    def test_bundle_identity_must_come_from_inside_the_app(self):
        self.install_app()
        app = self.root / "My Apps/Vapor.app"
        for entry in ["Contents", "Contents/Info.plist", "Contents/MacOS", "Contents/MacOS/Vapor"]:
            with self.subTest(entry=entry):
                path = app / entry
                saved = path.rename(self.bin / path.name)
                path.symlink_to(saved)
                self.install_app(False)
                self.assertTrue(path.is_symlink())
                path.unlink()
                saved.rename(path)

    def test_partial_and_mismatched_destinations_require_reconciliation(self):
        self.binaries(None, "0.7.10")
        self.install(False)
        self.binaries("0.8.0", "0.7.10")
        self.install(False)
        self.assertFalse((self.root / "downloaded").exists())


if __name__ == "__main__":
    if "--preflight" in sys.argv:
        sys.argv.remove("--preflight")
        PREFLIGHT = unchanged_locally(os.environ, subprocess.run)
    print("Installer checks:", "local version boundaries" if PREFLIGHT else "all historical versions", flush=True)
    unittest.main()
