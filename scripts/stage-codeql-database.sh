#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

set -euo pipefail
codeql=$1
database=$2
language=$3
archive=$4
case "$language" in swift|python) ;; *) exit 2 ;; esac
"$codeql" database cleanup "$database" --cache-cleanup=clear
"$codeql" database bundle "$database" --name="$language" --output="$archive"
source_sha="$(git rev-parse HEAD)"
test "$source_sha" = "$GITHUB_SHA"
python3 "$(dirname "$0")/check-codeql-database.py" "$archive" "$language" "$source_sha"
