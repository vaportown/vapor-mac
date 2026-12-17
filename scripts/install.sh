#!/bin/sh
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

set -eu

REPO="vaportown/vapor-mac"
APP_NAME="Vapor.app"
APP_DIR="/Applications"
VERSION=""
WITH_VAPOR=0
HOST_ONLY=0
START_NEW_HOST=0
REGISTER_SERVICE=0
# The vapor + vapord release this version of Vapor for Mac installs; equal to
# LocalDaemonDiscovery.pinnedRelease (checked by scripts/verify-repo.sh).
VAPOR_PINNED_RELEASE="v0.7.49"
VAPOR_BOOTSTRAP_SHA256="v0.7.49:8848bfe529ba7a9450a759076d58e08c7f32c38826630962c48d20fd3d0df533"
VAPOR_RELEASE=""

usage() {
  cat <<'EOF'
Install Vapor for macOS from GitHub Releases.

Usage:
  curl -fsSL https://raw.githubusercontent.com/vaportown/vapor-mac/main/scripts/install.sh | sh
  sh install.sh [options]

Options:
  --app-dir <dir>   Install destination (default: /Applications, e.g. ~/Applications)
  --version <ver>   Install a specific version without leading 'v' (default: latest)
  --host-only       Install or update just the local Vapor host
  --start-new-host  Start the service only after installing a new host
  --register-service
                    With --host-only, add a service for matching local commands
  --with-vapor      Also install the vapor + vapord CLI/daemon via vaportown/vapor
  --vapor-version <ver|latest>
                    The vapor release for --with-vapor (default: the release this app pins)
  -h, --help        Show this help
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --app-dir)
      APP_DIR="$2"
      shift 2
      ;;
    --version)
      VERSION="$2"
      shift 2
      ;;
    --start-new-host)
      START_NEW_HOST=1
      shift
      ;;
    --register-service)
      REGISTER_SERVICE=1
      shift
      ;;
    --host-only)
      HOST_ONLY=1
      shift
      ;;
    --with-vapor)
      WITH_VAPOR=1
      shift
      ;;
    --vapor-version)
      VAPOR_RELEASE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'error: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ "$REGISTER_SERVICE" -eq 1 ] && [ "$HOST_ONLY:$START_NEW_HOST:$WITH_VAPOR:$VAPOR_RELEASE:$VERSION" != "1:0:0::" ]; then
  echo "Use --register-service with --host-only and no release or install options." >&2
  exit 2
fi
if [ "$HOST_ONLY:$START_NEW_HOST" = 1:1 ] || [ "$REGISTER_SERVICE" -eq 1 ]; then
  # Check the caller before limiting the installer's environment. A Terminal
  # action must not shed a session identity or shadow a custom installation.
  if [ -n "${VAPOR_SESSION_ID+x}${VAPOR_ACCOUNT_ID+x}${VAPOR_TASK_ID+x}${VAPOR_SESSION_TOKEN+x}${VAPOR_SESSION_CREDENTIAL+x}${VAPOR_SESSION_LINK_CREDENTIAL+x}" ] ||
     [ -n "${VAPOR_HOST_ID+x}${VAPOR_AUTH_TOKEN+x}${VAPOR_CLOUD_TOKEN+x}${VAPOR_DAEMON_URL+x}${VAPOR_INSTALL_DIR+x}${VAPOR_TARGET+x}" ]; then
    echo "Open Vapor from Applications to install the service on this Mac." >&2
    exit 1
  fi
  for name in vapor vapord; do
    path="$(command -v "$name" || true)"
    if [ -n "$path" ] && { [ "$REGISTER_SERVICE" -eq 0 ] || [ "$path" != "$HOME/.local/bin/$name" ]; }; then
      echo "Vapor is already installed. Recheck the service in Vapor." >&2
      exit 1
    fi
  done
  export PATH=/usr/bin:/bin:/usr/sbin:/sbin CURL_HOME=/var/empty
  unset TMPDIR PERL5OPT PERL5LIB PERLLIB
  umask 077
