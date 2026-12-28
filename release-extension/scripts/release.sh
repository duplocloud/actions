#!/usr/bin/env bash
# Take every built extension in this repository through signing, GitHub release, console registration, upload and
# optional publishing. The repository's own build runs first, from here, and this script owns everything after it.
#
# Reads its configuration from INPUT_* in the environment, as the composite action passes them, plus GITHUB_* and
# RUNNER_TEMP. See release-extension/README.md for the inputs and the two credential shapes.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/lib/bundles.sh
. "$HERE/lib/bundles.sh"
# shellcheck source=scripts/lib/console.sh
. "$HERE/lib/console.sh"
# shellcheck source=scripts/lib/upload.sh
. "$HERE/lib/upload.sh"
# shellcheck source=scripts/lib/publishers.sh
. "$HERE/lib/publishers.sh"

# Inputs mapped onto the names the libraries and the signer read.
export CONSOLE_API_KEY="${INPUT_CONSOLE_API_KEY:-}"
export CONSOLE_URL="${INPUT_CONSOLE_URL:-https://console.duplocloud.com}"
export CONSOLE_TEAM="${INPUT_CONSOLE_TEAM:-}"
export EXTENSION_SIGNING_KEY="${INPUT_SIGNING_KEY:-}"
export EXTENSION_SIGNING_CERT="${INPUT_SIGNING_CERT:-}"
bundle_bucket="${INPUT_BUNDLE_BUCKET:-duplo-helpdesk-channels}"
build_command="${INPUT_BUILD_COMMAND:-./scripts/build-all.sh}"
publish="${INPUT_PUBLISH:-false}"
sdk_versions="${INPUT_SDK_VERSIONS:-}"
# A channel names a non-prod release. Its tags carry the channel between the slug and the version, so a dev build of a
# version never sits on the tag the main release of that version will take, and a resumed run only ever reads back a
# release from its own channel. Lowercase letters and digits only, since the tag has no other separator to lean on.
channel="${INPUT_CHANNEL:-}"
if [ -n "$channel" ] && ! [[ "$channel" =~ ^[a-z0-9]+$ ]]; then
  echo "::error::channel must be lowercase letters and digits, got '$channel'."; exit 1
fi
sign_cmd="${EXTENSION_SIGN:-python3 "$HERE/extension-sign.py"}"
sha="${GITHUB_SHA:-$(git rev-parse HEAD)}"

duplo_org() { case "${GITHUB_REPOSITORY_OWNER:-}" in duplocloud|duplocloud-internal) return 0 ;; *) return 1 ;; esac; }

# The ArmDot build files live in the private shared repository, not in the public devkit, so a licensed build fetches
# them here first and devkit's build reads them from DUPLO_ARMDOT_DIR. A workflow's own token cannot read that
# repository, hence armdot-config-token.
armdot_config_repo="duplocloud-internal/.github"
armdot_config_files=(ArmDot.Obfuscation.props ArmDot.Obfuscation.targets ArmDotObfuscationAssemblyInfo.cs Directory.Build.targets.template)

# --- Guards, before the build (D3, D13). A failure here means nothing is built, signed or released. ---------------
[ -n "$CONSOLE_API_KEY" ] || { echo "::error::console-api-key is required."; exit 1; }
signing=0
if duplo_org; then
  [ -n "$EXTENSION_SIGNING_KEY" ]  || { echo "::error::signing-key is required in $GITHUB_REPOSITORY_OWNER. DuploCloud releases are always signed."; exit 1; }
  [ -n "$EXTENSION_SIGNING_CERT" ] || { echo "::error::signing-cert is required in $GITHUB_REPOSITORY_OWNER. DuploCloud releases are always signed."; exit 1; }
  [ -n "${INPUT_ARMDOT_LICENSE:-}" ] || { echo "::error::armdot-license is required in $GITHUB_REPOSITORY_OWNER. DuploCloud builds are always obfuscated."; exit 1; }
  [ -n "${INPUT_ARMDOT_CONFIG_TOKEN:-}" ] || { echo "::error::armdot-config-token is required in $GITHUB_REPOSITORY_OWNER. The ArmDot build files are read from $armdot_config_repo."; exit 1; }
  signing=1
elif [ -n "$EXTENSION_SIGNING_KEY" ] && [ -n "$EXTENSION_SIGNING_CERT" ]; then
  signing=1
fi

mapfile -t dirs < <(extension_dirs)
[ "${#dirs[@]}" -gt 0 ] || { echo "::error::no extension found under extensions/*/, extension/*/ or extension/."; exit 1; }
check_text_inputs "${#dirs[@]}" || exit 1

