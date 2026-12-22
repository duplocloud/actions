# Deploy extension

Hot-loads a repository's built DuploCloud extensions onto one platform, with no stored token, and proves the load:

1. **Promotion gate** (optional, `promoted-from`): refuses an extension whose files never deployed successfully to an
   earlier GitHub environment. It compares git trees, so a squash or merge into the release branch passes when the
   extension's files are identical to what ran.
2. **Token**: trades the job's GitHub OIDC token for a short-lived DuploCloud token through the platform's OIDC trust,
   and exports `DUPLO_TOKEN` (masked) and `DUPLO_HOST`.
3. **Version guard**: fails an extension whose `manifest.version` the platform already runs. The platform only
   best-effort-unloads the previous backend, so a same-version reload can keep running the old code.
4. **Hot-load**: picks the bundle built for the host's SDK (`dist/extension.zip`, or `dist/sdk-<v>/` per version;
   `agent.zip` is accepted too) and POSTs it to `load-bundle`, then confirms the platform lists that version as current.
5. **Settings from git**: merges `config/<config>.json` `settings` into the live settings and PUTs only a difference.
6. **Status checks**: runs the read-only checks listed in that file and prints only their summaries. With
   `status: strict` a failed check fails the job, so a later environment never sees a deploy that did not come up.

The companion action [`extension-targets`](../extension-targets/action.yml) lists the extensions a push changed, as a
space-separated list and as a matrix carrying each one's owning team.

Both are plain bash with `curl`, `jq`, `unzip` and `git`, and call the GitHub API with `curl` rather than the `gh`
CLI, which self-hosted runner images often lack. A platform behind a private CA works on any runner whose system trust
store (or `CURL_CA_BUNDLE`) holds that CA.

## Inputs

