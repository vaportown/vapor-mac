#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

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
# The release workflow of vaportown/vapor-mac, on a version tag or a manual release run, is
# the one producer of official builds. PR and branch CI also call this script and never are.
case "${GITHUB_EVENT_NAME:-}:${GITHUB_REF:-}" in
  push:refs/tags/v*|workflow_dispatch:*) release_event=1 ;;
  *) release_event=0 ;;
esac
if [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REPOSITORY:-}" == vaportown/vapor-mac && "$release_event" == 1 &&
      "${GITHUB_WORKFLOW_REF:-}" == vaportown/vapor-mac/.github/workflows/release.yml@* ]]; then
  export VAPOR_OFFICIAL_BUILD=1
else
  unset VAPOR_OFFICIAL_BUILD
fi
bash "$ROOT_DIR/scripts/bundle-app.sh" "$@" --browser-app "$STAGING/VaporBrowser.app" --preserve-browser-signature
