#!/usr/bin/env bash
# Tests for the gitleaks-scan action. Needs git, jq, openssl and network access to download the pinned gitleaks.
# Usage: gitleaks-scan/tests/run.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scan="$here/../gitleaks-scan.sh"
config="$here/../gitleaks.toml"
cases_file="$here/cases.tsv"

# shellcheck source=SCRIPTDIR/../gitleaks-scan.sh
source "$scan"

# Ignore the caller's git config so a fixture commit does not try to sign.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export RUNNER_TEMP="$work"

failures=0
pass() { printf 'ok    %-34s %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %-34s %s\n' "$1" "$2"; failures=$((failures + 1)); }

commit() { git -C "$1" add -A; git -C "$1" -c user.email=fixture@local -c user.name=fixture commit -q --allow-empty -m "$2"; }
new_repo() { mkdir -p "$work/$1"; git -C "$work/$1" init -q -b main; echo "$work/$1"; }
bearer() { printf 'curl -H "Authorization: Bearer %s" https://api.example.com\n' "$1"; }

echo "config shape"
# With the regex anchored as ^YOUR_TOKEN$, a global allowlist and a scoped one give the same findings, so no scan can
# tell them apart. These checks keep a later loosening of that regex from reaching every rule.
allowlists="$(grep -c '^\[\[allowlists\]\]' "$config" || true)"
targets="$(grep -c '^targetRules' "$config" || true)"
if [ "$targets" -eq "$allowlists" ]; then pass "allowlists scoped" "$targets of $allowlists"
else fail "allowlists scoped" "$targets of $allowlists declare targetRules, an unscoped block reaches every rule"; fi

if grep -q '^stopwords' "$config"; then fail "no stopwords" "a stopword matches any secret that contains it"
else pass "no stopwords" "allowlists match on regexes"; fi

