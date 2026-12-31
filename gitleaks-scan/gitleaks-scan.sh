#!/usr/bin/env bash
# Scans the git checkout in the current directory. action.yml sets the environment it reads.
set -euo pipefail

# Bump the version and all four checksums together. 8.25.0 is the floor: older versions ignore the config's
# [[allowlists]] with no error.
gitleaks_version=8.30.1
gitleaks_config="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gitleaks.toml"

gitleaks_install() {
  local platform sum dir tarball
  case "$(uname -s) $(uname -m)" in
    "Linux x86_64")  platform=linux_x64    sum=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb ;;
    "Linux aarch64") platform=linux_arm64  sum=e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080 ;;
    "Darwin x86_64") platform=darwin_x64   sum=dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709 ;;
    "Darwin arm64")  platform=darwin_arm64 sum=b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5 ;;
    *) echo "::error::no pinned gitleaks for $(uname -s) $(uname -m)" >&2; return 1 ;;
  esac
  dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/gitleaks.XXXXXX")"
  tarball="$dir/gitleaks.tar.gz"
  # Each step returns on its own, since set -e is off inside $(gitleaks_install).
  curl -fsSL --retry 3 --retry-all-errors -o "$tarball" \
    "https://github.com/gitleaks/gitleaks/releases/download/v${gitleaks_version}/gitleaks_${gitleaks_version}_${platform}.tar.gz" || return 1
  if command -v sha256sum >/dev/null; then
    printf '%s  %s\n' "$sum" "$tarball" | sha256sum -c - >/dev/null || return 1
  else
    printf '%s  %s\n' "$sum" "$tarball" | shasum -a 256 -c - >/dev/null || return 1
  fi
  tar -xzf "$tarball" -C "$dir" gitleaks || return 1
  printf '%s\n' "$dir/gitleaks"
}

# Prints the git log options for the commits this event adds. Prints nothing for the whole history.
scan_range() {
  local base
  [ "${FULL_HISTORY:-false}" != true ] || return 0
  case "${EVENT_NAME:-}" in
    pull_request)
      echo "--no-merges --first-parent ${PR_BASE}..${PR_HEAD}"
      ;;
    push)
      if [ "$PUSH_BEFORE" = "$PUSH_AFTER" ] || [ "$PUSH_BEFORE" = 0000000000000000000000000000000000000000 ]; then
        echo "-1"
      elif git cat-file -e "${PUSH_BEFORE}^{commit}" 2>/dev/null; then
        echo "--no-merges --first-parent ${PUSH_BEFORE}..${PUSH_AFTER}"
      else
        # A force push can leave the old tip out of the checkout.
        base="$(git merge-base "origin/${DEFAULT_BRANCH}" "$PUSH_AFTER" 2>/dev/null || true)"
        if [ -n "$base" ] && [ "$base" != "$PUSH_AFTER" ]; then
          echo "--no-merges --first-parent ${base}..${PUSH_AFTER}"
        else
          echo "-1"
        fi
      fi
      ;;
    workflow_dispatch)
      # What this branch adds over the default branch, so one old finding does not fail every manual run.
      base="$(git merge-base "origin/${DEFAULT_BRANCH}" HEAD 2>/dev/null || true)"
      if [ -n "$base" ] && [ "$base" != "$(git rev-parse HEAD)" ]; then
        echo "--no-merges --first-parent ${base}..HEAD"
      else
        echo "-1"
      fi
      ;;
  esac
}

main() {
  local gitleaks range report status=0
  case "${FULL_HISTORY:-false}" in
    true|false) ;;
    *) echo "::error::full-history must be true or false, got: ${FULL_HISTORY}" >&2; exit 1 ;;
  esac
  if [ "$(git rev-parse --is-shallow-repository)" != false ]; then
    echo "::error::gitleaks-scan needs the full history, set fetch-depth: 0 on actions/checkout" >&2
    exit 1
  fi
  range="$(scan_range)"
  # gitleaks exits 0 when git cannot resolve the range, so an unresolved one has to stop here.
  # shellcheck disable=SC2086
  if [ -n "$range" ] && ! git log --format= $range -- >/dev/null; then
    echo "::error::cannot resolve the commits to scan: ${range}" >&2
    exit 1
  fi
  gitleaks="$(gitleaks_install)"
  report="$(dirname "$gitleaks")/report.json"
  echo "gitleaks ${gitleaks_version}, commits: ${range:-all}"
  # No --verbose. It redacts only the secret each finding is about, so a second secret on the line reaches the log.
  "$gitleaks" git --config "$gitleaks_config" --redact --no-banner --report-format json --report-path "$report" \
    ${range:+--log-opts="$range"} . || status=$?
  if [ -s "$report" ]; then
    jq -r '.[] | "::error::\(.RuleID) in \(.File) line \(.StartLine), commit \(.Commit)"' "$report"
  fi
  rm -f "$report"
  exit "$status"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main; fi