fi

if [ "$(uname -s)" != "Darwin" ]; then
  printf 'error: Vapor for macOS requires macOS.\n' >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
HOST_STAGE=""
PAIR_ID=""
APP_STAGE=""
PREVIOUS_APP=""
app_id() { stat -f '%d:%i' "$1"; }
clear_app_stage() {
  [ -n "$APP_STAGE" ] || return 0
  # Even on interruption, remove only the staged copy or the app we inspected.
  if [ -n "$PREVIOUS_APP" ]; then
    current=$(app_id "$APP_STAGE/$APP_NAME") || current=""
    if [ "$current" != "$PREVIOUS_APP" ] && [ "$current" != "$STAGED_APP" ]; then
      printf 'The destination changed during installation. Check the item kept at %s\n' "$APP_STAGE/$APP_NAME" >&2
      APP_STAGE=""
      return 1
    fi
  fi
  rm -rf -- "$APP_STAGE"
  APP_STAGE=""
}
cleanup() {
  rm -rf "$TMP_DIR"
  if [ -n "$HOST_STAGE" ]; then rm -rf -- "$HOST_STAGE"; fi
  clear_app_stage
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

require_stopped_host() {
  # Switching the binaries also arms an installed daemon's idle restart. Its
  # session counters cannot establish that all work on this Mac has finished.
  result=0
  launchctl print "gui/$(id -u)/town.vapor.vapord" >/dev/null 2>&1 || result=$?
  # launchctl reports an absent GUI domain (112) or service (113).
  if [ "$result" -ne 112 ] && [ "$result" -ne 113 ]; then
    echo "Finish active sessions and jobs, then unload the Vapor service through the tool that started it before updating." >&2
    return 1
  fi
  result=0
  pgrep -u "$(id -u)" -x vapord >/dev/null 2>&1 || result=$?
  if [ "$result" -ne 1 ]; then
    echo "Could not confirm that vapord is stopped. Check its sessions and jobs before installing a host." >&2
    return 1
  fi
  result=0
  curl --noproxy '*' --silent --max-time 2 --output /dev/null http://127.0.0.1:7845/v1/health || result=$?
  if [ "$result" -ne 7 ]; then
    echo "Could not confirm that the local host port is free. Check its sessions and jobs before installing a host." >&2
    return 1
  fi
}

require_unowned_host() {
  service_file="$HOME/Library/LaunchAgents/town.vapor.vapord.plist"
  if [ -e "$service_file" ] || [ -L "$service_file" ]; then
    echo "A Vapor service already manages this Mac. Update it through its installation method." >&2
    return 1
  fi
  require_stopped_host
}

host_version_pair() {
  for name in vapor vapord; do
    if [ ! -x "$dir/$name" ]; then
      echo "The local Vapor installation is incomplete. Restore its matching binaries before updating." >&2
      return 1
    fi
    output=$("$dir/$name" --version) || return 1
    version=$(printf '%s\n' "$output" | awk -v name="$name" -v pattern="$valid_version" '
      NF == 2 && $1 == name && $2 ~ pattern { version=$2 }
      END { if (version && NR==1) print version; else exit 1 }') || return 1
    if [ "$name" = vapor ]; then installed="$version"; fi
  done
  if [ "${installed%%+*}" != "${version%%+*}" ]; then
    echo "The CLI and daemon versions differ. Restore matching binaries through your installation method before updating." >&2
    return 1
  fi
  printf '%s\n' "$installed"
}

meets_host_target() {
  # Keep an equal or newer install. The updater decides precedence between
  # two different prereleases of the same version and refuses downgrades.
  awk -v actual="${installed%%+*}" -v target="${target%%+*}" 'BEGIN {
    split(actual, a, /[.-]/); split(target, t, /[.-]/)
    for (i=1;i<=3;i++) if (a[i]+0 != t[i]+0) exit !(a[i]+0 > t[i]+0)
    exit !(actual == target || actual !~ /-/)
  }'
}

require_empty_installation() {
  # Include the same fixed locations as the app's daemon discovery, even if
  # Terminal starts with a smaller PATH than the user's interactive shell.
  for name in vapor vapord; do
    for candidate in "$dir/$name" "$(command -v "$name" || true)" "$HOME/.local/bin/$name" "/opt/homebrew/bin/$name" "/usr/local/bin/$name"; do
      if [ -n "$candidate" ] && { [ -e "$candidate" ] || [ -L "$candidate" ]; }; then
        echo "Found $candidate before installing a new host. Update that host through its installation method." >&2
        return 1
      fi
    done
  done
}

# With no stage, check the destination before downloading. With a stage, take
# the same locks as the pinned installer and repeat the checks before publishing.
publish_new_host() {
  /usr/bin/env -i HOME="$HOME" PATH="$PATH" DO_NOT_TRACK="${DO_NOT_TRACK:-}" \
    VAPOR_TELEMETRY_DISABLED="${VAPOR_TELEMETRY_DISABLED:-}" \
    /usr/bin/perl - "$VAPOR_PINNED_RELEASE" "$HOST_STAGE" "$REGISTER_SERVICE" "$PAIR_ID" <<'PERL'
use strict;
use warnings;
use Encode qw(decode_utf8);
use Errno qw(ENOENT);
use Fcntl qw(:DEFAULT :flock :mode);
use JSON::PP;
use POSIX qw(WNOHANG);

my ($version, $stage, $register, $expected_pair) = @ARGV;
$version =~ s/^v//;
my $home = $ENV{HOME};
my $login = $> && $> == $< ? (getpwuid($>))[7] : '';
die "Install from your Mac login account.\n"
    unless $login && $home eq $login && $home =~ m{^/[^:\x00-\x1f]+$};
my $bin = "$home/.local/bin";
my $data = "$home/.local/share/vapor";
my $config = "$home/.config/vapor";
my $release = "$data/versions/$version";
my $plist = "$home/Library/LaunchAgents/town.vapor.vapord.plist";
my @programs = qw(vapor vapord vapor-plugin-host vapor-trail-0.6.12);

sub safe_folder {
    my ($path, $create) = @_;
    my @s = lstat $path;
    if (!@s && $! == ENOENT) {
        return unless $create;
        mkdir $path, 0700 or die "Could not create $path. $!\n";
        @s = lstat $path;
    }
    die "Check ownership and permissions on $path.\n"
        unless @s && S_ISDIR($s[2]) && $s[4] == $> && !($s[2] & 0022);
}

sub require_absent {
    for my $path (@_) {
        die "Recheck the service before installing. Found $path.\n" if lstat($path) || $! != ENOENT;
    }
}

sub read_receipt {
    sysopen my $input, $_[0], O_RDONLY | O_NOFOLLOW | O_NONBLOCK or die "Missing Vapor receipt.\n";
    die "Invalid Vapor receipt.\n" unless -f $input && -s $input <= 16384;
    return decode_json(do { local $/; <$input> });
}

sub program_id {
    my ($path) = @_;
    my @s = lstat $path;
    die "Check the installation of $path.\n"
        unless @s && S_ISREG($s[2]) && $s[4] == $> && ($s[2] & 0100) && !($s[2] & 0022) && $s[7];
    return join ':', @s[0, 1, 7, 9, 10];
}

# Registration may use a regular local pair or the official links through
# current. Check both before invoking either, and again under both locks.
sub local_pair {
    my $folder = $bin;
    my $current = readlink "$data/current";
    if (defined $current) {
        die "Check the Vapor release link.\n" unless $current =~ m{^versions/[0-9][0-9A-Za-z.+-]*\z};
        $folder = "$data/$current";
        safe_folder($folder, 0);
    } else {
        require_absent("$data/current");
    }
    if (-e "$config/install.json" || -l "$config/install.json") {
        my $receipt = read_receipt("$config/install.json");
        die "Use the original installer for this host.\n"
            unless $receipt->{install_dir} eq decode_utf8($bin) && $receipt->{install_method} eq 'script';
    }
    my @ids;
    for my $name (qw(vapor vapord)) {
        require_absent("/opt/homebrew/bin/$name", "/usr/local/bin/$name");
        die "Use the original installer for $name.\n"
            if defined($current) && (readlink("$bin/$name") // '') ne "$data/current/$name";
        push @ids, program_id("$folder/$name");
    }
    return join ':', @ids;
}

sub command_version {
    my ($name) = @_;
    local $ENV{VAPOR_TELEMETRY_DISABLED} = 1;
    my $pid = open my $out, '-|', "$bin/$name", '--version' or die "Could not run $name.\n";
    local $SIG{ALRM} = sub {
        kill 'TERM', $pid;
        select undef, undef, undef, 0.1;
        kill 'KILL', $pid if waitpid($pid, WNOHANG) == 0;
        die "The $name version check timed out.\n";
    };
    alarm 3;
    my $count = read $out, my $line, 256;
    my $ok = close $out;
    alarm 0;
    my $n = qr/(?:0|[1-9][0-9]*)/;
    my $id = qr/[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*/;
    die "Could not verify $name.\n" unless $ok && $count && $count < 256
        && $line =~ /\A\Q$name\E ($n\.$n\.$n(?:-$id)?(?:\+$id)?)\n?\z/;
    return $1;
}

sub check_destination {
    require_absent($plist, "$home/Library/Logs/vapord.log", "$config/cloud.json", "$config/pool.json");
    if ($register) {
        my $id = local_pair();
        die "The local commands changed. Recheck the service.\n" if $stage && $id ne $expected_pair;
        return $id;
    }
    require_absent($release, "$data/current", "$config/install.json", map { "$bin/$_" } @programs);
    if (-d $bin) {
        opendir my $folder, $bin or die "Could not check $bin. $!\n";
        die "Recheck the Vapor Trail installation.\n" if grep { /^vapor-trail(?:-|$)/ } readdir $folder;
    }
    if (-d "$data/versions") {
        opendir my $versions, "$data/versions" or die "Could not check Vapor releases.\n";
        die "Recheck the installed Vapor releases.\n" if grep { $_ ne '.' && $_ ne '..' } readdir $versions;
    }
}

for my $path ($home, "$home/.local", $bin, "$home/.local/share", $data, "$data/versions",
              "$home/.config", $config, "$home/Library", "$home/Library/Logs", "$home/Library/LaunchAgents") {
    safe_folder($path, $stage);
}
my $pair = check_destination();
unless ($stage) {
    if ($register) {
        die "The Vapor command versions differ.\n" unless command_version('vapor') eq command_version('vapord');
        print $pair;
    }
    exit 0;
}

# The upstream installer verified the archive and staged its linked layout
# under a private HOME. Only publish its four regular executables.
my $source = "$stage/.local/share/vapor/versions/$version";
my $receipt;
safe_folder($stage, 0);
unless ($register) {
    for my $path ("$stage/.local", "$stage/.local/share", "$stage/.local/share/vapor",
                  "$stage/.local/share/vapor/versions", $source, "$stage/.config", "$stage/.config/vapor") {
        safe_folder($path, 0);
    }
    program_id("$source/$_") for @programs;
    $receipt = read_receipt("$stage/.config/vapor/install.json");
    die "The Vapor receipt does not match this release.\n"
        unless $receipt->{install_method} eq 'script' && $receipt->{layout} eq 'linked'
            && $receipt->{version} eq $version && $receipt->{target} eq 'aarch64-apple-darwin'
            && $receipt->{install_dir} eq decode_utf8("$stage/.local/bin");
    $receipt->{install_dir} = decode_utf8($bin);
}

# Match the local-only LaunchAgent in crates/vapor/src/daemon.rs. The public
# daemon install command rewrites the service file and unloads any active job.
my $xml = $home;
$xml =~ s/&/&amp;/g;
$xml =~ s/</&lt;/g;
$xml =~ s/>/&gt;/g;
my $privacy = '';
for my $key (qw(DO_NOT_TRACK VAPOR_TELEMETRY_DISABLED)) {
    my $value = $ENV{$key};
    $value =~ s/^\s+|\s+$//g;
    $privacy .= "    <key>$key</key>\n    <string>1</string>\n" unless $value =~ /^(?:0|false)?$/i;
}
my $agent = <<"XML";
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>town.vapor.vapord</string>
  <key>ProgramArguments</key>
  <array>
    <string>$xml/.local/bin/vapord</string>
    <string>--listen</string><string>127.0.0.1:7845</string>
    <string>--state</string><string>$xml/.config/vapor/pool.json</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
${privacy}    <key>PATH</key><string>$xml/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>VAPOR_SUPERVISOR</key><string>launchd</string>
  </dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>StandardOutPath</key><string>$xml/Library/Logs/vapord.log</string>
  <key>StandardErrorPath</key><string>$xml/Library/Logs/vapord.log</string>
</dict>
</plist>
XML

sysopen my $commands, $bin, O_RDONLY | O_DIRECTORY | O_NOFOLLOW or die "Could not lock $bin.\n";
flock $commands, LOCK_EX | LOCK_NB or die "Another installer is using $bin.\n";
sysopen my $lock, "$data/.update.lock", O_APPEND | O_CREAT | O_WRONLY | O_NOFOLLOW | O_NONBLOCK, 0600
    or die "Could not open the Vapor update lock.\n";
die "Another update is in progress.\n" unless -f $lock && flock($lock, LOCK_EX | LOCK_NB);
check_destination();

# mkdir, link and symlink all refuse an occupied name. Until current is
# published, undo only entries we created that still have the same identity.
my @created;
$SIG{$_} = sub { die "Vapor setup was interrupted.\n" } for qw(HUP INT TERM);
sub record {
    my ($path, $ok) = @_;
    die "Could not install $path. $!\n" unless $ok;
    my @s = lstat $path or die "Could not check $path.\n";
    push @created, [$path, @s[0, 1]];
}
sub publish_file {
    my ($name, $contents, $path) = @_;
    my $temp = "$stage/$name";
    sysopen my $out, $temp, O_WRONLY | O_CREAT | O_EXCL, 0600 or die "Could not stage $name. $!\n";
    print $out $contents or die "Could not write $name. $!\n";
    close $out or die "Could not save $name. $!\n";
    record($path, link($temp, $path));
}
END {
    for my $entry (reverse @created) {
        my ($path, $device, $inode) = @$entry;
        my @s = lstat $path;
        next unless @s && $s[0] == $device && $s[1] == $inode;
        S_ISDIR($s[2]) ? rmdir($path) : unlink($path);
    }
}
unless ($register) {
    record($release, mkdir($release, 0700));
    for my $name (@programs) {
        record("$release/$name", link("$source/$name", "$release/$name"));
        record("$bin/$name", symlink("$data/current/$name", "$bin/$name"));
    }
    publish_file('receipt', encode_json($receipt), "$config/install.json");
}
publish_file('agent', $agent, $plist);
require_absent("$config/cloud.json", "$config/pool.json", "$home/Library/Logs/vapord.log");
unless ($register) {
    symlink "versions/$version", "$data/current" or die "Another installer published a release.\n";
}
@created = ();
system('launchctl', 'bootstrap', "gui/$>", $plist) == 0
    or die "Vapor is installed. Start the service in Vapor.\n";
PERL
}

install_new_host() {
  case "$VAPOR_RELEASE" in
    ""|"$VAPOR_PINNED_RELEASE"|"${VAPOR_PINNED_RELEASE#v}") ;;
    *) echo "Install the Vapor release supplied with this app." >&2; return 1 ;;
  esac
  [ "$(uname -m)" = arm64 ] || { echo "The Vapor service requires Apple silicon." >&2; return 1; }
  dir="$HOME/.local/bin"
  if [ "$REGISTER_SERVICE" -eq 0 ]; then require_empty_installation; fi
  require_unowned_host
  PAIR_ID="$(publish_new_host)"
  HOST_STAGE="$(mktemp -d "$HOME/.vapor-stage.XXXXXXXX")"
  if [ "$REGISTER_SERVICE" -eq 0 ]; then
    curl -q -fsSL --proto '=https' --proto-redir '=https' \
      "https://raw.githubusercontent.com/vaportown/vapor/$VAPOR_PINNED_RELEASE/scripts/install.sh" -o "$TMP_DIR/install-host.sh"
    actual="$(shasum -a 256 "$TMP_DIR/install-host.sh")"
    if [ "$VAPOR_PINNED_RELEASE:${actual%% *}" != "$VAPOR_BOOTSTRAP_SHA256" ]; then
      echo "The Vapor installer checksum did not match. Download it again." >&2
      return 1
    fi
    # Its PATH instructions point to the private staging home.
    /usr/bin/env -i HOME="$HOST_STAGE" PATH="$PATH" CURL_HOME=/var/empty VAPOR_VERSION="$VAPOR_PINNED_RELEASE" \
      /bin/sh "$TMP_DIR/install-host.sh" </dev/null >/dev/null
    require_empty_installation
  fi
  require_unowned_host
  publish_new_host
  echo "The Vapor service is installed. Return to Vapor and click Recheck."
}

install_host() {
  if [ "$HOST_ONLY" -eq 1 ] && { [ "$START_NEW_HOST" -eq 1 ] || [ "$REGISTER_SERVICE" -eq 1 ]; }; then
    install_new_host
    return
  fi
  case "$VAPOR_RELEASE" in
    "") VAPOR_TAG="$VAPOR_PINNED_RELEASE" ;;
    latest)
      VAPOR_TAG="$(curl -fsSL "https://api.github.com/repos/vaportown/vapor/releases/latest" | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
      if [ -z "$VAPOR_TAG" ]; then
        printf 'error: could not determine the latest vapor release\n' >&2
        exit 1
      fi
      ;;
    *) VAPOR_TAG="v${VAPOR_RELEASE#v}" ;;
  esac
  target=${VAPOR_TAG#v}
  valid_version='^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)(-[A-Za-z0-9-]+([.][A-Za-z0-9-]+)*)?([+][A-Za-z0-9-]+([.][A-Za-z0-9-]+)*)?$'
  if ! printf '%s\n' "$target" | awk -v pattern="$valid_version" 'NR == 1 && $0 ~ pattern { ok=1 } END { exit !(ok && NR == 1) }'; then
    echo "Invalid Vapor release version." >&2
    return 1
  fi
  dir="${VAPOR_INSTALL_DIR:-$HOME/.local/bin}"
  if [ -e "$dir/vapor" ] || [ -L "$dir/vapor" ] || [ -e "$dir/vapord" ] || [ -L "$dir/vapord" ]; then
    installed=$(host_version_pair) || return 1
    if meets_host_target; then
      echo "Vapor $installed is installed."
      return 0
    fi
    if "$dir/vapor" update --help >/dev/null 2>&1; then
      require_stopped_host || return 1
      "$dir/vapor" update --version "$target" --yes || return $?
      installed=$(host_version_pair) || return 1
      if meets_host_target; then
        echo "Vapor $installed is staged."
        return 0
      fi
      echo "Vapor $installed is installed. Use its installation method to update to $target." >&2
      return 1
    fi
    echo "This host predates managed updates. Finish its sessions and jobs, stop it through the service that started it, then update it through its installation method." >&2
    return 1
  fi
  require_empty_installation
  require_unowned_host
  # Fetch fully before executing: a failed or partial download cannot run.
  curl -fsSL "https://raw.githubusercontent.com/vaportown/vapor/${VAPOR_TAG}/scripts/install.sh" -o "$TMP_DIR/install-host.sh"
  require_empty_installation
  require_unowned_host
  VAPOR_VERSION="$VAPOR_TAG" /bin/sh "$TMP_DIR/install-host.sh"
  if [ "$START_NEW_HOST" -eq 1 ]; then
    require_unowned_host
    "$dir/vapor" daemon install
  fi
}

