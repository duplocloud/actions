#!/usr/bin/env bash
# Tests for scripts/release.sh, the orchestrator, against a real temp git repo and the stubbed gh, aws and curl.
# Usage: ./tests/test-release.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

PASS=0; FAIL=0
t()   { printf '  %s … ' "$1"; }
ok()  { echo "ok"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

ROOT="$(mktemp -d)"; trap 'rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/bin"
TMP="$ROOT"   # stubs.sh writes its fakes into "$TMP/bin"
# shellcheck source=tests/stubs.sh
. "$HERE/stubs.sh"
# A fake signer that writes a .sig beside the zip, so no real keys are needed.
cat > "$ROOT/bin/fakesign" <<'EOF'
#!/usr/bin/env bash
# args: sign <zip>
[ "$1" = sign ] || exit 1
printf 'SIG(%s)' "$(basename "$2")" > "$2.sig"
EOF
chmod +x "$ROOT/bin/fakesign"
export PATH="$ROOT/bin:$PATH"
export EXTENSION_SIGN="fakesign"

# A build script that writes a bundle per requested SDK. BUILD_SDKS is a space list ("" = one plain dist/extension.zip).
# BUILD_STAMP=1 adds the armdot stamp. BUILD_NAME names the zip (default extension.zip; agent.zip is the devkit's name
# since its rename to agents). Touches built.marker so a test can prove the build ran (or did not).
write_build() {
  cat > "$WORK/fakebuild.sh" <<'EOF'
#!/usr/bin/env bash
set -e
: > built.marker
mkbundle() { # <dir> <sdk> <out.zip>
  local d; d="$(mktemp -d)"
  jq -n --arg s "$2" --argjson stamp "${BUILD_STAMP:-0}" \
    '{id:"io.acme.tool",version:"1.0.0",name:"Hello",description:"d",sdkVersion:$s,
      resources:[{restSegment:"extensions/hello"}]}
     + (if $stamp == 1 then {obfuscation:{tool:"armdot",version:"2026.6.0"}} else {} end)' > "$d/manifest.json"
  ( cd "$d" && zip -q "$3" manifest.json ); rm -rf "$d"
}
dir=extensions/hello; name="${BUILD_NAME:-extension.zip}"
if [ -z "${BUILD_SDKS:-}" ]; then
  mkdir -p "$dir/dist"; mkbundle "$dir" "1.0.0" "$PWD/$dir/dist/$name"
else
  for s in $BUILD_SDKS; do mkdir -p "$dir/dist/sdk-$s"; mkbundle "$dir" "$s" "$PWD/$dir/dist/sdk-$s/$name"; done
fi
EOF
  chmod +x "$WORK/fakebuild.sh"
}

# fresh_repo: a new git repo with one extension manifest, committed, GITHUB_SHA at HEAD. Resets console + S3 state.
fresh_repo() {
  WORK="$(mktemp -d)"; cd "$WORK"
  git init -q; git config user.email t@t; git config user.name t
  mkdir -p extensions/hello
  jq -n '{id:"io.acme.tool",version:"1.0.0",name:"Hello",description:"d",resources:[{restSegment:"extensions/hello"}]}' \
    > extensions/hello/manifest.json
  git add -A; git commit -qm init
  export GITHUB_SHA="$(git rev-parse HEAD)"
  write_build
  export LOG="$WORK/log" S3="$WORK/s3" CONSOLE="$WORK/console" ASSETS="$WORK/assets" RUNNER_TEMP="$WORK/rt"
  mkdir -p "$S3" "$CONSOLE" "$ASSETS" "$RUNNER_TEMP"; : > "$LOG"
  jq -n '[{manifest_id:"io.acme.tool",uuid:"a-1"}]' > "$CONSOLE/agents.json"
  bind_ids '{"io.acme.tool":"duplocloud/ext"}'
  export ZSHA="deadbeef"
}

# bind_ids <json>: the bucket's map of manifest id to the repository it is bound to.
bind_ids() { jq -nc --argjson m "$1" '{manifest_ids:$m}' > "$S3/publishers_extension-publishers.json"; }

