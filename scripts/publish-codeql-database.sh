#!/usr/bin/env bash
set -euo pipefail
[[ "$GITHUB_REPOSITORY" == vaportown/vapor-mac && "$GITHUB_REF" == refs/heads/main ]]
[[ "$GITHUB_SHA" =~ ^[a-f0-9]{40}$ ]]
case "$LANGUAGE" in swift|python) ;; *) exit 2 ;; esac
endpoint="repos/$GITHUB_REPOSITORY/code-scanning/codeql/databases/$LANGUAGE"
archive="$RUNNER_TEMP/verified-database/$LANGUAGE-database.zip"
current_main="$(gh api "repos/$GITHUB_REPOSITORY/commits/main" --jq .sha)"
if [[ "$current_main" != "$GITHUB_SHA" ]]; then
  echo "A newer main commit owns the public database update."
  exit 0
fi
python3 "$(dirname "$0")/check-codeql-database.py" "$archive" "$LANGUAGE" "$GITHUB_SHA"
archive_size="$(wc -c < "$archive" | tr -d '[:space:]')"
verify_published() {
  local metadata
  metadata="$(gh api "$endpoint" --jq '[.commit_oid, (.size | tostring)] | join(" ")')" || return 1
  [[ "$metadata" == "$GITHUB_SHA $archive_size" ]] || return 1
  gh api -H 'Accept: application/zip' "$endpoint" > "$RUNNER_TEMP/published.zip" && cmp -s "$archive" "$RUNNER_TEMP/published.zip"
}
if verify_published; then exit 0; fi
# Use the database endpoint and parameters of the pinned CodeQL Action.
# An interrupted POST can still commit. Check the bytes before any retry.
if ! curl --fail-with-body --silent --show-error --connect-timeout 10 --max-time 240 \
  -H "Authorization: Bearer $GH_TOKEN" -H 'Content-Type: application/zip' \
  --data-binary "@$archive" -o "$RUNNER_TEMP/database-response.json" \
  "https://uploads.github.com/$endpoint?name=$LANGUAGE-database&commit_oid=$GITHUB_SHA"; then
  echo "Checking whether GitHub received the database after an interrupted response."
fi
for delay in 0 2 5 10 20; do
  sleep "$delay"
  if verify_published; then exit 0; fi
done
echo "GitHub has not confirmed the exact database bytes for $GITHUB_SHA." >&2
exit 1
