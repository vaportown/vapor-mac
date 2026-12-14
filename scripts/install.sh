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
# The vapor + vapord release this version of Vapor for Mac installs; equal to
# LocalDaemonDiscovery.pinnedRelease (checked by scripts/verify-repo.sh).
VAPOR_PINNED_RELEASE="v0.7.28"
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

if [ "$(uname -s)" != "Darwin" ]; then
  printf 'error: Vapor for macOS requires macOS.\n' >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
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

install_host() {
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