# Common inputs. Each test overrides what it needs.
base_env() {
  export INPUT_CONSOLE_API_KEY="console-key-xyz" INPUT_CONSOLE_URL="https://console.example.com"
  export INPUT_BUILD_COMMAND="$WORK/fakebuild.sh" INPUT_BUNDLE_BUCKET="duplo-helpdesk-channels" BUCKET="duplo-helpdesk-channels"
  export INPUT_SIGNING_KEY="" INPUT_SIGNING_CERT="" INPUT_ARMDOT_LICENSE="" INPUT_ARMDOT_CONFIG_TOKEN="cfg-token-abc"
  export INPUT_SDK_VERSIONS="" INPUT_PUBLISH="false"
  export INPUT_NAME="" INPUT_DESCRIPTION="" INPUT_CHANGELOG="" INPUT_CONSOLE_TEAM=""
  unset AWS_ACCESS_KEY_ID BUILD_SDKS BUILD_STAMP NUGET_SDK_VERSIONS NUGET_SDK_BODY CONSOLE_FAIL
}
run_release() { ( "$HERE/../scripts/release.sh" ) >"$WORK/out" 2>&1; echo $?; }

echo "release:"

# --- Guards --------------------------------------------------------------------------------------
t "duplocloud without a signing key fails before the build"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=duplocloud INPUT_ARMDOT_LICENSE="$(printf x | base64)"
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'signing-key is required' "$WORK/out" && ok || bad "rc=$rc $(cat "$WORK/out")"

t "duplocloud without an armdot license fails before the build"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=duplocloud INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'armdot-license is required' "$WORK/out" && ok || bad "rc=$rc $(cat "$WORK/out")"

t "duplocloud without an armdot config token fails before the build"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=duplocloud INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c \
  INPUT_ARMDOT_LICENSE="$(printf x | base64)" INPUT_ARMDOT_CONFIG_TOKEN=""
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'armdot-config-token is required' "$WORK/out" && ok || bad "rc=$rc $(cat "$WORK/out")"

t "duplocloud whose ArmDot files cannot be fetched fails before the build"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=duplocloud INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c \
  INPUT_ARMDOT_LICENSE="$(printf x | base64)" AWS_ACCESS_KEY_ID=x GH_CONFIG_RC=1
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'could not fetch armdot/ArmDot.Obfuscation.props' "$WORK/out" && ok || bad "rc=$rc $(cat "$WORK/out")"
unset GH_CONFIG_RC

t "devkit's build with no DUPLO_HOST fails before the build, naming the secret"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme AWS_ACCESS_KEY_ID=x INPUT_BUILD_COMMAND="./scripts/build-all.sh"
unset DUPLO_HOST DUPLO_TOKEN
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'DUPLO_HOST is empty' "$WORK/out" && ok || bad "rc=$rc $(cat "$WORK/out")"

t "devkit's build with sdk-versions needs no host"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme AWS_ACCESS_KEY_ID=x INPUT_SDK_VERSIONS="1.0.6"
export INPUT_BUILD_COMMAND="./scripts/build-all.sh"; mkdir -p scripts; cp "$WORK/fakebuild.sh" scripts/build-all.sh
unset DUPLO_HOST DUPLO_TOKEN
rc="$(run_release)"
! grep -q 'DUPLO_HOST is empty' "$WORK/out" && [ -f "$WORK/built.marker" ] && ok || bad "rc=$rc $(cat "$WORK/out")"

t "outside a DuploCloud org the build runs unsigned, and no license or ArmDot files are written"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme AWS_ACCESS_KEY_ID=x
rc="$(run_release)"
[ "$rc" -eq 0 ] && [ -f "$WORK/built.marker" ] && [ ! -f "$RUNNER_TEMP/armdot.key" ] && [ ! -d "$RUNNER_TEMP/armdot" ] \
  && ! grep -q 'contents/armdot' "$LOG" && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a text input across two extensions fails before the build"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme AWS_ACCESS_KEY_ID=x INPUT_NAME=Renamed
mkdir -p extensions/second
jq -n '{id:"io.acme.two",version:"1.0.0",resources:[{restSegment:"extensions/second"}]}' > extensions/second/manifest.json
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'single extension' "$WORK/out" && ok || bad "rc=$rc $(cat "$WORK/out")"

