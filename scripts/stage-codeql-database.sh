#!/usr/bin/env bash
set -euo pipefail
codeql=$1
database=$2
language=$3
archive=$4
case "$language" in swift|python) ;; *) exit 2 ;; esac
"$codeql" database cleanup "$database" --cache-cleanup=clear
"$codeql" database bundle "$database" --name="$language" --output="$archive"
python3 - "$archive" "$language" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    for member in ('codeql-database.yml', 'src.zip'):
        assert archive.getinfo(f'{sys.argv[2]}/{member}').file_size > 0
PY