| Name | Default | Description |
| --- | --- | --- |
| `host` | `DUPLO_HOST` | The platform base URL. |
| `oidc-trust` | | The platform's OIDC trust for this repository. The job needs `id-token: write`. Empty uses a `DUPLO_TOKEN` already in the job's env. |
| `token-route` | `auto` | `auto` tries `/v3/auth/oidc/<trust>/token` and falls back to `/v1/aiservicedesk/oidc/<trust>/token` on 404; `v3` or `v1` forces one. |
| `extensions` | | Space-separated extension dirs. Empty deploys every dir with a built bundle. |
| `config-only` | | Extension dirs whose changes are all under `config/` (`extension-targets`' `config-only` output). If the platform already runs their version, the load is skipped and only settings and status checks run. |
| `config` | | Which `config/<name>.json` to apply and check after the load. |
| `require-version-bump` | `true` | Fail when the platform already runs the bundle's version. Set `false` to force a reload. |
| `status` | `strict` | `strict`, `warn` or `off`. |
| `promoted-from` | | GitHub environment the same files must have deployed to first. Needs `fetch-depth: 0` and `deployments: read`. |
| `github-token` | `github.token` | Token for the gate's deployment lookups. |
| `working-directory` | `.` | The repository root holding the extensions. |

## Per-extension config

`extensions/<name>/config/<env>.json`, no secrets:

```json
{
  "workspace": "storage",
  "endpoint": "/v1/aiservicedesk/admin/extensions/com.example.thing/settings",
  "settings": { "region": "us-west-2", "clusters": [ { "key": "lab-1", "enabled": true } ] },
  "status": [
    { "name": "health", "path": "/v1/aiservicedesk/extensions/com.example.thing/health", "summary": ".status" }
  ]
}
```

Objects merge field by field, arrays of objects with a `key` merge by key, and anything else is replaced. Fields the
file does not name keep what Setup holds. `workspace` names the team that approves this extension's prod release.

## Setting up a repository (stg → prd)

**On each DuploCloud platform**, an administrator creates an OIDC trust for the repository: issuer
`https://token.actions.githubusercontent.com`, audience the platform URL, conditions on the repository (owner and id),
the environment and the branch, mapped to a CI service account that may load extensions and nothing more.

**In the repository's settings:**

| What | Name | Value |
| --- | --- | --- |
| Environment | `stg` | Deployment branch `develop`. Variables `DUPLO_HOST`, `DUPLO_OIDC_TRUST`. |
| Environment | `prd-<team>` | One per owning team. Deployment branch `main`, required reviewers = that team. Same two variables for prd. |
| Variable | `DUPLO_RUNNER` | Runner labels as JSON, e.g. `["self-hosted"]`, or `"ubuntu-latest"`. |
| Variable | `DUPLO_SDK_VERSIONS` | SDK versions to build against, one per line, covering every platform's version. |

**The workflow** (`.github/workflows/extension-ci.yml`): build once per push, deploy the changed extensions to stg from
`develop`, and from `main` to each owning team's prd environment after its approval, only when the same files ran on
stg. Pin `duplocloud/actions` to a release tag or commit.

```yaml
name: Extension CI
on:
  push:
    branches: [develop, main]
  pull_request:
  workflow_dispatch:
    inputs:
      all:
        description: Deploy every extension, not only the changed ones
        type: boolean
        default: false
      force:
        description: Reload a version the platform already runs
        type: boolean
        default: false

permissions:
  contents: read

jobs:
  build:
    runs-on: ${{ fromJSON(vars.DUPLO_RUNNER) }}
    permissions:
      contents: read
      deployments: read
    env:
      DUPLO_SDK_VERSIONS: ${{ vars.DUPLO_SDK_VERSIONS }}
    outputs:
      extensions: ${{ steps.targets.outputs.extensions }}
      config-only: ${{ steps.targets.outputs.config-only }}
      matrix: ${{ steps.prd.outputs.matrix }}
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - id: targets
        uses: duplocloud/actions/extension-targets@v1
        with:
          all: ${{ inputs.all || false }}
          deployed-to: stg
      - id: prd
        uses: duplocloud/actions/extension-targets@v1
        with:
          all: ${{ inputs.all || false }}
          config: prd
      - run: touch .env && ./scripts/build-all.sh
      - uses: actions/upload-artifact@v7
        with:
          name: extension-bundles
          path: extensions/*/dist/**/*.zip

  stg:
    needs: build
    if: github.ref == 'refs/heads/develop' && github.event_name != 'pull_request' && needs.build.outputs.extensions != ''
    runs-on: ${{ fromJSON(vars.DUPLO_RUNNER) }}
    environment: stg
    concurrency:
      group: deploy-stg
      cancel-in-progress: false
    permissions: { contents: read, id-token: write }
    steps:
      - uses: actions/checkout@v7
      - uses: actions/download-artifact@v7
        with: { name: extension-bundles, path: extensions }
      - uses: duplocloud/actions/deploy-extension@v1
        with:
          host: ${{ vars.DUPLO_HOST }}
          oidc-trust: ${{ vars.DUPLO_OIDC_TRUST }}
          extensions: ${{ needs.build.outputs.extensions }}
          config-only: ${{ needs.build.outputs.config-only }}
          config: stg
          require-version-bump: ${{ !inputs.force }}

  prd:
    needs: build
    if: github.ref == 'refs/heads/main' && github.event_name != 'pull_request' && needs.build.outputs.matrix != '[]'
    strategy:
      fail-fast: false
      matrix:
        target: ${{ fromJSON(needs.build.outputs.matrix) }}
    runs-on: ${{ fromJSON(vars.DUPLO_RUNNER) }}
    environment: prd-${{ matrix.target.workspace }}
    concurrency:
      group: deploy-prd-${{ matrix.target.name }}
      cancel-in-progress: false
    permissions: { contents: read, id-token: write, deployments: read }
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0
      - uses: actions/download-artifact@v7
        with: { name: extension-bundles, path: extensions }
      - uses: duplocloud/actions/deploy-extension@v1
        with:
          host: ${{ vars.DUPLO_HOST }}
          oidc-trust: ${{ vars.DUPLO_OIDC_TRUST }}
          extensions: ${{ matrix.target.dir }}
          config: prd
          promoted-from: stg
          require-version-bump: ${{ !inputs.force }}
```

The stg list diffs from the last commit that deployed to stg successfully (`deployed-to: stg`), so an extension whose
stg deploy failed, or whose run was replaced in the queue, stays listed until a run that includes it succeeds. A prd
job that fails or is rejected is retried by re-running that job; a manual run with `all` lists every extension.

A `config` whose `config/<name>.json` an extension lacks is a warning, not an error: that extension loads with no
settings applied and no status checks run.

## Rolling back

Re-run the deploy job of the last good workflow run (**Re-run jobs** in the Actions UI): it downloads that run's own
bundles, so the previous version loads again. Bundles live as long as the repository's artifact retention allows.
The rerun reloads an older version than the one running, which the version guard allows; only reloading the version
the platform already runs is refused.

## Tests

`deploy-extension/tests/run.sh` runs every script against a fake platform (a `curl` stub) and a scratch git
repository. It runs on bash 3.2 and later.
