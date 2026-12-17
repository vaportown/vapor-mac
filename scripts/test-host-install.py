# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Exercise the installer with synthetic destinations and check native host restart entry points."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import subprocess
import tempfile
import unittest

INSTALL = Path(__file__).with_name("install.sh").resolve()
HOST = "0.7.49"
BOOTSTRAP = "8848bfe529ba7a9450a759076d58e08c7f32c38826630962c48d20fd3d0df533"


class NativeHostRestarts(unittest.TestCase):
    def test_default_release_includes_automatic_summaries_and_the_notes_library(self):
        # Both pins can move together. v0.7.44 added automatic summaries, Notes
        # and Links. v0.7.45 added the Notes library used to recover a meeting.
        # v0.7.49 lets automatic summaries continue after an oversized turn.
        # This checks our default installer only. Connected hosts advertise
        # their own capabilities in /v2/meta, including on older backports.
        pin, = re.findall(r'^VAPOR_PINNED_RELEASE="v([^"]+)"$', INSTALL.read_text(), re.MULTILINE)
        self.assertRegex(pin, r"^(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}$")
        self.assertGreaterEqual(tuple(map(int, pin.split("."))), (0, 7, 49))
        self.assertEqual(pin, HOST)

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


class MacFirstInstall(unittest.TestCase):
    """Private copy of the script with an offline release, login home and system commands.

    The real installer accepts none of these as overrides. Even an unexpected URL
    or launchctl action stays inside this fixture.
    """

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.home = root / "Mía's <Mac> & Studio"
        self.home.mkdir()
        self.cmd = root / "commands"
        self.cmd.mkdir()
        self.bin = self.home / ".local/bin"
        self.data = self.home / ".local/share/vapor"
        self.config = self.home / ".config/vapor"
        self.plist = self.home / "Library/LaunchAgents/town.vapor.vapord.plist"
        self.release = self.data / "versions" / HOST
        self.download = self.home / "fixture.sh"
        self.env = dict(HOME=str(self.home), PATH=f"{self.cmd}:/usr/bin:/bin", PRIVATE_MARKER="present")
        self.program("uname", 'if [ "$1" = -m ]; then echo arm64; else echo Darwin; fi')
        self.program("pgrep", 'exit "${RUNNING:-1}"')
        self.program("launchctl", """
case "$1" in
  print)
    test "$2" = "gui/$(id -u)/town.vapor.vapord"
    test ! -f "$HOME/live" || exit 0
    exit "${SERVICE_STATUS:-113}" ;;
  bootstrap)
    printf '%s\\n' "$@" >> "$HOME/service"
    test -x "$HOME/.local/bin/vapord" && test -f "$3"
    test ! -f "$HOME/fail-bootstrap" ;;
  *) exit 70 ;;
esac""")
        self.program("curl", """
case "$*" in
  *127.0.0.1*) exit "${PROBE:-7}" ;;
esac
test "$1 $2 $3 $4 $5 $6" = '-q -fsSL --proto =https --proto-redir =https'
test "$7" = 'https://raw.githubusercontent.com/vaportown/vapor/v@HOST@/scripts/install.sh'
test "$8" = -o
touch "$HOME/fetched"
cp "$HOME/fixture.sh" "$9"
exit "${DOWNLOAD_STATUS:-0}"
""".replace("@HOST@", HOST))
        self.download.write_text(r"""
set -eu
case "$HOME" in @HOME@/.vapor-stage.*) ;; *) exit 80 ;; esac
parent=${HOME%/*}
test "$VAPOR_VERSION" = "v@HOST@"
test -z "${VAPOR_INSTALL_DIR+x}${VAPOR_TARGET+x}${PRIVATE_MARKER+x}"
touch "$parent/staging"
echo "Add $HOME/.local/bin to your PATH"
dest="$HOME/.local/share/vapor/versions/@HOST@"
mkdir -p "$dest" "$HOME/.config/vapor" "$HOME/.local/bin"
echo '#!/bin/sh
touch "$HOME/executed"' > "$dest/vapor"
ln "$dest/vapor" "$dest/vapord"
cp "$dest/vapor" "$dest/vapor-plugin-host"
cp "$dest/vapor" "$dest/vapor-trail-0.6.12"
chmod 755 "$dest"/*
printf '{"version":"@HOST@","install_method":"script","layout":"linked","target":"aarch64-apple-darwin","install_dir":"%s/.local/bin","installed_at":"2026-11-01T00:00:00Z"}\n' "$HOME" > "$HOME/.config/vapor/install.json"
if test -f "$parent/during"; then /bin/sh -eu "$parent/during" "$parent" "$dest"; fi
""".replace("@HOST@", HOST).replace("@HOME@", shlex.quote(str(self.home))))
        source = INSTALL.read_text()
        digest = hashlib.sha256(self.download.read_bytes()).hexdigest()
        for original, fixture in [
            (f'VAPOR_BOOTSTRAP_SHA256="v{HOST}:{BOOTSTRAP}"', f'VAPOR_BOOTSTRAP_SHA256="v{HOST}:{digest}"'),
            ("export PATH=/usr/bin:/bin:/usr/sbin:/sbin", "export PATH=" + shlex.quote(self.env["PATH"])),
            ("my $login = $> && $> == $< ? (getpwuid($>))[7] : '';", f"my $login = q|{self.home}|;"),
        ]:
            self.assertEqual(source.count(original), 1, original)
            source = source.replace(original, fixture)
        self.installer = root / "installer.sh"
        self.installer.write_text(source)

    def program(self, name, contents):
        path = self.cmd / name
        path.write_text("#!/bin/sh\nset -eu\n" + contents + "\n")
        path.chmod(0o700)

    def install(self, success=False, version=f"v{HOST}", options=None, **environment):
        if options is None:
            options = ["--vapor-version", version, "--start-new-host"]
        result = subprocess.run(["/bin/sh", self.installer, "--host-only", *options],
                                env=self.env | environment, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        self.assertEqual(list(self.home.glob(".vapor-stage.*")), [])
        self.assertFalse((self.home / "executed").exists())
        return result.stdout + result.stderr

    def test_publishes_the_pinned_linked_release_and_only_bootstraps_a_new_local_agent(self):
        message = self.install(True, DO_NOT_TRACK=" True ", VAPOR_TELEMETRY_DISABLED="yes")
        self.assertEqual(message.strip(), "The Vapor service is installed. Return to Vapor and click Recheck.")
        self.assertEqual(os.readlink(self.data / "current"), "versions/" + HOST)
        for name in ("vapor", "vapord", "vapor-plugin-host", "vapor-trail-0.6.12"):
            self.assertEqual(os.readlink(self.bin / name), str(self.data / "current" / name))
            self.assertTrue((self.bin / name).samefile(self.release / name))
        self.assertTrue((self.bin / "vapor").samefile(self.bin / "vapord"))
        receipt = json.loads((self.config / "install.json").read_bytes())
        self.assertEqual(receipt, dict(version=HOST, layout="linked", install_dir=str(self.bin),
                                       install_method="script", target="aarch64-apple-darwin", installed_at="2026-11-01T00:00:00Z"))
        log = str(self.home / "Library/Logs/vapord.log")
        self.assertEqual(plistlib.loads(self.plist.read_bytes()), {
            "Label": "town.vapor.vapord",
            "ProgramArguments": [str(self.bin / "vapord"), "--listen", "127.0.0.1:7845", "--state", str(self.config / "pool.json")],
            "EnvironmentVariables": {"PATH": f"{self.bin}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                                     "VAPOR_SUPERVISOR": "launchd", "DO_NOT_TRACK": "1", "VAPOR_TELEMETRY_DISABLED": "1"},
            "ProcessType": "Interactive", "RunAtLoad": True, "KeepAlive": {"SuccessfulExit": False},
            "StandardOutPath": log, "StandardErrorPath": log,
        })
        self.install(False)
        self.assertEqual((self.home / "service").read_text().splitlines(),
                         ["bootstrap", f"gui/{os.getuid()}", str(self.plist)])

    def test_partial_download_wrong_tag_or_hash_never_runs_the_installer(self):
        self.install(version="latest")
        self.install(version="0.7.48")
        self.assertFalse((self.home / "fetched").exists())
        self.install(DOWNLOAD_STATUS="9")
        source = self.installer.read_text()
        self.installer.write_text(source.replace(f'VAPOR_BOOTSTRAP_SHA256="v{HOST}:', 'VAPOR_BOOTSTRAP_SHA256="v0.7.48:'))
        self.assertIn("checksum", self.install())
        self.installer.write_text(source)
        self.download.write_text(self.download.read_text() + "\n# Different bytes")
        self.assertIn("checksum", self.install())
        self.assertFalse((self.home / "staging").exists())

    def test_no_session_or_destination_overrides(self):
        for name in ("VAPOR_SESSION_ID", "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL", "VAPOR_AUTH_TOKEN",
                     "VAPOR_INSTALL_DIR", "VAPOR_TARGET", "VAPOR_DAEMON_URL", "VAPOR_HOST_ID", "VAPOR_CLOUD_TOKEN"):
            with self.subTest(name=name):
                self.install(**{name: ""})
        self.assertFalse((self.home / "fetched").exists())

    def test_refuses_a_started_service_before_download_or_while_staging(self):
        self.install(SERVICE_STATUS="0")
        self.install(PROBE="0")
        self.install(RUNNING="0")
        self.assertFalse((self.home / "fetched").exists())
        (self.home / "during").write_text('touch "$1/live"')
        self.install()
        self.assertTrue((self.home / "staging").exists())
        self.assertFalse(self.plist.exists())
        self.assertFalse((self.home / "service").exists())

    def test_rejects_symlink_parents_and_dangling_commands(self):
        elsewhere = self.home / "elsewhere"
        elsewhere.mkdir()
        for name in (".config", ".local", "Library"):
            (self.home / name).symlink_to(elsewhere)
            self.install()
            (self.home / name).unlink()
        self.assertEqual(list(elsewhere.iterdir()), [])
        self.bin.mkdir(parents=True)
        (self.bin / "vapord").symlink_to("missing")
        self.install()
        self.assertEqual(os.readlink(self.bin / "vapord"), "missing")
        self.assertFalse((self.home / "fetched").exists())

    def test_failed_or_incomplete_stage_never_publishes(self):
        for during in ("exit 7", "kill -TERM $$", 'rm "$2/vapor-plugin-host"', 'rm "$2/vapor-trail-0.6.12"'):
            with self.subTest(during=during):
                (self.home / "during").write_text(during)
                self.install()
                self.assertTrue((self.home / "staging").exists())
                self.assertFalse(self.plist.exists())
                self.assertFalse((self.data / "current").is_symlink())
                self.assertFalse((self.home / "service").exists())

    def test_does_not_touch_a_host_or_companion_that_arrives_while_staging(self):
        for path in [self.bin / name for name in ("vapor", "vapord", "vapor-plugin-host", "vapor-trail-0.6.12", "vapor-trail-older")] + [
            self.config / "cloud.json", self.config / "pool.json", self.config / "install.json",
            self.data / "current", self.release, self.release.parent / "0.7.50", self.plist,
        ]:
            with self.subTest(path=path):
                path.parent.mkdir(exist_ok=True, parents=True)
                (self.home / "during").write_text(f"echo other > {shlex.quote(str(path))}")
                self.install()
                self.assertEqual(path.read_text(), "other\n")
                path.unlink()
                self.assertFalse((self.home / "service").exists())

    def test_respects_both_upstream_locks(self):
        self.bin.mkdir(parents=True)
        self.data.mkdir(parents=True)
        lock = self.data / ".update.lock"
        lock.touch()
        for path in (self.bin, lock):
            fd = os.open(path, os.O_RDONLY)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.install()
            finally:
                os.close(fd)
            self.assertFalse(self.plist.exists())
            self.assertFalse((self.data / "current").is_symlink())

    def test_exclusive_plist_publication_preserves_a_last_moment_competitor(self):
        # Insert the other publisher after the final checks, at the last link.
        contender = self.home / "other"
        contender.write_text("other service")
        where = "publish_file('agent', $agent, $plist);"
        source = self.installer.read_text()
        self.assertEqual(source.count(where), 1)
        self.installer.write_text(source.replace(where, 'link("$home/other", $plist) or die;\n' + where))
        self.install()
        self.assertTrue(self.plist.samefile(contender))
        self.assertEqual(contender.read_text(), "other service")
        self.assertFalse((self.home / "service").exists())
        self.assertEqual(list(self.bin.iterdir()), [])
        self.assertFalse(self.release.exists())
        self.assertFalse((self.config / "install.json").exists())

    def test_bootstrap_failure_keeps_the_complete_install_for_start_service(self):
        (self.home / "fail-bootstrap").touch()
        self.assertIn("Start the service", self.install(DO_NOT_TRACK="0", VAPOR_TELEMETRY_DISABLED=" FALSE "))
        self.assertTrue((self.bin / "vapord").is_file())
        env = plistlib.loads(self.plist.read_bytes())["EnvironmentVariables"]
        self.assertNotIn("DO_NOT_TRACK", env)
        self.assertNotIn("VAPOR_TELEMETRY_DISABLED", env)

    def pair(self, directory, daemon=HOST):
        directory.mkdir(parents=True, exist_ok=True)
        for name, version in [("vapor", HOST), ("vapord", daemon)]:
            binary = directory / name
            binary.write_text(f"""#!/bin/sh
if test "$*" != --version; then touch "$HOME/executed"; exit 1; fi
echo {name} >> "$HOME/versions"
echo "{name} {version}"
""")
            binary.chmod(0o700)

    def register(self, success=False, **environment):
        message = self.install(success, options=["--register-service"], **environment)
        self.assertFalse((self.home / "fetched").exists())
        if not success:
            self.assertFalse((self.home / "service").exists())
        return message

    def test_registration_only_adds_a_service_for_matching_local_commands(self):
        self.pair(self.bin)
        before = {p: p.stat().st_ino for p in self.bin.iterdir()}
        self.install()
        self.assertFalse((self.home / "versions").exists())
        self.register(True)
        self.assertEqual((self.home / "versions").read_text().splitlines(), ["vapor", "vapord"])
        self.assertEqual({p: p.stat().st_ino for p in self.bin.iterdir()}, before)
        self.assertFalse((self.config / "install.json").exists())
        self.assertFalse((self.data / "current").is_symlink())
        self.assertEqual(plistlib.loads(self.plist.read_bytes())["ProgramArguments"][0], str(self.bin / "vapord"))
        self.assertEqual((self.home / "service").read_text().splitlines()[0], "bootstrap")

    def test_registration_follows_the_official_layout_and_keeps_the_stable_path(self):
        self.pair(self.release)
        (self.data / "current").symlink_to("versions/" + HOST)
        self.bin.mkdir()
        for command in self.release.iterdir():
            (self.bin / command.name).symlink_to(self.data / "current" / command.name)
        self.config.mkdir(parents=True)
        receipt = self.config / "install.json"
        receipt.write_text(json.dumps(dict(install_dir=str(self.bin), install_method="script", layout="linked")))
        before = receipt.read_bytes()
        self.register(True)
        self.assertEqual(plistlib.loads(self.plist.read_bytes())["ProgramArguments"][0], str(self.bin / "vapord"))
        self.assertEqual(receipt.read_bytes(), before)

    def test_registration_refuses_mixed_versions_custom_paths_and_occupied_hosts(self):
        self.register()
        self.pair(self.bin, daemon="0.7.48")
        for conflict in (["--start-new-host"], ["--with-vapor"], ["--vapor-version", "latest"]):
            self.install(options=["--register-service", *conflict])
        self.assertFalse((self.home / "versions").exists())
        self.assertIn("versions differ", self.register())
        (self.home / "versions").unlink()
        self.pair(self.bin)
        self.register(RUNNING="0")
        self.register(SERVICE_STATUS="0")
        self.register(PROBE="28")
        for name in ("cloud.json", "pool.json", "install.json"):
            self.config.mkdir(exist_ok=True, parents=True)
            path = self.config / name
            path.write_text('{"install_method":"script","install_dir":"/other"}')
            self.register()
            path.unlink()
        self.plist.parent.mkdir(parents=True, exist_ok=True)
        self.plist.write_text("custom")
        self.register()
        self.assertEqual(self.plist.read_text(), "custom")
        self.plist.unlink()
        binary = self.bin / "vapord"
        binary.rename(self.home / "other")
        binary.symlink_to(self.home / "other")
        self.register()
        self.assertFalse((self.home / "versions").exists())
        self.assertFalse(self.plist.exists())

    def test_registration_rechecks_the_verified_pair_and_bounds_a_stalled_version_check(self):
        self.pair(self.bin)
        binary = self.bin / "vapord"
        binary.write_text(f'#!/bin/sh\nmv "$HOME/other" "$HOME/.local/bin/vapor"\necho "vapord {HOST}"\n')
        (self.home / "other").write_bytes(binary.read_bytes())
        (self.home / "other").chmod(0o700)
        self.assertIn("commands changed", self.register())
        self.pair(self.bin)
        binary.write_text("#!/bin/sh\nexec /bin/sleep 30\n")
        self.assertIn("timed out", self.register())
        self.assertFalse(self.plist.exists())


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
                                capture_output=True, text=True, check=False, timeout=10)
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
        for patch in range(24, 46):
            older.extend([f"0.7.{patch}", f"0.7.{patch}+build.1",
                          f"0.7.{patch + 1}-rc.1", f"0.7.{patch + 1}-local.1.gabcdef"])
        for version in older:
            with self.subTest(version=version):
                self.binaries(version, version, update=True)
                self.install(True, SERVICE_STATUS="112" if version == "0.7.17" else "113")
                self.assertEqual((self.root / "staged").read_text(), HOST + "\n")
                (self.root / "staged").unlink()

    def test_stable_and_local_builds_wait_for_sessions_and_jobs_before_updating(self):
        for version in ["0.7.29", "0.7.30", "0.7.31", "0.7.32", "0.7.33", "0.7.33-local.1.gabcdef",
                        "0.7.34", "0.7.34-local.1.gabcdef", "0.7.35-local.1.gabcdef", "0.7.35",
                        "0.7.36", "0.7.37", "0.7.38", "0.7.39-local.1.gabcdef",
                        "0.7.39", "0.7.40-local.1.gabcdef", "0.7.40", "0.7.45",
                        "0.7.46", "0.7.47", "0.7.48", HOST + "-local.1.gabcdef"]:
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

    def test_matching_current_and_newer_pairs_are_preserved(self):
        for version in [HOST, HOST + "+build.1", "0.7.50", "0.8.0-rc.1"]:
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
                                input=script, env=self.env | env, capture_output=True, text=True)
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
    unittest.main()