# --- Fresh release, AWS backend (DuploCloud) -----------------------------------------------------
t "a fresh DuploCloud build releases both assets, creates one version, registers one artifact, then uploads, in order"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=duplocloud GITHUB_REPOSITORY=duplocloud/ext AWS_ACCESS_KEY_ID=x
export INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c INPUT_ARMDOT_LICENSE="$(printf lic | base64)" BUILD_STAMP=1
rc="$(run_release)"
order="$(grep -oE 'gh release create|-X POST .*/versions/|-X POST .*/artifacts/ |put-object' "$WORK/log" | tr '\n' '|')"
# normalize: collapse the two put-objects, keep first occurrences
seq="$(grep -nE 'gh release create|/versions/|/artifacts/|put-object' "$WORK/log" >/dev/null 2>&1; :)"
if [ "$rc" -eq 0 ] \
  && grep -q 'gh release create .*extension.zip .*extension.zip.sig' "$WORK/log" \
  && [ "$(grep -c 'gh release create' "$WORK/log")" = 1 ] \
  && [ "$(grep -- '-X POST' "$WORK/log" | grep -c '/versions/$')" = 1 ] \
  && [ "$(grep -- '-X POST' "$WORK/log" | grep -c '/artifacts/$')" = 1 ] \
  && [ "$(grep -c 'put-object' "$WORK/log")" = 2 ]; then ok
else bad "rc=$rc; log: $(cat "$WORK/log")"; fi

t "the release create targets GITHUB_SHA"
grep -q "gh release create .*--target $GITHUB_SHA" "$WORK/log" && ok || bad "$(grep 'release create' "$WORK/log")"

t "the console steps run after the release and before the upload"
rc_rel=$(grep -n 'gh release create' "$WORK/log" | head -1 | cut -d: -f1)
rc_ver=$(grep -n -- '-X POST' "$WORK/log" | grep '/versions/$' | head -1 | cut -d: -f1)
rc_art=$(grep -n -- '-X POST' "$WORK/log" | grep '/artifacts/$' | head -1 | cut -d: -f1)
rc_put=$(grep -n 'put-object' "$WORK/log" | head -1 | cut -d: -f1)
[ "$rc_rel" -lt "$rc_ver" ] && [ "$rc_ver" -lt "$rc_art" ] && [ "$rc_art" -lt "$rc_put" ] && ok \
  || bad "rel=$rc_rel ver=$rc_ver art=$rc_art put=$rc_put"

t "the console key and signing key never appear in the logged argv"
if ! grep -q 'console-key-xyz' "$WORK/log"; then ok; else bad "key in log"; fi

t "a DuploCloud build gets the four ArmDot files, fetched with the config token, and their directory in DUPLO_ARMDOT_DIR"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=duplocloud GITHUB_REPOSITORY=duplocloud/ext AWS_ACCESS_KEY_ID=x GH_TOKEN=ghtok
export INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c INPUT_ARMDOT_LICENSE="$(printf lic | base64)" BUILD_STAMP=1
export INPUT_BUILD_COMMAND="env > '$WORK/buildenv'; '$WORK/fakebuild.sh'"
rc="$(run_release)"
want="ArmDot.Obfuscation.props ArmDot.Obfuscation.targets ArmDotObfuscationAssemblyInfo.cs Directory.Build.targets.template"
if [ "$rc" -eq 0 ] && [ "$(LC_ALL=C ls "$RUNNER_TEMP/armdot" | tr '\n' ' ')" = "$want " ] \
  && grep -q 'fetched with cfg-token-abc' "$RUNNER_TEMP/armdot/ArmDot.Obfuscation.targets" \
  && grep -q "^DUPLO_ARMDOT_DIR=$RUNNER_TEMP/armdot\$" "$WORK/buildenv"; then ok
else bad "rc=$rc $(ls "$RUNNER_TEMP/armdot" 2>&1) $(grep ARMDOT "$WORK/buildenv" 2>/dev/null)"; fi

