#!/usr/bin/env bash
# Hot-loads built extension bundles onto one DuploCloud platform, applies the settings kept in git, and runs each
# extension's read-only status checks. Works on a devkit repository's layout and needs no devkit script:
#
#   <dir>/manifest.json
#   <dir>/dist/extension.zip | agent.zip                   one bundle built from the host's SDK, or
#   <dir>/dist/sdk-<v>/extension.zip | agent.zip           one bundle per SDK version (the host's own one is loaded)
#   <dir>/config/<config>.json                             optional: settings and status checks, no secrets
#
# config/<config>.json:
#   { "endpoint": "/v1/aiservicedesk/admin/extensions/<id>/settings",   settings route (optional)
#     "settings": { ... },                                              fields merged into the live settings
#     "status":   [ { "name", "method"?, "path", "body"?, "summary"? } ] read-only checks, summary is a jq filter
#     "workspace": "<team>" }                                           owner, read by extension-targets
#
# Env: DUPLO_HOST, DUPLO_TOKEN, EXTENSIONS (space-separated dirs; empty = every dir with a built bundle), CONFIG,
#      CONFIG_ONLY (dirs whose changes are all under config/: a version the host already runs is not reloaded),
#      REQUIRE_VERSION_BUMP (true|false), STATUS (strict|warn|off), SETTINGS_RETRIES.
set -euo pipefail

host="${DUPLO_HOST:-}"; host="${host%/}"
token="${DUPLO_TOKEN:-}"
config="${CONFIG:-}"
bump="${REQUIRE_VERSION_BUMP:-true}"
status_mode="${STATUS:-strict}"
retries="${SETTINGS_RETRIES:-3}"
[ -n "$host" ]  || { echo "::error::DUPLO_HOST is not set."; exit 1; }
[ -n "$token" ] || { echo "::error::DUPLO_TOKEN is not set. Set oidc-trust, or provide DUPLO_TOKEN on the job."; exit 1; }
case "$status_mode" in strict|warn|off) ;; *) echo "::error::status must be strict, warn or off."; exit 1 ;; esac

auth=(-H "Authorization: Bearer $token")
api() { curl -fsS -m 60 "${auth[@]}" "$@"; }
# is2xx <code>: only an answered 2xx is a success. curl writes 000 when nothing connected or the request timed out.
is2xx() { [[ "${1:-}" == 2?? ]]; }