if [ "$HOST_ONLY" -eq 1 ]; then
  install_host
  exit
fi

if [ -z "$VERSION" ]; then
  TAG="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)"
  if [ -z "$TAG" ]; then
    printf 'error: could not determine latest release tag for %s\n' "$REPO" >&2
    exit 1
  fi
  VERSION="${TAG#v}"
else
  TAG="v${VERSION#v}"
  VERSION="${VERSION#v}"
fi

ARCHIVE="Vapor-${VERSION}-macos.zip"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"

printf 'Downloading %s...\n' "$ARCHIVE"
curl -fsSL "${BASE_URL}/${ARCHIVE}" -o "${TMP_DIR}/${ARCHIVE}"
curl -fsSL "${BASE_URL}/SHA256SUMS" -o "${TMP_DIR}/SHA256SUMS"

EXPECTED_SHA="$(awk -v f="$ARCHIVE" '$2 == f || $2 == ("*" f) { print $1; exit }' "${TMP_DIR}/SHA256SUMS")"
if [ -z "$EXPECTED_SHA" ]; then
  printf 'error: %s not listed in SHA256SUMS\n' "$ARCHIVE" >&2
  exit 1
fi

ACTUAL_SHA="$(shasum -a 256 "${TMP_DIR}/${ARCHIVE}" | awk '{ print $1 }')"
if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
  printf 'error: SHA-256 mismatch for %s\n  expected: %s\n  actual:   %s\n' "$ARCHIVE" "$EXPECTED_SHA" "$ACTUAL_SHA" >&2
  exit 1
