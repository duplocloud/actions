#!/usr/bin/env bash
# Sourced by targets.sh and promotion-gate.sh. gh_api <path> GETs one GitHub REST route with curl and prints the JSON,
# so the scripts need only curl and jq: self-hosted runner images often lack the gh CLI. GITHUB_API_URL is set by
# Actions (and points at the right host on GitHub Enterprise); GH_TOKEN needs deployments: read.
gh_api() {
  [ -n "${GH_TOKEN:-}" ] || { echo "::error::GH_TOKEN is not set; pass github-token (it needs deployments: read)." >&2; return 1; }
  curl -fsS -m 30 -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" "${GITHUB_API_URL:-https://api.github.com}/$1"
}
