#!/usr/bin/env bash
# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

# One-time connection of this repository to App Store Connect, run on the Mac that holds Apple's downloaded team key.
# The key needs the Admin role: the upload signs with a cloud-managed distribution certificate.
# The key's contents never leave this script: they go straight into the main-only `ios-testflight` environment.
#   scripts/ios-testflight-configure.sh /path/to/AuthKey_KEYID.p8 ISSUER_ID APPLE_TEAM_ID
set -euo pipefail
umask 077
if [[ $# -ne 3 ]]; then echo "Usage: $0 /path/to/AuthKey_KEYID.p8 ISSUER_ID APPLE_TEAM_ID" >&2; exit 2; fi
key="$1" issuer="$2" team="$3"
name=$(basename "$key")
if [[ ! -f "$key" || ! "$name" =~ ^(AuthKey|ApiKey)_([A-Za-z0-9]+)\.p8$ ]]; then
  echo "Use Apple's downloaded AuthKey_KEYID.p8 file." >&2; exit 2
fi
key_id="${BASH_REMATCH[2]}"
[[ "$issuer" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] || { echo "Check the Issuer ID." >&2; exit 2; }
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "Check the Team ID." >&2; exit 2; }
repo=vaportown/vapor-mac
env=ios-testflight
# The environment exists, and only main may use it.
gh api -X PUT "repos/$repo/environments/$env" \
  -F 'deployment_branch_policy[protected_branches]=false' -F 'deployment_branch_policy[custom_branch_policies]=true' >/dev/null
others=$(gh api "repos/$repo/environments/$env/deployment-branch-policies" --jq '.branch_policies[] | select(.name != "main") | .id')
for existing in $others; do
  gh api -X DELETE "repos/$repo/environments/$env/deployment-branch-policies/$existing"
done
gh api "repos/$repo/environments/$env/deployment-branch-policies" --jq '.branch_policies[].name' | grep -qx main \
  || gh api -X POST "repos/$repo/environments/$env/deployment-branch-policies" -f name=main -f type=branch >/dev/null
printf '%s' "$key_id" | gh secret set ASC_KEY_ID --repo "$repo" --env "$env"
printf '%s' "$issuer" | gh secret set ASC_ISSUER_ID --repo "$repo" --env "$env"
base64 < "$key" | tr -d '\n' | gh secret set ASC_KEY_P8_BASE64 --repo "$repo" --env "$env"
gh variable set APPLE_TEAM_ID --body "$team" --repo "$repo" --env "$env"
echo "Connected $repo to App Store Connect (key $key_id, team $team). Only main can use it."
