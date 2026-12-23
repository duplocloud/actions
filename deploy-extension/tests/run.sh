#!/usr/bin/env bash
# Tests for deploy-extension and extension-targets against a fake platform (a curl stub on PATH) and a scratch git
# repository. Usage: deploy-extension/tests/run.sh
# shellcheck disable=SC2034  # rc is read inside the strings check() evals
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SCRIPTS="$HERE/../scripts"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/platform"; export PATH="$TMP/bin:$PATH" PLATFORM="$TMP/platform" LOG="$TMP/log"

# The fake platform. State lives in $PLATFORM: sdk (host SDK version), loaded.json (the admin/extensions list),
# settings.json, V3 (the code the v3 token route answers), STATUS_CODE (what the status path answers), DOWN (one
# "METHOD /path" per line that never connects: curl writes 000 and exits 28, as on a timeout). A load keeps the older
# entries of that id, marked isCurrent:false and listed first, as the platform does.
cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""; fmt=""; method=GET; url=""; fail=false; data=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;; -w) fmt=$2; shift ;; -X) method=$2; shift ;; -m|-H) shift ;;
    -d|--data-binary) data=$2; shift ;; -f*|-sSf|-fsS) fail=true ;; -*) [[ "$1" == *f* && "$1" != --* ]] && fail=true ;;
    *) url=$1 ;;
  esac; shift
done
echo "$method $url" >> "$LOG"
p=/${url#https://*/}; code=200; body='{}'
if grep -qxF "$method $p" "$PLATFORM/DOWN" 2>/dev/null; then
  [ -n "$out" ] && : > "$out"; [ -n "$fmt" ] && printf '000'; exit 28
fi
case "$method $p" in
  "GET /token-request"*)                        body='{"value":"gh-oidc-jwt"}' ;;
  "POST /v3/auth/oidc/"*)                       code=$(cat "$PLATFORM/V3"); body='{"access_token":"v3-token"}'
                                                [ "$code" = 404 ] && body='{}' ;;
  "POST /v1/aiservicedesk/oidc/"*)              body='{"access_token":"v1-token"}' ;;
  "GET /v1/aiservicedesk/extensions/sdk-version") body="{\"version\":\"$(cat "$PLATFORM/sdk")\"}" ;;
  "GET /v1/aiservicedesk/admin/extensions")     body=$(cat "$PLATFORM/loaded.json") ;;
  "POST /v1/aiservicedesk/admin/extensions/load-bundle")
    m=$(unzip -p "${data#@}" manifest.json)
    jq --argjson m "$m" 'map(if .extensionId == $m.id then .isCurrent = false else . end) + [{extensionId:$m.id, version:$m.version, isCurrent:true}]' \
      "$PLATFORM/loaded.json" > "$PLATFORM/l" && mv "$PLATFORM/l" "$PLATFORM/loaded.json" ;;
  "GET /settings")                              body=$(cat "$PLATFORM/settings.json") ;;
  "PUT /settings")                              printf '%s' "$data" > "$PLATFORM/settings.json"; echo put >> "$PLATFORM/puts" ;;
  "GET /health")                                code=$(cat "$PLATFORM/STATUS_CODE"); body='{"ok":true}' ;;
  "GET /repos/o/r/deployments?"*)               body="[{\"id\":7,\"sha\":\"$DEPLOY_SHA\"}]" ;;
  "GET /repos/o/r/deployments/7/statuses"*)     body='[{"state":"success"}]' ;;
  *)                                            code=404 ;;
esac
if [ -n "$out" ]; then printf '%s' "$body" > "$out"; else printf '%s' "$body"; fi
[ -n "$fmt" ] && printf '%s' "$code"
[ "$fail" = true ] && [ "$code" -ge 400 ] && exit 22
exit 0
EOF
chmod +x "$TMP/bin/curl"

fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

