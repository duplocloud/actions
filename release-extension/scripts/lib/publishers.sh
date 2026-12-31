# shellcheck shell=bash
# The binding of each manifest id to the one repository that publishes it. Sourced by release.sh. The map is written
# beside the publisher role's grants from the same list, so a refusal here is one AWS would make at the upload, after
# the release and the version already exist.

_publishers_key="publishers/extension-publishers.json"

# prod_console <url>: return 0 when the URL's host is the production console, under either of its names.
prod_console() {
  local host=${1#*://}
  host="${host%%/*}"; host="${host%%:*}"
  case "${host,,}" in console.duplocloud.com|console.prod-secure.duplocloud.net) return 0 ;; esac
  return 1
}

# load_publishers <bucket> <file>: fetch the binding map into <file>. Exit 1 when it cannot be read or is malformed.
load_publishers() {
  local bucket=$1 file=$2 out
  if ! out="$(aws s3api get-object --bucket "$bucket" --key "$_publishers_key" "$file" 2>&1)"; then
    echo "::error::could not read the manifest id bindings at s3://$bucket/$_publishers_key: $out" >&2
    return 1
  fi
  if ! jq -e '(.manifest_ids | type) == "object"' "$file" >/dev/null 2>&1; then
    echo "::error::s3://$bucket/$_publishers_key has no manifest_ids object." >&2
    return 1
  fi
}

# check_publisher <file> <manifest-id> <repository>: exit 1 unless the map binds the id to the repository.
check_publisher() {
  local file=$1 id=$2 repo=$3 owner
  owner="$(jq -r --arg id "$id" '.manifest_ids[$id] // empty' "$file")" || return 1
  if [ -z "$owner" ]; then
    echo "::error::manifest id $id is not bound to any repository, so $repo cannot release it. Add it to $repo's manifest_ids under extension_publisher_repositories in duplocloud-internal/ai-release." >&2
    return 1
  fi
  if [ "$owner" != "$repo" ]; then
    echo "::error::manifest id $id is bound to $owner, so $repo cannot release it." >&2
    return 1
  fi
}
