# Gitleaks Scan

Scans a checkout for secrets with DuploCloud's Gitleaks rules and fails when it finds one. The rules are Gitleaks'
defaults plus one for DuploCloud API keys, in [`gitleaks.toml`](gitleaks.toml).

DuploCloud's shared CI and its public repositories both run this action, so the rules and the Gitleaks version live
only here.

## Inputs

| Name | Description | Required | Default Value |
|------|-------------|----------|---------------|
| `full-history` | Scan every commit in the checkout instead of only the ones the event adds. | `false` | `false` |

## Usage

The checkout needs the full history. The action fails on a shallow one.

```yaml
steps:
- uses: actions/checkout@v7
  with:
    fetch-depth: 0
- uses: duplocloud/actions/gitleaks-scan@main
```

## What is scanned

| Event | Commits |
|-------|---------|
| Pull request | The ones made on the branch |
| Push | The ones made on the branch since the last push. For a new branch, only its latest commit |
| Manual run | The ones made on the branch since it left the default branch. On the default branch, only its latest commit |
| Anything else, or `full-history: true` | All of them |

Except with `full-history: true`, merge commits and the commits they bring in are skipped. A push that only merges a
pull request scans nothing, so scan pull requests too. After a force push that drops the previous commits, the scan
starts where the branch left the default branch.

The log names the rule, file, line and commit of each finding, never the matched text.

## Tests

`gitleaks-scan/tests/run.sh` checks the rules against [`tests/cases.tsv`](tests/cases.tsv), the commit range for each
event, and the checksum check. To cover a new token shape, add a row to `cases.tsv`. Use `{{rand}}` or `{{duplo}}` so
no complete secret-shaped value is committed.