reset_platform() {
  echo 1.1.13 > "$PLATFORM/sdk"; echo 200 > "$PLATFORM/V3"; echo 200 > "$PLATFORM/STATUS_CODE"
  echo '[{"extensionId":"com.example.one","version":"0.1.0","isCurrent":true}]' > "$PLATFORM/loaded.json"
  echo '{"a":1,"clusters":[{"key":"x","v":1}]}' > "$PLATFORM/settings.json"; rm -f "$PLATFORM/puts" "$PLATFORM/DOWN"; : > "$LOG"
}

# A repository with one extension built per SDK version (1.1.12 and 1.1.13) and one config.
REPO="$TMP/repo"; mkdir -p "$REPO"; cd "$REPO" || exit 1
git init -q -b develop; git config user.email t@t; git config user.name t
mkbundle() { # mkbundle <dir> <version> <sdk> <zip>
  local w; w=$(mktemp -d); mkdir -p "$(dirname "$4")"
  jq -n --arg v "$2" --arg s "$3" '{id:"com.example.one", version:$v, sdkVersion:$s}' > "$w/manifest.json"
  (cd "$w" && zip -q "$OLDPWD/$4" manifest.json); rm -rf "$w"
}
mkdir -p extensions/one/config extensions/two
echo '{"id":"com.example.one","version":"0.2.0"}' > extensions/one/manifest.json
echo '{"id":"com.example.two","version":"0.1.0"}' > extensions/two/manifest.json
cat > extensions/one/config/stg.json <<'J'
{ "endpoint": "/settings", "settings": { "b": 2, "clusters": [ { "key": "x", "v": 2 } ] },
  "status": [ { "name": "health", "path": "/health", "summary": ".ok" } ], "workspace": "storage" }
J
git add -A; git commit -qm one; C1=$(git rev-parse HEAD)
mkbundle extensions/one 0.2.0 1.1.12 extensions/one/dist/sdk-1.1.12/extension.zip
mkbundle extensions/one 0.2.0 1.1.13 extensions/one/dist/sdk-1.1.13/extension.zip

export DUPLO_HOST=https://portal.test DUPLO_TOKEN=t GITHUB_STEP_SUMMARY=/dev/null SETTINGS_RETRIES=1

# --- token.sh
reset_platform
export ACTIONS_ID_TOKEN_REQUEST_URL="https://gh.test/token-request?x=1" ACTIONS_ID_TOKEN_REQUEST_TOKEN=r OIDC_TRUST=ci
GITHUB_ENV="$TMP/env1" "$SCRIPTS/token.sh" >/dev/null
check "token: v3 route used when served" 'grep -q "^DUPLO_TOKEN=v3-token$" "$TMP/env1"'
echo 404 > "$PLATFORM/V3"; GITHUB_ENV="$TMP/env2" "$SCRIPTS/token.sh" >/dev/null
check "token: auto falls back to v1 on 404" 'grep -q "^DUPLO_TOKEN=v1-token$" "$TMP/env2"'
check "token: forced v3 fails on 404" '! TOKEN_ROUTE=v3 GITHUB_ENV="$TMP/env3" "$SCRIPTS/token.sh" >/dev/null 2>&1'
check "token: refuses http://" '! DUPLO_HOST=http://portal.test GITHUB_ENV=/dev/null "$SCRIPTS/token.sh" >/dev/null 2>&1'

# --- deploy.sh
reset_platform
CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: succeeds" '[ $rc = 0 ]'
check "deploy: loads the bundle built for the host SDK" 'grep -q "sdk-1.1.13/extension.zip" "$TMP/out"'
check "deploy: platform lists the new version" '[ "$(jq -r "map(select(.isCurrent))[0].version" "$PLATFORM/loaded.json")" = 0.2.0 ]'
check "deploy: settings merged by key" '[ "$(jq -c . "$PLATFORM/settings.json")" = "{\"a\":1,\"clusters\":[{\"key\":\"x\",\"v\":2}],\"b\":2}" ]'

CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: same version fails without force" '[ $rc != 0 ] && grep -q "Bump manifest.version" "$TMP/out"'
check "deploy: same version does not POST" '! grep -q "load-bundle" <(tail -n 3 "$LOG")'
REQUIRE_VERSION_BUMP=false CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: force reloads the same version" '[ $rc = 0 ]'
check "deploy: unchanged settings are not PUT again" '[ "$(wc -l < "$PLATFORM/puts")" -eq 1 ]'
# Only config/ changed and v0.2.0 is already live: settings and checks run, nothing is reloaded, nothing fails.
: > "$LOG"; echo '{"a":1}' > "$PLATFORM/settings.json"
CONFIG_ONLY="extensions/one" CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: config-only change to a live version skips the load" '[ $rc = 0 ] && grep -q "only config/ changed" "$TMP/out" && ! grep -q load-bundle "$LOG"'
check "deploy: config-only change still applies settings" '[ "$(jq -r .b "$PLATFORM/settings.json")" = 2 ]'
reset_platform
CONFIG_ONLY="extensions/one" CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: config-only still loads a version the host does not run" '[ $rc = 0 ] && grep -q "load-bundle" "$LOG" && grep -q "v0.2.0 is live" "$TMP/out"'

reset_platform; echo 500 > "$PLATFORM/STATUS_CODE"
CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: strict status failure fails the job" '[ $rc != 0 ]'
reset_platform; echo 500 > "$PLATFORM/STATUS_CODE"
STATUS=warn CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: warn status passes" '[ $rc = 0 ]'

reset_platform; echo 1.1.14 > "$PLATFORM/sdk"
EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: no bundle for the host SDK fails" '[ $rc != 0 ] && grep -q "no bundle for the host" "$TMP/out"'

reset_platform
"$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: empty list deploys only built extensions" '[ $rc = 0 ] && ! grep -q "extensions/two" "$TMP/out"'

# --- review fixes: a request that never connects is a failure, never a success
reset_platform; echo "GET /health" > "$PLATFORM/DOWN"
CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: unreachable status check fails strict" '[ $rc != 0 ] && grep -q "a status check failed" "$TMP/out"'
reset_platform; echo "PUT /settings" > "$PLATFORM/DOWN"
CONFIG=stg EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: unreachable settings PUT fails" '[ $rc != 0 ] && grep -q "were not applied" "$TMP/out" && ! grep -q "applied settings from" "$TMP/out"'
reset_platform; echo "POST /v1/aiservicedesk/admin/extensions/load-bundle" > "$PLATFORM/DOWN"
EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: unreachable load-bundle fails" '[ $rc != 0 ] && grep -q "load-bundle answered" "$TMP/out"'
reset_platform; echo "POST /v1/aiservicedesk/oidc/ci/token" > "$PLATFORM/DOWN"; echo 404 > "$PLATFORM/V3"
check "token: unreachable exchange fails" '! GITHUB_ENV="$TMP/env4" "$SCRIPTS/token.sh" >/dev/null 2>&1'

# --- review fixes: isCurrent:false entries are history, not what runs
reset_platform
echo '[{"extensionId":"com.example.one","version":"0.2.0","isCurrent":false},{"extensionId":"com.example.one","version":"0.1.0","isCurrent":true}]' > "$PLATFORM/loaded.json"
EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: an older non-current entry does not block a rollback" '[ $rc = 0 ]'
check "deploy: confirm reads the current entry, not the first" 'grep -q "v0.2.0 is live" "$TMP/out"'

# --- review fixes: a config named but missing is a warning
reset_platform
CONFIG=stage EXTENSIONS=extensions/one "$SCRIPTS/deploy.sh" > "$TMP/out" 2>&1; rc=$?
check "deploy: missing config file warns" '[ $rc = 0 ] && grep -q "config is .stage. but extensions/one/config/stage.json does not exist" "$TMP/out"'

