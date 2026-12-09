#!/usr/bin/env bash
# The hosted release must embed the explicitly admitted Browser, never /latest.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$#" -eq 1 && ( "$1" == "--help" || "$1" == "-h" ) ]]; then
  exec bash "$ROOT_DIR/scripts/bundle-app.sh" --help
fi
for argument in "$@"; do
  if [[ "$argument" == "--browser-app" || "$argument" == "--skip-builtins" ]]; then
    echo "error: release Browser identity is controlled by its reviewed pin" >&2
    exit 1
  fi
done
STAGING="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/vapor-release-browser.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
python3 "$ROOT_DIR/scripts/stage-browser-release.py" \
  --pin "$ROOT_DIR/Resources/Builtins/browser-release.json" \
  --output "$STAGING/VaporBrowser.app"
# The release workflow of vaportown/vapor-mac is the one producer of official builds.
if [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REPOSITORY:-}" == vaportown/vapor-mac ]]; then
  export VAPOR_OFFICIAL_BUILD=1
fi
bash "$ROOT_DIR/scripts/bundle-app.sh" "$@" --browser-app "$STAGING/VaporBrowser.app" --preserve-browser-signature