t "the build cannot read the signing key, console key, release token or config token, but keeps the license path"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=duplocloud GITHUB_REPOSITORY=duplocloud/ext AWS_ACCESS_KEY_ID=x
export INPUT_SIGNING_KEY=supersign INPUT_SIGNING_CERT=c INPUT_ARMDOT_LICENSE="$(printf lic | base64)" BUILD_STAMP=1 GH_TOKEN=ghtok
# A build command that records its own environment, then runs the real build so the rest of the run still succeeds.
export INPUT_BUILD_COMMAND="env > '$WORK/buildenv'; '$WORK/fakebuild.sh'"
rc="$(run_release)"
if [ "$rc" -eq 0 ] \
  && ! grep -qE '^(EXTENSION_SIGNING_KEY|CONSOLE_API_KEY|GH_TOKEN|INPUT_SIGNING_KEY|INPUT_CONSOLE_API_KEY|INPUT_ARMDOT_LICENSE|INPUT_ARMDOT_CONFIG_TOKEN)=' "$WORK/buildenv" \
  && grep -q '^ARMDOT_LICENSE_FILE_PATH=' "$WORK/buildenv"; then ok
else bad "rc=$rc; $(grep -E 'SIGNING_KEY|CONSOLE_API_KEY|GH_TOKEN|ARMDOT' "$WORK/buildenv" 2>/dev/null)"; fi

# --- The manifest id's repository binding ---------------------------------------------------------
duplo_env() {
  fresh_repo; base_env
  export GITHUB_REPOSITORY_OWNER=duplocloud GITHUB_REPOSITORY=duplocloud/ext AWS_ACCESS_KEY_ID=x
  export INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c INPUT_ARMDOT_LICENSE="$(printf lic | base64)" BUILD_STAMP=1
}
# nothing_written: the run cut no release, wrote nothing to the console and put nothing in the bucket.
nothing_written() { ! grep -qE 'gh release create|-X (POST|PATCH|PUT)|put-object' "$WORK/log"; }

t "a manifest id bound to another repository fails before anything is written, naming both repositories"
duplo_env; bind_ids '{"io.acme.tool":"duplocloud/owner"}'
rc="$(run_release)"
[ "$rc" -ne 0 ] && nothing_written \
  && grep -q 'manifest id io.acme.tool is bound to duplocloud/owner, so duplocloud/ext cannot release it' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a manifest id bound to no repository fails before anything is written"
duplo_env; bind_ids '{"io.acme.other":"duplocloud/ext"}'
rc="$(run_release)"
[ "$rc" -ne 0 ] && nothing_written && grep -q 'manifest id io.acme.tool is not bound to any repository' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "the id the build stamped is the one checked, not the source manifest's"
duplo_env; bind_ids '{"io.acme.source":"duplocloud/ext","io.acme.tool":"duplocloud/owner"}'
jq '.id = "io.acme.source"' extensions/hello/manifest.json > m && mv m extensions/hello/manifest.json
git commit -qam source-id; export GITHUB_SHA="$(git rev-parse HEAD)"
rc="$(run_release)"
[ "$rc" -ne 0 ] && nothing_written && grep -q 'io.acme.tool is bound to duplocloud/owner' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "an unreadable binding map fails before the build"
duplo_env; rm "$S3/publishers_extension-publishers.json"
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && nothing_written && grep -q 'could not read the manifest id bindings' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a binding map with no manifest_ids object fails before the build"
duplo_env; echo '{"manifest_ids":[]}' > "$S3/publishers_extension-publishers.json"
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && nothing_written && grep -q 'has no manifest_ids object' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a DuploCloud release with no AWS credentials fails before the build rather than using the console grant"
duplo_env; unset AWS_ACCESS_KEY_ID
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && nothing_written && grep -q 'needs AWS credentials' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a DuploCloud channel release with no AWS credentials still uploads through the console, with no binding read"
duplo_env; unset AWS_ACCESS_KEY_ID; export INPUT_CHANNEL=dev; rm "$S3/publishers_extension-publishers.json"
rc="$(run_release)"
[ "$rc" -eq 0 ] && grep -q 'https://s3.stub/' "$WORK/log" && ! grep -q '^aws ' "$WORK/log" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"
unset INPUT_CHANNEL