# --- The build's host. Devkit's build takes the SDK from DUPLO_HOST with DUPLO_TOKEN, and with neither set it falls
# back to a local target that does not exist on a runner. Named here so the failure says which secret is missing
# rather than which port refused the connection. A run that sets sdk-versions, or a build-command that is not
# devkit's, is left to its own checks.
devkit_build=0
case "$build_command" in
  *build-all.sh*|*build-extension.sh*)
    devkit_build=1
    if [ -z "$sdk_versions" ]; then
      for v in DUPLO_HOST DUPLO_TOKEN; do
        [ -n "${!v:-}" ] && continue
        echo "::error::$v is empty. Devkit's build takes the SDK from that host, so set both DUPLO_HOST and DUPLO_TOKEN" \
          "in the job env."
        exit 1
      done
    fi ;;
esac

# Feed mode restores each listed SDK from nuget.org. A version that is not published cannot build, and the
# missing zip then fails the release. Drop those versions and build the ones the feed has. No version left fails
# the run. An empty input stays host mode and does not ask the feed. Only devkit's build does this. Another
# build-command keeps the list it was given.
if [ "$devkit_build" = 1 ] && [ -n "$sdk_versions" ]; then
  sdk_index="$(curl -fsSL --retry 3 --retry-all-errors -m 30 \
    'https://api.nuget.org/v3-flatcontainer/duplocloud.aihelpdesk.sdk/index.json')" \
    || { echo "::error::could not read Duplocloud.AiHelpdesk.Sdk versions from nuget.org."; exit 1; }
  printf '%s' "$sdk_index" | jq -e . >/dev/null \
    || { echo "::error::nuget.org's Duplocloud.AiHelpdesk.Sdk index is not JSON."; exit 1; }
  printf '%s' "$sdk_index" | jq -e '(.versions | type) == "array"' >/dev/null \
    || { echo "::error::nuget.org's Duplocloud.AiHelpdesk.Sdk index has no version array."; exit 1; }
  sdk_published="$(printf '%s' "$sdk_index" | jq -r '.versions[]')"
  [ -n "$sdk_published" ] || { echo "::error::nuget.org returned no Duplocloud.AiHelpdesk.Sdk version list."; exit 1; }
  sdk_kept=()
  sdk_skipped=()
  while IFS= read -r sdk_one; do
    [ -n "$sdk_one" ] || continue
    # The flat-container index lowercases each version, and a dot in a version is not a wildcard.
    if grep -Fxqi -- "$sdk_one" <<<"$sdk_published"; then
      sdk_kept+=("$sdk_one")
    else
      sdk_skipped+=("$sdk_one")
      echo "::warning::Duplocloud.AiHelpdesk.Sdk $sdk_one is not on nuget.org, so this run does not build it."
    fi
  done < <(printf '%s\n' "$sdk_versions" | tr -d '\r' | tr ',' '\n' | tr ' ' '\n')
  if [ "${#sdk_kept[@]}" -eq 0 ]; then
    echo "::error::none of the sdk-versions are published Duplocloud.AiHelpdesk.Sdk packages on nuget.org."
    exit 1
  fi
  # A green run's warning is easy to miss.
  if [ "${#sdk_skipped[@]}" -gt 0 ] && [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      echo "### SDK versions nuget.org does not publish"
      printf -- '- `%s`\n' "${sdk_skipped[@]}"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
  sdk_versions="$(printf '%s\n' "${sdk_kept[@]}")"
fi

# --- The manifest id bindings. The publisher role writes only under the ids bound to this repository. The console's
# upload grant is not held to them, so a DuploCloud release must use the role. The exception is a channel release to a
# non-prod console, whose branch the role does not trust and whose grant writes to the non-prod bucket.
publishers=""
if [ "$(upload_backend)" = aws ]; then
  publishers="$RUNNER_TEMP/extension-publishers.json"
  load_publishers "$bundle_bucket" "$publishers" || exit 1
elif duplo_org && { [ -z "$channel" ] || prod_console "$CONSOLE_URL"; }; then
  echo "::error::a release in $GITHUB_REPOSITORY_OWNER needs AWS credentials. Run aws-actions/configure-aws-credentials with EXTENSION_PUBLISHER_ROLE_ARN before this action."
  exit 1
fi

# --- License and build. The license applies only in DuploCloud's organizations, where it is required above. -------
if duplo_org && [ -n "${INPUT_ARMDOT_LICENSE:-}" ]; then
  armdot_key="$RUNNER_TEMP/armdot.key"
  printf '%s' "$INPUT_ARMDOT_LICENSE" | base64 -d > "$armdot_key" 2>/dev/null \
    || { echo "::error::armdot-license is not valid base64 of an ArmDot license file."; exit 1; }
  chmod 600 "$armdot_key"
  export ARMDOT_LICENSE_FILE_PATH="$armdot_key"
  armdot_dir="$RUNNER_TEMP/armdot"
  mkdir -p "$armdot_dir"
  for f in "${armdot_config_files[@]}"; do
    GH_TOKEN="$INPUT_ARMDOT_CONFIG_TOKEN" gh api "repos/$armdot_config_repo/contents/armdot/$f" -H "Accept: application/vnd.github.raw" \
      > "$armdot_dir/$f" || { echo "::error::could not fetch armdot/$f from $armdot_config_repo with armdot-config-token."; exit 1; }
  done
  export DUPLO_ARMDOT_DIR="$armdot_dir"
fi
DUPLO_SDK_VERSIONS="$(printf '%s' "$sdk_versions" | paste -sd, -)"; export DUPLO_SDK_VERSIONS
echo "==> Building with $build_command"
# Strip the release credentials from the build's environment, so a build-command that runs an install script on the
# runner cannot read the signing key, the console key or the release and config tokens (D13). The decoded license path
# and the fetched ArmDot files stay, as the build needs them to obfuscate.
env -u EXTENSION_SIGNING_KEY -u CONSOLE_API_KEY -u GH_TOKEN -u INPUT_SIGNING_KEY -u INPUT_CONSOLE_API_KEY \
  -u INPUT_ARMDOT_LICENSE -u INPUT_ARMDOT_CONFIG_TOKEN bash -eo pipefail -c "$build_command"

# --- Validate every bundle and resolve every agent, before anything is signed or released. -----------------------
stamp_required=0; duplo_org && stamp_required=1
declare -A dir_bundles dir_uuid dir_id
for dir in "${dirs[@]}"; do
  bl="$(bundles_for "$dir" "$sdk_versions")" || exit 1
  while IFS= read -r zip; do [ -n "$zip" ] || continue; check_bundle "$zip" "$stamp_required" || exit 1; done <<<"$bl"
  first_zip="$(head -1 <<<"$bl")"
  id="$(unzip -p "$first_zip" manifest.json | jq -r '.id')"
  if [ -n "$publishers" ]; then
    check_publisher "$publishers" "$id" "$GITHUB_REPOSITORY" || exit 1
    # Every bundle is registered and uploaded under the first one's id, so a bundle carrying another id is refused.
    while IFS= read -r zip; do
      zip_id="$(unzip -p "$zip" manifest.json | jq -r '.id')"
      [ "$zip_id" = "$id" ] && continue
      echo "::error::$zip — carries manifest id $zip_id, but $first_zip carries $id. Every SDK build of an extension has one id."
      exit 1
    done <<<"$bl"
  fi
  uuid="$(agent_uuid "$id")" || exit 1
  dir_bundles["$dir"]="$bl"; dir_id["$dir"]="$id"; dir_uuid["$dir"]="$uuid"
done

# --- Release, register, upload and publish each bundle. ----------------------------------------------------------
released=0; resumed=0; failed=0
for dir in "${dirs[@]}"; do
  id="${dir_id[$dir]}"; uuid="${dir_uuid[$dir]}"
  slug="$(basename "$dir")"; version="$(jq -r '.version' "$dir/manifest.json")"
  while IFS= read -r zip; do
    [ -n "$zip" ] || continue
    sdk="$(unzip -p "$zip" manifest.json | jq -r '.sdkVersion')"
    base="${slug}${channel:+-$channel}-v${version}"; tag="${base}-sdk-${sdk}"

    changed_since=""
    while IFS= read -r gt; do
      [ -n "$gt" ] || continue
      git diff --quiet "$gt^{commit}" "$sha" -- "$dir" || { changed_since="$gt"; break; }
    done < <(git tag -l "$base" "$base-sdk-*")
    if [ -n "$changed_since" ]; then
      echo "::error::$dir — $version is already released as $changed_since and the extension changed since. Bump manifest.version to publish it."
      failed=$((failed + 1)); continue
    fi

    # The release assets carry the bundle's own file name (agent.zip, or extension.zip from an older devkit) and its
    # .sig beside it. An existing release is read back under either name, since it may predate the rename.
    workdir="$(mktemp -d)"
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
      if ! gh release download "$tag" -p agent.zip -p agent.zip.sig -p extension.zip -p extension.zip.sig -D "$workdir" 2>/dev/null \
         || ! workzip="$(bundle_in "$workdir")"; then
        echo "::error::$tag — cannot download its release assets."; rm -rf "$workdir"; failed=$((failed + 1)); continue
      fi
      worksig="$workzip.sig"
      # A release cut before the repository signed. Refused here, before the version or artifact is created, so a
      # DuploCloud build is never registered unsigned.
      if duplo_org && [ ! -s "$worksig" ]; then
        echo "::error::$tag — its release has no $(basename "$workzip").sig, and a DuploCloud build is never registered unsigned." \
          "A release cannot gain a signature after it is cut, so bump manifest.version to release a signed build."
        rm -rf "$workdir"; failed=$((failed + 1)); continue
      fi
      resumed=$((resumed + 1))
    else
      workzip="$workdir/$(basename "$zip")"; worksig="$workzip.sig"
      cp "$zip" "$workzip"
      local_assets=("$workzip")
      if [ "$signing" = 1 ]; then
        # shellcheck disable=SC2086 # sign_cmd is an interpreter plus a script path
        if ! $sign_cmd sign "$workzip"; then echo "::error::$dir — signing $tag failed."; rm -rf "$workdir"; failed=$((failed + 1)); continue; fi
        local_assets+=("$worksig")
      fi
      prerelease=(); [ -n "$channel" ] && prerelease=(--prerelease)
      if ! gh release create "$tag" "${local_assets[@]}" --target "$sha" "${prerelease[@]}" \
          --title "$slug $version (SDK $sdk${channel:+, $channel})" \
          --notes "Automated ${channel:+$channel }release of $slug v$version, built against host SDK $sdk."; then
        echo "::error::$tag — gh release create failed."; rm -rf "$workdir"; failed=$((failed + 1)); continue
      fi
      released=$((released + 1))
    fi

    sha256="$(shasum -a 256 "$workzip" | cut -d' ' -f1)"
    signature=""; [ -f "$worksig" ] && signature="$(cat "$worksig")"
    if ! vuuid="$(ensure_version "$uuid" "$version" "$(version_fields "$workzip")")"; then rm -rf "$workdir"; failed=$((failed + 1)); continue; fi

    backend="$(upload_backend)"; grant=""
    if [ "$backend" = aws ]; then
      # The object key stays extension.zip whatever the bundle file is called: the installer and the console's
      # artifact records read this key.
      key="bundles/$id/$version/sdk-$sdk/extension.zip"; s3_path="s3://$bundle_bucket/$key"
    else
      if ! grant="$(upload_url "$uuid" "$vuuid" "$sdk")"; then rm -rf "$workdir"; failed=$((failed + 1)); continue; fi
      s3_path="$(jq -r '.s3_path' <<<"$grant")"
    fi
    art="$(jq -nc --arg s "$sdk" --arg p "$s3_path" --arg h "$sha256" --arg g "$signature" \
      '{sdk_version:$s, s3_path:$p, sha256:$h, signature:$g}')"

    if ! state="$(artifact_state "$uuid" "$vuuid" "$sdk" "$art")"; then rm -rf "$workdir"; failed=$((failed + 1)); continue; fi
    reg=later
    case "$state" in
      differs) echo "::error::$tag — the console already holds a build for SDK $sdk that differs from this release."; rm -rf "$workdir"; failed=$((failed + 1)); continue ;;
      none) if ! reg="$(register_artifact "$uuid" "$vuuid" "$art")"; then rm -rf "$workdir"; failed=$((failed + 1)); continue; fi ;;
    esac

    if [ "$backend" = aws ]; then
      if ! aws_put_once "$workzip" "$bundle_bucket" "$key" || ! aws_put_once "$worksig" "$bundle_bucket" "$key.sig"; then
        rm -rf "$workdir"; failed=$((failed + 1)); continue
      fi
    else
      if ! console_put_once "$workzip" "$grant" "$state"; then rm -rf "$workdir"; failed=$((failed + 1)); continue; fi
    fi

    if [ "$publish" = true ] && [ "$reg" = first ]; then
      publish_version "$uuid" "$vuuid" || { rm -rf "$workdir"; failed=$((failed + 1)); continue; }
    elif [ "$publish" = true ] && ! version_is_published "$uuid" "$vuuid"; then
      # The build was registered by an earlier run that then failed before upload, so this resume uploaded it but never
      # publishes (publishing keys on a build this run newly registers). Surface it rather than end green unpublished.
      echo "::warning::$tag — publish was requested, but the version is still unpublished because its build was registered by an earlier run. Publish it in the console, or bump manifest.version and re-run."
    fi
    rm -rf "$workdir"
  done <<<"${dir_bundles[$dir]}"
done

echo "==> Released $released, resumed $resumed, failed $failed."
[ "$failed" -eq 0 ]
