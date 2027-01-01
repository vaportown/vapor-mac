#!/bin/sh
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

set -eu

# Existing host-only callers use this script. The desktop has a separate signed installer.
DESKTOP_GUIDE="https://vapor.town/docs/mac-app#switch"
HOST_ONLY=0
START_NEW_HOST=0
# Keep the host pin equal to LocalDaemonDiscovery.pinnedRelease.
VAPOR_PINNED_RELEASE="v0.7.81"
VAPOR_RELEASE=""

usage() {
  cat <<EOF
Download Vapor for Mac and check an existing installation at
$DESKTOP_GUIDE

To install or update only the local host on macOS, run
  sh scripts/install.sh --host-only [--start-new-host] [--vapor-version <version>]

Only --start-new-host starts the service after a fresh installation.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --app-dir|--version|--with-vapor)
      usage >&2
      exit 2
      ;;
    --start-new-host)
      START_NEW_HOST=1
      shift
      ;;
    --host-only)
      HOST_ONLY=1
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

if [ "$HOST_ONLY" -ne 1 ]; then
  usage >&2
  exit 2
fi

if [ "$(uname -s)" != "Darwin" ]; then
  printf 'error: Vapor for macOS requires macOS.\n' >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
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

install_host