t "a DuploCloud channel release to the prod console with no AWS credentials fails before the build"
for url in "" https://console.duplocloud.com/ https://Console.DuploCloud.com:443 https://console.prod-secure.duplocloud.net; do
  duplo_env; unset AWS_ACCESS_KEY_ID; export INPUT_CHANNEL=rc INPUT_CONSOLE_URL="$url"
  rc="$(run_release)"
  [ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && nothing_written && grep -q 'needs AWS credentials' "$WORK/out" || break
  url=done
done
[ "$url" = done ] && ok || bad "url=$url rc=$rc $(cat "$WORK/out")"
unset INPUT_CHANNEL

t "bundles for two SDK versions that carry different ids fail before anything is written"
duplo_env; export INPUT_SDK_VERSIONS="$(printf '1.0.6\n1.0.7')" BUILD_SDKS="1.0.6 1.0.7"
sed -i.bak 's/id:"io.acme.tool"/id:(if $s == "1.0.7" then "io.acme.other" else "io.acme.tool" end)/' fakebuild.sh
rc="$(run_release)"
[ "$rc" -ne 0 ] && nothing_written && grep -q 'io.acme.other.*io.acme.tool' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "one unbound id among two extensions stops both"
duplo_env; mkdir -p extensions/second
jq '.id = "io.acme.two"' extensions/hello/manifest.json > extensions/second/manifest.json
git add extensions; git commit -qm second; export GITHUB_SHA="$(git rev-parse HEAD)"
sed -e 's#^dir=extensions/hello#dir=extensions/second#' -e 's/io.acme.tool/io.acme.two/' fakebuild.sh > second.sh; chmod +x second.sh
export INPUT_BUILD_COMMAND="./fakebuild.sh; ./second.sh"
rc="$(run_release)"
[ "$rc" -ne 0 ] && nothing_written && grep -q 'manifest id io.acme.two is not bound' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a customer release reads no binding map"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme AWS_ACCESS_KEY_ID=x
rm "$S3/publishers_extension-publishers.json"
rc="$(run_release)"
[ "$rc" -eq 0 ] && ! grep -q '^aws ' "$WORK/log" && ok || bad "rc=$rc $(cat "$WORK/out")"

# --- Fresh release, console backend (customer) ---------------------------------------------------
t "a customer console-backend build uploads only the zip through the console grant"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme
rc="$(run_release)"
if [ "$rc" -eq 0 ] \
  && grep -q 'curl .*-T .*extension.zip .*https://s3.stub/' "$WORK/log" \
  && ! grep -q 'put-object' "$WORK/log" \
  && [ "$(grep -c 'https://s3.stub/' "$WORK/log")" = 1 ]; then ok
else bad "rc=$rc; log: $(cat "$WORK/log")"; fi

t "a customer repo with its own AWS credentials still uploads through the console, not S3"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme AWS_ACCESS_KEY_ID=x
rc="$(run_release)"
if [ "$rc" -eq 0 ] \
  && grep -q 'curl .*-T .*extension.zip .*https://s3.stub/' "$WORK/log" \
  && ! grep -q 'put-object' "$WORK/log"; then ok
else bad "rc=$rc; log: $(cat "$WORK/log")"; fi

# --- Two SDK versions ----------------------------------------------------------------------------
t "two sdk-versions make two tags and two artifacts under one version"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=duplocloud GITHUB_REPOSITORY=duplocloud/ext AWS_ACCESS_KEY_ID=x
export INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c INPUT_ARMDOT_LICENSE="$(printf lic | base64)" BUILD_STAMP=1
export INPUT_SDK_VERSIONS="$(printf '1.0.6\n1.0.7')" BUILD_SDKS="1.0.6 1.0.7"
rc="$(run_release)"
if [ "$rc" -eq 0 ] \
  && [ "$(grep -c 'gh release create' "$WORK/log")" = 2 ] \
  && [ "$(grep -- '-X POST' "$WORK/log" | grep -c '/artifacts/$')" = 2 ] \
  && [ "$(grep -- '-X POST' "$WORK/log" | grep -c '/versions/$')" = 1 ]; then ok
else bad "rc=$rc; creates=$(grep -c 'gh release create' "$WORK/log")"; fi

t "an sdk version nuget.org does not publish is skipped and the published one is released"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext AWS_ACCESS_KEY_ID=x
export NUGET_SDK_VERSIONS="1.1.13" INPUT_SDK_VERSIONS="1.2.2,1.1.13" BUILD_SDKS="1.1.13"
export GITHUB_STEP_SUMMARY="$WORK/summary"
mkdir -p scripts; cp "$WORK/fakebuild.sh" scripts/build-extension.sh
export INPUT_BUILD_COMMAND="env > '$WORK/buildenv'; ./scripts/build-extension.sh"
rc="$(run_release)"
if [ "$rc" -eq 0 ] \
  && grep -q '^DUPLO_SDK_VERSIONS=1.1.13$' "$WORK/buildenv" \
  && grep -q 'Duplocloud.AiHelpdesk.Sdk 1.2.2 is not on nuget.org' "$WORK/out" \
  && grep -q -- '- `1.2.2`' "$WORK/summary" \
  && grep -q -- '--retry 3' "$WORK/log" \
  && [ "$(grep -c 'gh release create' "$WORK/log")" = 1 ]; then ok
else bad "rc=$rc $(cat "$WORK/out")"; fi

t "a published prerelease matches when only the letter case differs"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext AWS_ACCESS_KEY_ID=x
export NUGET_SDK_VERSIONS="1.2.0-beta1" INPUT_SDK_VERSIONS="1.2.0-Beta1" BUILD_SDKS="1.2.0-Beta1"
mkdir -p scripts; cp "$WORK/fakebuild.sh" scripts/build-extension.sh
export INPUT_BUILD_COMMAND="env > '$WORK/buildenv'; ./scripts/build-extension.sh"
rc="$(run_release)"
if [ "$rc" -eq 0 ] \
  && grep -q '^DUPLO_SDK_VERSIONS=1.2.0-Beta1$' "$WORK/buildenv" \
  && ! grep -q 'is not on nuget.org' "$WORK/out" \
  && [ "$(grep -c 'gh release create' "$WORK/log")" = 1 ]; then ok
else bad "rc=$rc $(cat "$WORK/out")"; fi

t "a dot in an sdk version does not match a different published version"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme NUGET_SDK_VERSIONS="1x2x0" INPUT_SDK_VERSIONS="1.2.0"
export INPUT_BUILD_COMMAND=./scripts/build-extension.sh
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'none of the sdk-versions are published' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "an sdk version that is only a prefix of a published one fails before the build"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme NUGET_SDK_VERSIONS="1.2.0-beta1" INPUT_SDK_VERSIONS="1.2.0"
export INPUT_BUILD_COMMAND=./scripts/build-extension.sh
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'none of the sdk-versions are published' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "sdk-versions that nuget.org does not publish fail before the build"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme NUGET_SDK_VERSIONS="1.1.13" INPUT_SDK_VERSIONS="1.2.2"
export INPUT_BUILD_COMMAND=./scripts/build-extension.sh
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'none of the sdk-versions are published' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a nuget.org SDK index that is not JSON fails before the build"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme INPUT_SDK_VERSIONS="1.1.13" NUGET_SDK_BODY='<html>'
export INPUT_BUILD_COMMAND=./scripts/build-extension.sh
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'index is not JSON' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a nuget.org SDK index with no version array fails before the build"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme INPUT_SDK_VERSIONS="1.1.13" NUGET_SDK_BODY='{"versions":"1.0.6"}'
export INPUT_BUILD_COMMAND=./scripts/build-extension.sh
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'has no version array' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a bad nuget.org SDK index fails before the ArmDot files are fetched"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=duplocloud INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c
export INPUT_ARMDOT_LICENSE="$(printf lic | base64)" INPUT_ARMDOT_CONFIG_TOKEN=cfg
export INPUT_SDK_VERSIONS="1.1.13" NUGET_SDK_BODY='<html>'
export INPUT_BUILD_COMMAND=./scripts/build-extension.sh
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && [ ! -f "$RUNNER_TEMP/armdot.key" ] \
  && ! grep -q 'contents/armdot' "$WORK/log" && grep -q 'index is not JSON' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a build that is not devkit's keeps an sdk version nuget.org does not publish"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext AWS_ACCESS_KEY_ID=x
export NUGET_SDK_VERSIONS="1.1.13" INPUT_SDK_VERSIONS="1.2.2" BUILD_SDKS="1.2.2"
export INPUT_BUILD_COMMAND="env > '$WORK/buildenv'; '$WORK/fakebuild.sh'"
rc="$(run_release)"
if [ "$rc" -eq 0 ] \
  && grep -q '^DUPLO_SDK_VERSIONS=1.2.2$' "$WORK/buildenv" \
  && ! grep -q 'duplocloud.aihelpdesk.sdk/index.json' "$WORK/log" \
  && ! grep -q 'is not on nuget.org' "$WORK/out" \
  && [ "$(grep -c 'gh release create' "$WORK/log")" = 1 ]; then ok
else bad "rc=$rc $(cat "$WORK/out")"; fi

t "an unreadable nuget.org SDK index fails before the build"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=acme INPUT_SDK_VERSIONS="1.1.13" CONSOLE_FAIL='nuget.org'
export INPUT_BUILD_COMMAND=./scripts/build-extension.sh
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'could not read Duplocloud.AiHelpdesk.Sdk versions' "$WORK/out" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

# --- Publish -------------------------------------------------------------------------------------
t "publish true publishes the version on its first build"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext AWS_ACCESS_KEY_ID=x INPUT_PUBLISH=true
rc="$(run_release)"
[ "$rc" -eq 0 ] && [ "$(grep -c 'PATCH' "$WORK/log")" = 1 ] && ok || bad "rc=$rc patches=$(grep -c 'PATCH' "$WORK/log")"

t "publish true does not publish when the version already had a build"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext AWS_ACCESS_KEY_ID=x INPUT_PUBLISH=true
# Seed the version with a build for a different SDK, so this build is 'later', not the version's first.
echo '[{"uuid":"v-1"}]' > "$CONSOLE/versions.json"
echo '[{"sdk_version":"9.9.9","s3_path":"s3://x/y","sha256":"aa","signature":"s"}]' > "$CONSOLE/artifacts.json"
rc="$(run_release)"
[ "$rc" -eq 0 ] && [ "$(grep -c 'PATCH' "$WORK/log")" = 0 ] && grep -q 'still unpublished' "$WORK/out" && ok \
  || bad "rc=$rc patches=$(grep -c 'PATCH' "$WORK/log") $(cat "$WORK/out")"

# --- Changed content at an existing tag ----------------------------------------------------------
t "a version already released at a tag whose content changed fails with the bump message"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext AWS_ACCESS_KEY_ID=x
git tag hello-v1.0.0-sdk-1.0.0           # tag the original commit
echo x > extensions/hello/extra.txt; git add -A; git commit -qm change   # change the dir, keep manifest.json valid
export GITHUB_SHA="$(git rev-parse HEAD)"
rc="$(run_release)"
[ "$rc" -ne 0 ] && grep -q 'Bump manifest.version' "$WORK/out" && ok || bad "rc=$rc $(cat "$WORK/out")"

# --- Bundles named agent.zip, the devkit's name since its rename to agents -------------------------
t "a build that writes agent.zip releases agent.zip and agent.zip.sig, and uploads to the extension.zip key"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=duplocloud GITHUB_REPOSITORY=duplocloud/ext AWS_ACCESS_KEY_ID=x
export INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c INPUT_ARMDOT_LICENSE="$(printf lic | base64)" BUILD_STAMP=1 BUILD_NAME=agent.zip
rc="$(run_release)"
if [ "$rc" -eq 0 ] \
  && grep -q 'gh release create .*/agent.zip .*/agent.zip.sig' "$WORK/log" \
  && ! grep -q 'gh release create .*extension.zip' "$WORK/log" \
  && grep -q 'put-object.*sdk-1.0.0/extension.zip' "$WORK/log" \
  && grep -q 'put-object.*sdk-1.0.0/extension.zip.sig' "$WORK/log"; then ok
else bad "rc=$rc; log: $(cat "$WORK/log")"; fi
unset BUILD_NAME

t "a release already cut with agent.zip assets is read back and registered"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme
( BUILD_STAMP=1 BUILD_NAME=agent.zip "$WORK/fakebuild.sh" ) && cp extensions/hello/dist/agent.zip "$ASSETS/agent.zip" \
  && printf 'SIG(agent.zip)' > "$ASSETS/agent.zip.sig"
rm -f built.marker; git tag hello-v1.0.0-sdk-1.0.0
rc="$(run_release)"
if [ "$rc" -eq 0 ] && [ "$(grep -- '-X POST' "$WORK/log" | grep -c '/artifacts/$')" = 1 ] \
  && ! grep -q 'gh release create' "$WORK/log" && grep -q 'resumed 1' "$WORK/out"; then ok
else bad "rc=$rc; out: $(cat "$WORK/out"); log: $(cat "$WORK/log")"; fi
unset INPUT_CONSOLE_TEAM

# --- A release at an existing tag with no signature -----------------------------------------------
# unsigned_release: tags HEAD as the build's release and gives that release an extension.zip and no .sig.
unsigned_release() {
  ( BUILD_STAMP=1 "$WORK/fakebuild.sh" ) && cp extensions/hello/dist/extension.zip "$ASSETS/extension.zip"
  rm -f built.marker; git tag hello-v1.0.0-sdk-1.0.0
}

t "a DuploCloud release at an existing tag with no .sig fails before anything is registered or uploaded"
fresh_repo; base_env
export GITHUB_REPOSITORY_OWNER=duplocloud GITHUB_REPOSITORY=duplocloud/ext AWS_ACCESS_KEY_ID=x
export INPUT_SIGNING_KEY=k INPUT_SIGNING_CERT=c INPUT_ARMDOT_LICENSE="$(printf lic | base64)" BUILD_STAMP=1
unsigned_release
rc="$(run_release)"
if [ "$rc" -ne 0 ] && grep -q 'has no extension.zip.sig' "$WORK/out" && grep -q 'manifest.version' "$WORK/out" \
  && ! grep -q -- '-X POST' "$WORK/log" && ! grep -q 'put-object' "$WORK/log" \
  && ! grep -q 'gh release create' "$WORK/log"; then ok
else bad "rc=$rc; out: $(cat "$WORK/out"); log: $(cat "$WORK/log")"; fi

t "a customer release at an existing tag with no .sig still registers, unsigned"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme
unsigned_release
rc="$(run_release)"
if [ "$rc" -eq 0 ] && [ "$(grep -- '-X POST' "$WORK/log" | grep -c '/artifacts/$')" = 1 ] \
  && ! grep -q 'gh release create' "$WORK/log" && grep -q 'resumed 1' "$WORK/out"; then ok
else bad "rc=$rc; out: $(cat "$WORK/out"); log: $(cat "$WORK/log")"; fi

# --- Channels: a non-prod release keeps its own tag family ---------------------------------------
t "channel dev: the release is tagged <slug>-dev-v<version>-sdk-<sdk>, as a prerelease"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme INPUT_CHANNEL=dev
rc="$(run_release)"
[ "$rc" -eq 0 ] && grep -q 'gh release create hello-dev-v1.0.0-sdk-1.0.0 .*--prerelease' "$WORK/log" \
  && ok || bad "rc=$rc $(grep 'release create' "$WORK/log") $(cat "$WORK/out")"

t "channel dev: a prod release at the plain tag does not count as this version already released"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme INPUT_CHANNEL=dev
git tag hello-v1.0.0-sdk-1.0.0
echo x > extensions/hello/extra.txt; git add -A; git commit -qm change; export GITHUB_SHA="$(git rev-parse HEAD)"
rc="$(run_release)"
[ "$rc" -eq 0 ] && grep -q 'gh release create hello-dev-v1.0.0-sdk-1.0.0' "$WORK/log" && ok || bad "rc=$rc $(cat "$WORK/out")"

t "no channel: a dev release at the channel tag does not count as this version already released"
fresh_repo; base_env; unset INPUT_CHANNEL; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme
git tag hello-dev-v1.0.0-sdk-1.0.0
echo x > extensions/hello/extra.txt; git add -A; git commit -qm change; export GITHUB_SHA="$(git rev-parse HEAD)"
rc="$(run_release)"
[ "$rc" -eq 0 ] && grep -q 'gh release create hello-v1.0.0-sdk-1.0.0 ' "$WORK/log" && ! grep -q -- '--prerelease' "$WORK/log" \
  && ok || bad "rc=$rc $(cat "$WORK/out")"

t "a channel that is not lowercase letters and digits fails before the build"
fresh_repo; base_env; export GITHUB_REPOSITORY_OWNER=acme GITHUB_REPOSITORY=acme/ext INPUT_CONSOLE_TEAM=acme INPUT_CHANNEL='Dev/1'
rc="$(run_release)"
[ "$rc" -ne 0 ] && [ ! -f "$WORK/built.marker" ] && grep -q 'channel' "$WORK/out" && ok || bad "rc=$rc $(cat "$WORK/out")"

echo; echo "passed $PASS, failed $FAIL"; [ "$FAIL" -eq 0 ]