fi

printf 'Verified SHA-256 (%s)\n' "$ACTUAL_SHA"
# Extract once, on the destination volume. A short copy cannot damage the installed app.
mkdir -p "$APP_DIR"
DEST="${APP_DIR%/}/$APP_NAME"
APP_STAGE=$(mktemp -d "${APP_DIR%/}/.vapor-install.XXXXXXXX")
ditto -x -k "${TMP_DIR}/${ARCHIVE}" "$APP_STAGE"

require_app() {
  if [ -L "$1" ] || [ -L "$1/Contents" ] || [ -L "$1/Contents/MacOS" ] ||
     [ -L "$1/Contents/MacOS/Vapor" ] || [ ! -f "$1/Contents/MacOS/Vapor" ] ||
     [ ! -x "$1/Contents/MacOS/Vapor" ] || [ -L "$1/Contents/Info.plist" ] ||
     [ ! -f "$1/Contents/Info.plist" ] ||
     [ "$(plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist")" != town.vapor.mac ]; then
    printf 'Expected a Vapor app at %s. Check the bundle and try again.\n' "$1" >&2
    exit 1
  fi
}
require_app "$APP_STAGE/$APP_NAME"
mode=4 # Darwin RENAME_EXCL
if [ -e "$DEST" ] || [ -L "$DEST" ]; then
  STAGED_APP=$(app_id "$APP_STAGE/$APP_NAME")
  PREVIOUS_APP=$(app_id "$DEST")
  require_app "$DEST"
  mode=2 # Darwin RENAME_SWAP
fi

# The standalone installer can use Darwin's atomic rename without developer tools.
# A swap leaves the previous bundle in APP_STAGE for cleanup.
osascript -l JavaScript - "$APP_STAGE/$APP_NAME" "$DEST" "$mode" <<'JS'
ObjC.bindFunction("renamex_np", ["int", ["char *", "char *", "unsigned int"]])
function run(args) {
    if ($.renamex_np(args[0], args[1], Number(args[2])) !== 0)
        throw Error("Could not install Vapor at " + args[1] + ". Try a writable APFS volume.")
}
JS
clear_app_stage
printf 'Installed Vapor %s at %s\n' "$VERSION" "$DEST"
printf 'If Vapor is open, finish dictation and save your work, then quit Vapor and reopen it in Finder.\n'

if [ "$WITH_VAPOR" -eq 1 ]; then
  install_host
fi
