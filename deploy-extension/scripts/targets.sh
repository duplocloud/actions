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

base="${BASE:-}"; head="${HEAD:-HEAD}"; config="${CONFIG:-}"; all="${ALL:-false}"
if [ "$all" != true ]; then
  if [ -z "$base" ] || [ -z "${base//0/}" ] || ! git cat-file -e "$base^{commit}" 2>/dev/null; then
    echo "No usable base commit ('$base'); listing every extension."; all=true
  fi
fi

shopt -s nullglob
dirs=(); matrix="[]"
for m in extensions/*/manifest.json extension/manifest.json; do
  dir=$(dirname "$m"); name=$(basename "$dir")
  if [ "$all" != true ] && git diff --quiet "$base" "$head" -- "$dir"; then continue; fi
  dirs+=("$dir")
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
  echo "matrix=$matrix"
  echo "any=$any"
} >> "$out"
echo "Changed extensions: ${dirs[*]-}"
