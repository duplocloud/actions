# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Root action sets `DUPLO_CI=github` and takes an optional `waf` input exported as `DUPLO_WAF`, so duploctl sends `X-Duplo-CI`/`X-Duplo-Waf` for the DuploCloud WAF ([DUPLO-45208](https://app.clickup.com/t/8655600/DUPLO-45208))

### Changed

- `release-extension`: in a DuploCloud organization, each manifest id releases from one repository. A build whose id is bound to another repository, or to none, fails before anything is signed, tagged or registered. A release now needs AWS credentials for the publisher role, except a `channel` release to a non-prod console. Nothing changes for a repository outside DuploCloud's organizations.
- Bumped the default duploctl version from 0.4.5 to 0.5.0, which sends the CI and WAF headers and ships the `appservice`, `hd_lambda`, `hd_cronjob`, `hd_job` waiter, `aws_credentials` and `k8s_credentials` commands; the helpdesk action READMEs no longer need `version: main, from-source: true`
- `release-extension`: the bundle may be named `agent.zip` (the devkit's name since its rename to agents) or `extension.zip`; the release assets carry the bundle's name, while the uploaded object keeps the `extension.zip` key the installer reads.

### Fixed

- `release-extension`: in a DuploCloud organization, a release at an existing tag with no `extension.zip.sig` now fails before anything is registered. It was registered with the console as an unsigned build, and the job then failed at the signature upload.

### Added

- New `gitleaks-scan` action: scans a checkout for secrets with DuploCloud's Gitleaks rules, over the commits the event adds or, with `full-history: true`, over all of them.
- `release-extension`: new `channel` input for non-prod releases. A release with a channel is tagged `<slug>-<channel>-v<version>-sdk-<sdk>` and marked a prerelease, so a dev or RC build of a version never occupies the tag the main release of that version takes, and a resumed run reads back only its own channel's release.
- `release-extension`: with devkit's build command, an empty `DUPLO_HOST` or `DUPLO_TOKEN` fails the job before the build, naming the secret. The build otherwise fell back to devkit's local target and failed on a connection refused.
- `release-extension`: new `armdot-config-token` input, required in DuploCloud's organizations. The ArmDot build files moved out of the public devkit into `armdot/` in the private `duplocloud-internal/.github`; a licensed build fetches them with this token before the build and passes their directory to devkit's build as `DUPLO_ARMDOT_DIR`. The token is stripped from the build's environment with the other credentials. Nothing changes for a repository outside DuploCloud's organizations.

### Changed

- `release-extension` README: both example workflows carry `DUPLO_HOST` and `DUPLO_TOKEN` in the job `env`, since the devkit build takes the SDK from that host and otherwise falls back to a local target that does not exist on a runner. The DuploCloud example takes `publish` from a manual-run input, false on a push, and a new section says where the console key, the signing key and certificate, and the agent record come from.

## [1.0.0] - 2026-11-03

### Added

- New `release-extension` action — takes a repository's built DuploCloud extensions through signing, a GitHub release, console registration, upload and optional publishing, with the repository's own build run first through `build-command`. It serves a DuploCloud repository, which signs with `signing-key`/`signing-cert` and obfuscates with `armdot-license` and uploads to the bundle bucket through an assumed role, and a customer pipeline that holds only `console-api-key` and uploads through a console-issued URL. Console calls use the agents routes, staff or team (`console-team`). Every write is create-only, so a re-run of a finished release changes nothing and an interrupted run resumes. Registration requires `view_agents` on the staff routes.

- New `run-job-hdv2` action — the AI HelpDesk counterpart to `run-job`. Creates a Kubernetes job in a workspace via `duploctl hd_job create` and waits for it to run to completion (duploctl gates on the Job's `Complete`/`Failed` conditions). `replace: true` deletes an existing job of the same name first, since HelpDesk jobs are immutable. Workspace selector falls back to `DUPLO_WORKSPACE`/`DUPLO_WORKSPACE_ID`; requires only `DUPLO_HOST`/`DUPLO_TOKEN`.
- Setup action: new `mode` input (`auto`/`portal`/`helpdesk`). In `helpdesk` mode the action targets a standalone AI HelpDesk (`DUPLO_HOST` = helpdesk URL, `DUPLO_TOKEN` = `dahp_` API token) and skips the portal discovery, cloud JIT, and cloud CLI steps. The default `auto` detects the mode from the `dahp_` token prefix; the resolved mode is exported as `DUPLO_MODE`.
- `ai-helpdesk` action: new `agent_id`, `workspace`, and `workspace_id` inputs. Workspace selectors fall back to `DUPLO_WORKSPACE` / `DUPLO_WORKSPACE_ID` environment variables.
- New `update-image-hdv2` action — the AI HelpDesk V2 (HDV2) counterpart to `update-image`. Updates a container image for an HDV2 workload within a workspace via duploctl: `type=service` (alias `eks`) targets `appservice`, `type=lambda` targets `hd_lambda`, and `type=cronjob` targets `hd_cronjob update_image`. Takes `name`, `image`, and one of `workspace`/`workspace_id` (falling back to `DUPLO_WORKSPACE`/`DUPLO_WORKSPACE_ID`); requires only `DUPLO_HOST`/`DUPLO_TOKEN`, so it works against integrated portals and standalone AI HelpDesks alike. ECS is not yet supported (no HDV2 backend endpoint; tracked in DUPLO-43548).
- New `k8s-credentials` action — fetches just-in-time Kubernetes credentials for an AI HelpDesk cluster (`duploctl k8s_credentials`) and writes a kubeconfig, exporting `KUBECONFIG` for later kubectl/helm steps. Selects the cluster by name or id (defaulting to the workspace's only cluster), falls back to the cluster record's certificate authority when jitAccess returns none (current AWS gap), rejects incomplete CAs with a clear error (opt-out via `insecure_skip_tls_verify`), and works against integrated portals and standalone AI HelpDesks.
- New `update-images-hdv2` action — the HDV2 counterpart to `update-images`. Bulk-updates images for multiple workloads from a `workloads` JSON array (`{name, image, type?}`; types `service`/`lambda`/`cronjob`), validating every entry before touching anything and then updating sequentially with fail-fast. Workspace selector falls back to `DUPLO_WORKSPACE`/`DUPLO_WORKSPACE_ID`; requires only `DUPLO_HOST`/`DUPLO_TOKEN`.
- New `aws-credentials` action — mints just-in-time AWS credentials from an AI HelpDesk workspace (`duploctl aws_credentials`) for a cloud scope (by name/id, defaulting to the workspace's only AWS scope) or the IAM role attached to a resource group, exporting masked `AWS_*` environment variables for later steps plus `region`/`console_url`/`expiration` outputs. Works against integrated portals and standalone AI HelpDesks.
- `update-image` action now supports updating sidecar (additional) and init container images for Kubernetes services via new `container_images` and `init_container_images` JSON inputs. Main `image` is now optional when one of these is provided. Only applicable when `type=service`.

### Changed

- **Breaking:** `ai-helpdesk` action migrated from the removed `duploctl ai create_ticket` command to `duploctl ticket create_ticket` (duploctl >= 0.4.5). Tickets are workspace-scoped: a workspace selector replaces the `DUPLO_TENANT` requirement, `agent_name` is now one-of with the new `agent_id`, and the `agent_instance` input is removed (the instance concept no longer exists in the ticket API). Works against both integrated portals and standalone AI HelpDesks.
- `ai-helpdesk` action parses the duploctl JSON result with `jq` instead of grep, keeping duploctl log output (stderr) out of the parsed file.
- Bumped the default duploctl version from 0.4.3 to 0.4.5, which includes the fix for the `'ReplicasActive'` KeyError during service wait polling

## [0.1.0] - 2026-05-13

### Fixed

- Restored `mask-account-id` default to `false`, matching the historical effective behavior where the previous default of `'yes'` was silently evaluated as `false` by `aws-actions/configure-aws-credentials@v4`

### Added

- Added support for --wait-timeout for bulk and standard image updates

## [0.0.14] - 2026-03-19

### Added

- Added logging support to bulk-image-update
- New run-job action for running Kubernetes jobs via duploctl which deprecates the k8s-job action
- Added var-files for terraform-exec action, to allow custom tfvars.json files to be used

### Changed
- Updated ai-helpdesk action to display the first agent response in the summary by default with optional `hide_response` parameter

## [0.0.13] - 2025-09-23

### Added

- an override for the bucket name on the terrafom-module action
- Validation to prevent redundant duploctl install in setup
- Added condition to skip setting python and pip upgrade when python-version is 'none'
- Added build-image support to build and push docker image to Azure Container Registry
- Added target input to terraform-exec action
- Added `ai-helpdesk` action for creating HelpDesk tickets from workflows
- Added `update-images` action for bulk updating multiple service images

### Changed

- Removed the step that checks if the plan artifact exists in Terraform workflow

## [0.0.12] - 2025-04-15

## [0.0.11] - 2025-03-05

- new action that takes a running services image and tags it with a new tag
