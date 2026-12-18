#!/usr/bin/env bash
# Trades the job's GitHub OIDC token for a short-lived DuploCloud token through the platform's OIDC trust, and exports
# DUPLO_TOKEN (masked) and DUPLO_HOST to the rest of the job through GITHUB_ENV.
#
# The exchange route differs by platform build: newer ones serve /v3/auth/oidc/<trust>/token (the route the login
# action uses), older ones only /v1/aiservicedesk/oidc/<trust>/token. TOKEN_ROUTE=auto tries v3 and falls back to v1
# when v3 answers 404; v3 or v1 forces one. curl is used, not Node, so a platform behind a private CA works on any
# runner whose system trust store (or CURL_CA_BUNDLE) holds that CA.
#
# Env: DUPLO_HOST, OIDC_TRUST, TOKEN_ROUTE (auto|v3|v1), ACTIONS_ID_TOKEN_REQUEST_URL/_TOKEN (from id-token: write).
set -euo pipefail

host="${DUPLO_HOST:-}"; host="${host%/}"
trust="${OIDC_TRUST:-}"
route="${TOKEN_ROUTE:-auto}"
[ -n "$host" ]  || { echo "::error::Set host (the DuploCloud base URL), or DUPLO_HOST on the job."; exit 1; }
[ -n "$trust" ] || { echo "::error::Set oidc-trust, the name of the platform's OIDC trust for this repository."; exit 1; }
[[ "$host" == https://* ]] || { echo "::error::host must be an https:// URL, got $host."; exit 1; }
[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] \
  || { echo "::error::No GitHub OIDC token available. Give the job 'permissions: id-token: write'."; exit 1; }

id_token=$(curl -fsS -H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$host" | jq -r .value)
echo "::add-mask::$id_token"
body=$(jq -n --arg t "$id_token" \
  '{grant_type:"urn:ietf:params:oauth:grant-type:token-exchange",subject_token_type:"urn:ietf:params:oauth:token-type:jwt",subject_token:$t}')

resp=$(mktemp); trap 'rm -f "$resp"' EXIT
exchange() { # exchange <path> → prints the HTTP code, leaves the body in $resp
  curl -sS -m 60 -o "$resp" -w '%{http_code}' -X POST "$host$1" -H "Content-Type: application/json" -d "$body" || echo 000
}

case "$route" in
  v3)   paths=("/v3/auth/oidc/$trust/token") ;;
  v1)   paths=("/v1/aiservicedesk/oidc/$trust/token") ;;
  auto) paths=("/v3/auth/oidc/$trust/token" "/v1/aiservicedesk/oidc/$trust/token") ;;
  *)    echo "::error::token-route must be auto, v3 or v1, got $route."; exit 1 ;;
esac

code=000
for p in "${paths[@]}"; do
  code=$(exchange "$p")
  [ "$code" = 404 ] && [ "$route" = auto ] && { echo "$p answered 404, trying the next route."; continue; }
  break
done

token=$(jq -r '.access_token // empty' "$resp" 2>/dev/null || true)
if [ "$code" -ge 300 ] || [ -z "$token" ]; then
  echo "::error::The OIDC trust $trust on $host returned no token (HTTP $code): $(jq -r '.error_description // .error // .message // .' "$resp" 2>/dev/null | head -c 300)"
  exit 1
fi
echo "::add-mask::$token"
{
  echo "DUPLO_TOKEN=$token"
  echo "DUPLO_HOST=$host"
} >> "$GITHUB_ENV"
echo "Got a DuploCloud token from trust $trust on $host ($p)."