# --- targets.sh
echo '{"id":"com.example.two","version":"0.1.1"}' > extensions/two/manifest.json
git add extensions/two; git commit -qm two; C2=$(git rev-parse HEAD)
BASE=$C1 HEAD=$C2 GITHUB_OUTPUT="$TMP/t1" "$SCRIPTS/targets.sh" >/dev/null
check "targets: only the changed extension" 'grep -qx "extensions=extensions/two" "$TMP/t1"'
BASE=0000000000000000000000000000000000000000 HEAD=$C2 CONFIG=stg GITHUB_OUTPUT="$TMP/t2" "$SCRIPTS/targets.sh" > "$TMP/out" 2>&1
check "targets: zero base lists all; matrix keeps owned ones" 'grep -q "^matrix=\[{\"dir\":\"extensions/one\",\"name\":\"one\",\"workspace\":\"storage\"}\]$" "$TMP/t2"'
check "targets: unowned extension warned" 'grep -q "names no \"workspace\"" "$TMP/out"'
check "targets: all mode skips a missing single-extension dir" '! grep -q "extension/config" "$TMP/out" && ! grep -Eq "^extensions=.*(^| )extension( |$)" "$TMP/t2"'
BASE=$C2 HEAD=$C2 GITHUB_OUTPUT="$TMP/t0" "$SCRIPTS/targets.sh" >/dev/null
check "targets: any=false when nothing changed" 'grep -qx "any=false" "$TMP/t0"'
git checkout -q -b cfg; echo '{"workspace":"storage","b":3}' > extensions/one/config/stg.json; git commit -qam cfg
BASE=$C2 HEAD=HEAD GITHUB_OUTPUT="$TMP/t6" "$SCRIPTS/targets.sh" >/dev/null
check "targets: a config/-only change is listed and marked config-only" 'grep -qx "extensions=extensions/one" "$TMP/t6" && grep -qx "config-only=extensions/one" "$TMP/t6"'
check "targets: a code change is not config-only" 'grep -qx "config-only=" "$TMP/t1"'
git checkout -q develop

# --- promotion-gate.sh: develop ran C2; main gets a squash with the same files, then a direct edit.
# The Deployments API is served by the curl stub (no gh CLI on PATH, as on many self-hosted runners): one
# successful deployment, id 7, at $DEPLOY_SHA.
export GITHUB_API_URL=https://api.gh.test GH_TOKEN=gh-token DEPLOY_SHA=$C2
printf '#!/bin/sh\necho "$@" >> "%s"\nexit 127\n' "$TMP/gh-called" > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"   # must never run
git checkout -q --orphan main; git commit -qm squash
export GITHUB_REPOSITORY=o/r PROMOTED_FROM=stg
git checkout -q develop
DEPLOYED_TO=stg HEAD=$C2 GITHUB_OUTPUT="$TMP/t3" "$SCRIPTS/targets.sh" >/dev/null
check "targets: deployed-to diffs from the last successful deployment" 'grep -qx "extensions=" "$TMP/t3"'
DEPLOY_SHA=$C1 DEPLOYED_TO=stg HEAD=$C2 GITHUB_OUTPUT="$TMP/t4" "$SCRIPTS/targets.sh" >/dev/null
check "targets: an extension stays listed until a deploy including it succeeds" 'grep -qx "extensions=extensions/two" "$TMP/t4"'
check "targets: deployed-to calls the API with curl, never the gh CLI" '[ ! -e "$TMP/gh-called" ] && grep -q "GET https://api.gh.test/repos/o/r/deployments?environment=stg" "$LOG"'
GH_TOKEN="" DEPLOYED_TO=stg HEAD=$C2 GITHUB_OUTPUT="$TMP/t5" "$SCRIPTS/targets.sh" > "$TMP/out" 2>&1; rc=$?
check "targets: deployed-to without GH_TOKEN fails with a clear message" '[ "$rc" != 0 ] && grep -q "GH_TOKEN is not set" "$TMP/out"'
git checkout -q main
check "gate: identical files pass after a squash" 'EXTENSIONS="extensions/one extensions/two" "$SCRIPTS/promotion-gate.sh" >/dev/null'
echo change >> extensions/two/manifest.json; git commit -qam direct
check "gate: files that never ran on stg are refused" '! EXTENSIONS="extensions/two" "$SCRIPTS/promotion-gate.sh" >/dev/null 2>&1'

check "gate: never calls the gh CLI" '[ ! -e "$TMP/gh-called" ]'
echo; [ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
exit "$fails"
