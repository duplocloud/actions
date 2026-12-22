#!/usr/bin/env bash
# Refuses a deploy of code that never ran on an earlier environment. For each extension dir it takes the git tree of
# that dir at HEAD and looks for the same tree among the commits GitHub recorded as successfully deployed to
# PROMOTED_FROM (the deployments a job with `environment: <name>` creates). Comparing trees, not commits, lets a
# squash or merge commit on the release branch pass as long as the extension's files are byte-identical to what ran.
#
# Env: PROMOTED_FROM, EXTENSIONS (space-separated dirs), GH_TOKEN (needs deployments: read), GITHUB_REPOSITORY,
#      GATE_LOOKBACK (deployments to inspect, default 100). Needs a checkout whose remote can fetch those commits.
set -euo pipefail
# shellcheck source=github-api.sh
. "$(dirname "${BASH_SOURCE[0]}")/github-api.sh"

from="${PROMOTED_FROM:?}"; lookback="${GATE_LOOKBACK:-100}"
read -r -a dirs <<<"${EXTENSIONS:-}"
[ ${#dirs[@]} -gt 0 ] || { echo "No extensions to check."; exit 0; }

# The successful deployments to the earlier environment, newest first, one sha per line.
deps=$(gh_api "repos/$GITHUB_REPOSITORY/deployments?environment=$from&per_page=$lookback" | jq -r '.[] | "\(.id) \(.sha)"')
shas=""
while read -r id sha; do
  [ -n "$id" ] || continue
  state=$(gh_api "repos/$GITHUB_REPOSITORY/deployments/$id/statuses?per_page=1" | jq -r '.[0].state // empty')
  [ "$state" = success ] && shas="$shas$sha"$'\n'
done <<<"$deps"
shas=$(printf '%s' "$shas" | awk 'NF && !seen[$0]++')
[ -n "$shas" ] || { echo "::error::No successful deployment to $from is recorded; deploy there first."; exit 1; }

# "<dir> <tree> <sha>" for every extension dir at every deployed commit.
seen=""
while read -r sha; do
  git cat-file -e "$sha^{commit}" 2>/dev/null || git fetch -q --no-tags origin "$sha" 2>/dev/null || continue
  for d in "${dirs[@]}"; do
    t=$(git rev-parse -q --verify "$sha:${d%/}" 2>/dev/null || true)
    [ -n "$t" ] && seen="$seen${d%/} $t $sha"$'\n'
  done
done <<<"$shas"

bad=()
for d in "${dirs[@]}"; do
  d="${d%/}"; t=$(git rev-parse "HEAD:$d")
  hit=$(printf '%s' "$seen" | awk -v d="$d" -v t="$t" '$1 == d && $2 == t { print $3; exit }')
  if [ -n "$hit" ]; then echo "$d: same files ran on $from at ${hit:0:12}."
  else bad+=("$d"); fi
done
if [ ${#bad[@]} -gt 0 ]; then
  echo "::error::Never deployed to $from with these exact files: ${bad[*]}. Merge through the $from branch first."
  exit 1
fi
