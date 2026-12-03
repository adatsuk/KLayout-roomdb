#!/usr/bin/env bash
# Compare vendored KLayout version (klayout-src/version.sh) to the latest
# upstream GitHub release tag of KLayout/klayout.
#
# Exit 0  — up to date (or ONLY_WARN=1 and behind)
# Exit 1  — behind upstream (default) or script error
# Exit 2  — could not determine versions / API failure
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION_FILE="${VERSION_FILE:-$ROOT/klayout-src/version.sh}"
UPSTREAM_REPO="${UPSTREAM_REPO:-KLayout/klayout}"
# Fail the job when behind unless ONLY_WARN=1
ONLY_WARN="${ONLY_WARN:-0}"

if [[ ! -f "$VERSION_FILE" ]]; then
  echo "error: missing $VERSION_FILE" >&2
  exit 2
fi

vendored="$(
  # shellcheck disable=SC1090
  sed -n 's/^KLAYOUT_VERSION="\([^"]*\)".*/\1/p' "$VERSION_FILE" | head -n1
)"
if [[ -z "$vendored" ]]; then
  echo "error: could not parse KLAYOUT_VERSION from $VERSION_FILE" >&2
  exit 2
fi

api_url="https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest"
hdr=(-H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")
if [[ -n "${GITHUB_TOKEN:-${GH_TOKEN:-}}" ]]; then
  hdr+=(-H "Authorization: Bearer ${GITHUB_TOKEN:-$GH_TOKEN}")
fi

json="$(curl -fsSL "${hdr[@]}" "$api_url")" || {
  echo "error: failed to fetch $api_url" >&2
  exit 2
}

latest_tag="$(printf '%s' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
if [[ -z "$latest_tag" ]]; then
  echo "error: no tag_name in GitHub releases/latest response" >&2
  exit 2
fi

latest_ver="${latest_tag#v}"

echo "Vendored KLayout : $vendored  ($VERSION_FILE)"
echo "Upstream latest  : $latest_ver  (tag $latest_tag from $UPSTREAM_REPO)"

# Numeric-ish compare: split on non-digits, compare fields left-to-right.
version_lt() {
  local a="$1" b="$2"
  local IFS='.'
  # shellcheck disable=SC2206
  local aa=($a) bb=($b)
  local i n=${#aa[@]}
  if (( ${#bb[@]} > n )); then n=${#bb[@]}; fi
  for ((i = 0; i < n; i++)); do
    local x="${aa[i]:-0}" y="${bb[i]:-0}"
    x="${x%%[!0-9]*}"
    y="${y%%[!0-9]*}"
    x="${x:-0}"
    y="${y:-0}"
    if ((10#$x < 10#$y)); then return 0; fi
    if ((10#$x > 10#$y)); then return 1; fi
  done
  return 1
}

if [[ "$vendored" == "$latest_ver" ]]; then
  echo "OK: vendored tree matches latest upstream release."
  exit 0
fi

if version_lt "$vendored" "$latest_ver"; then
  echo "BEHIND: upstream released $latest_ver; vendored is still $vendored."
  echo "Action: bump klayout-src/ to tag $latest_tag (see README Upstream)."
  if [[ "$ONLY_WARN" == "1" ]]; then
    exit 0
  fi
  exit 1
fi

echo "NOTE: vendored ($vendored) is ahead of or diverged from latest release ($latest_ver)."
exit 0