shopt -s nullglob
read -r -a dirs <<<"${EXTENSIONS:-}"
if [ ${#dirs[@]} -eq 0 ]; then
  for m in extensions/*/manifest.json extension/manifest.json; do
    d=$(dirname "$m"); b=("$d"/dist/*.zip "$d"/dist/sdk-*/*.zip); [ ${#b[@]} -gt 0 ] && dirs+=("$d")
  done
fi
[ ${#dirs[@]} -gt 0 ] || { echo "No extension with a built bundle; nothing to deploy."; exit 0; }

host_sdk=$(api "$host/v1/aiservicedesk/extensions/sdk-version" | jq -r '.version // empty' || true)
[ -n "$host_sdk" ] || { echo "::error::Could not read the SDK version from $host/v1/aiservicedesk/extensions/sdk-version."; exit 1; }
loaded=$(api "$host/v1/aiservicedesk/admin/extensions" | jq -c '[(.data? // .)[]? | {extensionId, version, isCurrent}]')
echo "Host $host runs SDK $host_sdk."

# bundle_for <dir>: the bundle the host takes. The host loads only a bundle whose sdkVersion equals its own.
bundle_for() {
  local d="${1%/}" z
  for z in "$d"/dist/extension.zip "$d"/dist/agent.zip; do [ -f "$z" ] && { echo "$z"; return; }; done
  for z in "$d"/dist/sdk-*/extension.zip "$d"/dist/sdk-*/agent.zip; do
    [ "$(unzip -p "$z" manifest.json | jq -r '.sdkVersion // empty')" = "$host_sdk" ] && { echo "$z"; return; }
  done
  return 0
}

MERGE='
def deepmerge($a; $b):
  if ($a|type) == "object" and ($b|type) == "object" then
    reduce ($b|keys_unsorted[]) as $k ($a; .[$k] = deepmerge($a[$k]; $b[$k]))
  elif ($a|type) == "array" and ($b|type) == "array" and ($b|length) > 0 and all($b[]; type == "object" and has("key")) then
    ($a | map(. as $c | ([$b[] | select(.key == $c.key)] | first) as $u | if $u == null then $c else deepmerge($c; $u) end))
    + [$b[] | . as $u | select(($a | map(.key) | index($u.key)) == null)]
  else $b end;
deepmerge($cur; $want)'

# apply_settings <dir> <file>: merges the file's settings into the live ones and PUTs only a difference.
apply_settings() {
  local d=$1 f=$2 endpoint cur new strip resp code
  endpoint=$(jq -r '.endpoint // empty' "$f")
  [ -n "$endpoint" ] || return 0
  cur=$(api "$host$endpoint" | jq '.data // .') || return 1
  new=$(jq -n --argjson cur "$cur" --argjson want "$(jq '.settings // {}' "$f")" "$MERGE") || return 1
  strip='del(.updatedAt, .updatedBy, .id)'
  if [ "$(jq -S "$strip" <<<"$cur")" = "$(jq -S "$strip" <<<"$new")" ]; then echo "$d: settings already match $f"; return 0; fi
  resp=$(mktemp)
  code=$(curl -sS -m 60 -o "$resp" -w '%{http_code}' -X PUT "${auth[@]}" -H "Content-Type: application/json" \
    -d "$new" "$host$endpoint") || true
  if is2xx "$code"; then echo "$d: applied settings from $f"; rm -f "$resp"; return 0; fi
  echo "$d: the platform refused the settings in $f (HTTP $code): $(jq -r '.message // .' "$resp" 2>/dev/null | head -c 300)" >&2
  rm -f "$resp"; return 1
}

# run_status <dir> <file>: runs the read-only checks and prints only their summaries. Returns 1 when one fails.
run_status() {
  local d=$1 f=$2 n i name method path body filter resp code args rc=0
  n=$(jq '.status // [] | length' "$f")
  for ((i = 0; i < n; i++)); do
    name=$(jq -r ".status[$i].name" "$f"); method=$(jq -r ".status[$i].method // \"GET\"" "$f")
    path=$(jq -r ".status[$i].path" "$f"); body=$(jq -r ".status[$i].body // empty | if type == \"string\" then . else tojson end" "$f")
    filter=$(jq -r ".status[$i].summary // \".\"" "$f")
    echo "::group::$d · $name"
    resp=$(mktemp)
    args=(-sS -m 180 -o "$resp" -w '%{http_code}' -X "$method" "${auth[@]}")
    [ -n "$body" ] && args+=(-H "Content-Type: application/json" -d "$body")
    code=$(curl "${args[@]}" "$host$path") || true
    if is2xx "$code"; then jq "(.data // .) | $filter" "$resp" || { echo "$d $name: the summary filter failed" >&2; rc=1; }
    else echo "$d $name answered HTTP $code: $(jq -r '.message // .' "$resp" 2>/dev/null | head -c 300)" >&2; rc=1; fi
    rm -f "$resp"
    echo "::endgroup::"
  done
  return $rc
}

failed=()
for d in "${dirs[@]}"; do
  d="${d%/}"
  [ -f "$d/manifest.json" ] || { echo "::error::$d/manifest.json not found."; failed+=("$d"); continue; }
  z=$(bundle_for "$d")
  if [ -z "$z" ]; then
    echo "::error::$d has no bundle for the host's SDK $host_sdk. Build it, or add $host_sdk to DUPLO_SDK_VERSIONS."
    failed+=("$d"); continue
  fi
  id=$(unzip -p "$z" manifest.json | jq -r '.id'); ver=$(unzip -p "$z" manifest.json | jq -r '.version')
  echo "==================== $d: $id v$ver ($z) ===================="

  # The platform only best-effort-unloads the previous backend, so reloading the version it already runs can keep the
  # old code. A changed extension has to carry a new version.
  cur_ver=$(jq -r --arg id "$id" '[.[] | select(.extensionId == $id and (.isCurrent != false))][0].version // empty' <<<"$loaded")
  skip_load=false
  if [ "$cur_ver" = "$ver" ] && [[ " ${CONFIG_ONLY:-} " == *" $d "* ]]; then
    echo "$d: only config/ changed and $id v$ver is already live on $host; not reloading it."
    skip_load=true
  elif [ "$cur_ver" = "$ver" ]; then
    if [ "$bump" = true ]; then
      echo "::error::$id v$ver is already loaded on $host. Bump manifest.version in $d/manifest.json, or rerun with force to reload the same version."
      failed+=("$d"); continue
    fi
    echo "::warning::$id v$ver is already loaded; reloading the same version (force). The old backend may keep running."
  fi

  if [ "$skip_load" != true ]; then
    resp=$(mktemp)
    code=$(curl -sS -m 300 -o "$resp" -w '%{http_code}' -X POST "${auth[@]}" -H "Content-Type: application/zip" \
      --data-binary @"$z" "$host/v1/aiservicedesk/admin/extensions/load-bundle") || true
    if ! is2xx "$code"; then
      echo "::error::$d: load-bundle answered HTTP ${code:-none}: $(head -c 300 "$resp")"
      [ "$code" = 413 ] && echo "::error::413 means the proxy in front of $host refuses a body this large; raise its request size limit."
      rm -f "$resp"; failed+=("$d"); continue
    fi
    rm -f "$resp"

    # The load answered; confirm the platform now lists this version as current.
    now=$(api "$host/v1/aiservicedesk/admin/extensions" \
      | jq -r --arg id "$id" '[(.data? // .)[]? | select(.extensionId == $id and (.isCurrent != false))][0].version // empty' || true)
    if [ "$now" != "$ver" ]; then
      echo "::error::$d: loaded, but $host lists $id at '${now:-nothing}', not v$ver."; failed+=("$d"); continue
    fi
    echo "$d: $id v$ver is live on $host."
  fi

  f="$d/config/$config.json"
  if [ -n "$config" ] && [ ! -f "$f" ]; then
    echo "::warning::$d: config is '$config' but $f does not exist, so no settings were applied and no status checks ran."
  fi
  if [ -n "$config" ] && [ -f "$f" ]; then
    ok=false
    for ((i = 1; i <= retries; i++)); do
      apply_settings "$d" "$f" && { ok=true; break; }
      [ "$i" -lt "$retries" ] && { echo "A just-loaded backend may need a moment; retrying in 15 s ($i/$retries)."; sleep 15; }
    done
    [ "$ok" = true ] || { echo "::error::$d: settings from $f were not applied."; failed+=("$d"); continue; }
    if [ "$status_mode" != off ] && ! run_status "$d" "$f"; then
      if [ "$status_mode" = strict ]; then echo "::error::$d: a status check failed."; failed+=("$d"); continue; fi
      echo "::warning::$d: a status check failed."
    fi
  fi
  note=""; [ "$skip_load" = true ] && note=" (already live; settings and checks only)"
  echo "- \`$id\` v$ver → $host$note" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
done

if [ ${#failed[@]} -gt 0 ]; then echo "::error::Not deployed cleanly: ${failed[*]}"; exit 1; fi
echo "Deployed ${#dirs[@]} extension(s) to $host."
