#!/usr/bin/env bash
# Lists the extensions a push changed, for a deploy job and for a per-team matrix.
#
# An extension is a directory holding manifest.json (extensions/*/ or extension/). It is listed when a file under it
# changed between BASE and HEAD, or every extension when ALL=true or BASE is empty, all zeros or not in the history.
# With CONFIG set, each entry also carries the owning team from <dir>/config/<CONFIG>.json "workspace"; an extension
# without one is left out of the matrix with a warning, so nothing reaches a team-gated environment without an owner.
#
# Writes to GITHUB_OUTPUT (or stdout):
#   extensions  space-separated dirs                     e.g. extensions/fb-s3 extensions/fb-quota
#   matrix      JSON array for strategy.matrix           [{"dir":"extensions/fb-s3","name":"fb-s3","workspace":"storage"}]
#   any         true when at least one extension is listed
set -euo pipefail
# shellcheck source=github-api.sh
. "$(dirname "${BASH_SOURCE[0]}")/github-api.sh"

base="${BASE:-}"; head="${HEAD:-HEAD}"; config="${CONFIG:-}"; all="${ALL:-false}"
# DEPLOYED_TO=<environment>: diff from the newest commit GitHub recorded as successfully deployed there instead of the
# push's previous head, so an extension whose deploy failed, or whose run was replaced in the queue, stays listed until
# a run that included it succeeds. Needs GH_TOKEN with deployments: read and GITHUB_REPOSITORY.
if [ -n "${DEPLOYED_TO:-}" ] && [ "$all" != true ]; then
  base=""
  ids=$(gh_api "repos/$GITHUB_REPOSITORY/deployments?environment=$DEPLOYED_TO&per_page=100" | jq -r '.[] | "\(.id) \(.sha)"')
  while read -r id sha; do
    [ -n "$id" ] || continue
    state=$(gh_api "repos/$GITHUB_REPOSITORY/deployments/$id/statuses?per_page=1" | jq -r '.[0].state // empty')
    if [ "$state" = success ]; then base=$sha; break; fi
  done <<<"$ids"
  if [ -n "$base" ]; then
    git cat-file -e "$base^{commit}" 2>/dev/null || git fetch -q --no-tags origin "$base" 2>/dev/null || true
    echo "Diffing from ${base:0:12}, the last successful deployment to $DEPLOYED_TO."
  else
    echo "No successful deployment to $DEPLOYED_TO is recorded."
  fi
fi
if [ "$all" != true ]; then
  if [ -z "$base" ] || [ -z "${base//0/}" ] || ! git cat-file -e "$base^{commit}" 2>/dev/null; then
    echo "No usable base commit ('$base'); listing every extension."; all=true
  fi
fi

shopt -s nullglob
dirs=(); config_only=(); matrix="[]"
for m in extensions/*/manifest.json extension/manifest.json; do
  [ -f "$m" ] || continue   # nullglob drops an unmatched pattern, not the literal extension/manifest.json
  dir=$(dirname "$m"); name=$(basename "$dir")
  if [ "$all" != true ] && git diff --quiet "$base" "$head" -- "$dir"; then continue; fi
  dirs+=("$dir")
  # Only settings or status checks changed: the deploy can skip reloading a version the platform already runs.
  if [ "$all" != true ] && git diff --quiet "$base" "$head" -- "$dir" ":(exclude)$dir/config"; then config_only+=("$dir"); fi
  [ -n "$config" ] || { matrix=$(jq -c --arg d "$dir" --arg n "$name" '. + [{dir:$d, name:$n}]' <<<"$matrix"); continue; }
  ws=$(jq -r '.workspace // empty' "$dir/config/$config.json" 2>/dev/null || true)
  if [ -z "$ws" ]; then
    echo "::warning::$name changed but $dir/config/$config.json names no \"workspace\"; it is left out of the matrix."
    continue
  fi
  [[ "$ws" =~ ^[a-z0-9][a-z0-9-]*$ ]] \
    || { echo "::error::$name: workspace \"$ws\" must be lowercase letters, digits and hyphens (it names an environment)."; exit 1; }
  matrix=$(jq -c --arg d "$dir" --arg n "$name" --arg w "$ws" '. + [{dir:$d, name:$n, workspace:$w}]' <<<"$matrix")
done

# Without CONFIG the matrix holds every listed dir; with it, only those that name an owner.
any=false; [ "$(jq length <<<"$matrix")" -gt 0 ] && any=true
out="${GITHUB_OUTPUT:-/dev/stdout}"
{
  echo "extensions=${dirs[*]-}"
  echo "config-only=${config_only[*]-}"
  echo "matrix=$matrix"
  echo "any=$any"
} >> "$out"
echo "Changed extensions: ${dirs[*]-}"
[ ${#config_only[@]} -eq 0 ] || echo "Of those, only config/ changed in: ${config_only[*]}"
