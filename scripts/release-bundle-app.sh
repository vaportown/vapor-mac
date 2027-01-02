#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: MIT

# The fixture still verifies the exact Browser that existing installations contain.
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
bash "$ROOT_DIR/scripts/bundle-app.sh" "$@" --browser-app "$STAGING/VaporBrowser.app" --preserve-browser-signature