unanchored="$(grep '^regexes' "$config" | grep -o "'''[^']*'''" | sed "s/'''//g" | grep -vc '^\^.*\$$' || true)"
if [ "$unanchored" -eq 0 ]; then pass "regexes anchored" "every allowlist regex is ^...\$"
else fail "regexes anchored" "$unanchored allowlist regex(es) match a substring of the secret"; fi

if printf '8.25.0\n%s\n' "$gitleaks_version" | sort -V -C; then pass "version reads allowlists" "$gitleaks_version"
else fail "version reads allowlists" "$gitleaks_version ignores [[allowlists]], 8.25.0 or later is needed"; fi

echo
echo "scan behavior"
gitleaks="$(gitleaks_install)"
# Later installs copy this download instead of fetching it again. They still verify its checksum.
mkdir -p "$work/copy"
cat > "$work/copy/curl" <<EOF
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do [ "\$1" != -o ] || cp "$(dirname "$gitleaks")/gitleaks.tar.gz" "\$2"; shift; done
EOF
chmod +x "$work/copy/curl"
duplo_prefix="$(sed -n '/^keywords = \[/,/^\]/ s/^ *"\(.*\)",*$/\1/p' "$config" | head -1)"
[ -n "$duplo_prefix" ] || { echo "error: no duplocloud-api-key keyword in the config"; exit 1; }

fixtures="$(new_repo fixtures)"
names=() rules=() expects=()
while IFS=$'\t' read -r name rule expect token; do
  case "$name" in ''|'#'*) continue ;; esac
  token="${token//\{\{rand\}\}/$(openssl rand -hex 20)}"
  token="${token//\{\{duplo\}\}/${duplo_prefix}$(openssl rand -hex 12)}"
  bearer "$token" > "$fixtures/case-$name.txt"
  names+=("$name") rules+=("$rule") expects+=("$expect")
done < "$cases_file"
[ "${#names[@]}" -gt 0 ] || { echo "error: no cases in $cases_file"; exit 1; }
commit "$fixtures" fixtures

# --redact is left off so a failing case can print the value that matched. It is applied after the allowlists.
report="$work/report.json"
"$gitleaks" git --config "$config" --log-opts=-1 --report-format json --report-path "$report" --no-banner "$fixtures" \
  > "$work/log" 2>&1 || true
# A targetRules entry naming a rule that does not exist fails the config load and writes no report.
jq -e 'type == "array"' "$report" >/dev/null 2>&1 || { echo "error: gitleaks wrote no report"; cat "$work/log"; exit 1; }
for i in "${!names[@]}"; do
  actual="$(jq -r --arg f "case-${names[$i]}.txt" --arg r "${rules[$i]}" \
    'if any(.[]; .File == $f and .RuleID == $r) then "fires" else "clean" end' "$report")"
  if [ "$actual" = "${expects[$i]}" ]; then pass "${names[$i]}" "${rules[$i]} $actual"
  else fail "${names[$i]}" "${rules[$i]} expected ${expects[$i]}, got $actual"; fi
done

echo
echo "commit range"
# A secret in the second of four commits, removed in the third.
repo="$(new_repo range)"
commit "$repo" one;                                       c1="$(git -C "$repo" rev-parse HEAD)"
bearer "$(openssl rand -hex 20)" > "$repo/leak.sh"
commit "$repo" two;                                       c2="$(git -C "$repo" rev-parse HEAD)"
rm "$repo/leak.sh"; commit "$repo" three
echo four > "$repo/four.txt"
commit "$repo" four;                                      c4="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" update-ref refs/remotes/origin/main "$c1"
zero=0000000000000000000000000000000000000000
gone=1111111111111111111111111111111111111111

# expect_scan <name> <leak|clean> <VAR=value>...
expect_scan() {
  local name="$1" want="$2" got=clean; shift 2
  (cd "$repo" && env PATH="$work/copy:$PATH" DEFAULT_BRANCH=main "$@" "$scan") > "$work/log" 2>&1 || got=leak
  # A scan that broke is not a leak, and one that covered no commits is not clean.
  if [ "$got" = leak ] && ! grep -q 'leaks found' "$work/log"; then got=error; fi
  if [ "$got" = clean ] && ! grep -Eq '[1-9][0-9]* commits scanned' "$work/log"; then got=nothing-scanned; fi
  if [ "$got" = "$want" ]; then pass "$name" "$got"; else fail "$name" "expected $want, got $got"; cat "$work/log"; fi
}
expect_scan "pull request with the leak"    leak  EVENT_NAME=pull_request PR_BASE="$c1" PR_HEAD="$c4"
expect_scan "pull request after the leak"   clean EVENT_NAME=pull_request PR_BASE="$c2" PR_HEAD="$c4"
expect_scan "push with the leak"            leak  EVENT_NAME=push PUSH_BEFORE="$c1" PUSH_AFTER="$c4"
expect_scan "push after the leak"           clean EVENT_NAME=push PUSH_BEFORE="$c2" PUSH_AFTER="$c4"
expect_scan "new branch scans its tip"      clean EVENT_NAME=push PUSH_BEFORE="$zero" PUSH_AFTER="$c4"
expect_scan "force push scans from main"    leak  EVENT_NAME=push PUSH_BEFORE="$gone" PUSH_AFTER="$c4"
expect_scan "manual run scans from main"    leak  EVENT_NAME=workflow_dispatch
git -C "$repo" update-ref refs/remotes/origin/main "$c4"
expect_scan "force push to main scans its tip" clean EVENT_NAME=push PUSH_BEFORE="$gone" PUSH_AFTER="$c4"
expect_scan "full history on a new branch"  leak  EVENT_NAME=push PUSH_BEFORE="$zero" PUSH_AFTER="$c4" FULL_HISTORY=true

# expect_refused <name> <text in the error> <directory> <VAR=value>...
expect_refused() {
  local name="$1" text="$2" dir="$3"; shift 3
  if (cd "$dir" && env PATH="$work/copy:$PATH" "$@" "$scan") > "$work/log" 2>&1; then fail "$name" "passed"
  elif grep -q "$text" "$work/log"; then pass "$name" "refused"
  else fail "$name" "failed for another reason"; cat "$work/log"; fi
}
expect_refused "pull request base is gone" "cannot resolve" "$repo" EVENT_NAME=pull_request PR_BASE="$gone" PR_HEAD="$c4"
expect_refused "full-history is not a boolean" "must be true or false" "$repo" FULL_HISTORY=True
git clone -q --depth 1 "file://$repo" "$work/shallow"
expect_refused "shallow checkout" "fetch-depth: 0" "$work/shallow" EVENT_NAME=push PUSH_BEFORE="$zero" PUSH_AFTER="$c4"

echo
echo "log output"
repo="$(new_repo output)"
bearer_secret="$(openssl rand -hex 20)" user_secret="$(openssl rand -hex 12)"
printf 'curl -H "Authorization: Bearer %s" https://api.example.com -u admin:%s\n' "$bearer_secret" "$user_secret" > "$repo/two.sh"
commit "$repo" two-secrets
expect_scan "two secrets on one line" leak FULL_HISTORY=true
if grep -q -e "$bearer_secret" -e "$user_secret" "$work/log"; then fail "secrets stay out of the log" "a value was printed"
elif grep -q 'in two.sh line 1' "$work/log"; then pass "secrets stay out of the log" "file and line only"
else fail "secrets stay out of the log" "the finding has no location"; cat "$work/log"; fi

echo
echo "install"
mkdir -p "$work/stub"
cat > "$work/stub/curl" <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" != -o ] || echo tampered > "$2"; shift; done
EOF
printf '#!/usr/bin/env bash\ntouch "%s/extracted"\n' "$work" > "$work/stub/tar"
chmod +x "$work/stub/curl" "$work/stub/tar"
if (cd "$repo" && PATH="$work/stub:$PATH" FULL_HISTORY=true "$scan") > "$work/log" 2>&1; then
  fail "checksum mismatch" "the scan ran"
elif [ -e "$work/extracted" ]; then fail "checksum mismatch" "the tarball was extracted"
elif grep -qi 'checksum' "$work/log"; then pass "checksum mismatch" "refused before extracting"
else fail "checksum mismatch" "failed for another reason"; cat "$work/log"; fi

echo
[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all checks passed against gitleaks $gitleaks_version"
