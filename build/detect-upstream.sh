#!/usr/bin/env bash
# Prints the newest maintained OpenStack series that has a Trove stable
# branch (e.g. 2026.2), from `git ls-remote` on opendev.org/openstack/trove.
# VERSION follows the OpenStack series: a new stable/YYYY.N branch on Trove
# means a new release to publish. Building it first needs pinned trove and
# requirements commits for that series in build/dib-build.sh.
# Runs in the upstream-watch reusable workflow: keep it to bash + git + sort
# + curl + jq.

set -euo pipefail

REPO='https://opendev.org/openstack/trove.git'

refs=$(git ls-remote --heads "$REPO" 'stable/*') || {
  echo "::error::could not list branches of $REPO" >&2
  exit 1
}

latest=$(printf '%s\n' "$refs" \
  | sed -nE 's#^[0-9a-f]+\s+refs/heads/stable/([0-9]{4}\.[0-9]+)$#\1#p' \
  | sort -V \
  | tail -n1)

if [[ -z "$latest" ]]; then
  echo "::error::no stable/YYYY.N branch found on $REPO" >&2
  exit 1
fi

# Monthly rebuild: the Ubuntu packages of the image only change with a new build.
# A -rN rebuild of the current version is still current; once its published build is over
# 30 days old, print the next -rN: merging that pull request publishes the same version
# with fresh packages.
MAX_AGE_DAYS=30
current=$(tr -d '[:space:]' < VERSION 2>/dev/null || true)
if [[ "${current%-r*}" == "$latest" ]]; then
  latest=$current
  built=$(curl -fsSL --retry 3 -A openimages-ci \
      https://images.openimages.cloud/trove-guest-image/versions.json \
    | jq -r --arg v "$current" '.versions[] | select(.version == $v) | .built_at') || built=""
  if ! built_s=$(date -d "${built:-none}" +%s 2>/dev/null); then
    echo "::warning::no published build date for $current, no rebuild check" >&2
  elif (( $(date +%s) - built_s > MAX_AGE_DAYS * 86400 )); then
    n=0
    if [[ "$current" =~ -r([0-9]+)$ ]]; then n=${BASH_REMATCH[1]}; fi
    latest="${current%-r*}-r$((n + 1))"
    echo "$current was built on $built: rebuild due as $latest" >&2
  fi
fi

printf '%s\n' "$latest"
