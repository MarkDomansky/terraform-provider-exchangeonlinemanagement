<!-- MANAGED FILE - do not edit in your fork. Lives under .template/ so every
     copy keeps it current and it is never published to the Terraform Registry. -->

# Dependency updates

A provider built from this template has two kinds of upstream dependency:

| Dependency | Pinned in | Ships to practitioners? |
|---|---|---|
| The engine, [terraform-provider-powershell](https://github.com/markdomansky/terraform-provider-powershell): Go code plus the `pshost` sidecar (PowerShell and the .NET runtime) | `provider/settings.tfps.json` → `engine_version` | **Yes**, the sidecar is inside every release zip |
| PowerShell modules your scripts call, for example `ExchangeOnlineManagement` | `provider/modules.json` | No, practitioners install them. The pin is what *you* test against. |

`.github/workflows/dependency-updates.yml` keeps both current with **one pull
request**. If the engine and a module both have news, you get one PR and one
release that is current on both, rather than two releases that are each
behind on the other.

## What it does

The workflow runs daily, on demand, and when it receives a `repository_dispatch` of
type `engine-released`. Each run:

1. Switches to `beta` (or your default branch when there is no `beta`).
2. Runs `.template/build/Update-Dependencies.ps1`, which moves:
   - **the engine pin** to the newest engine release *on the same channel*.
     A prerelease pin such as `0.4.0-beta.3` follows every release, so it
     picks up new betas and graduates to GA once a GA outranks it. A GA pin
     such as `0.4.2` follows GA releases only. `"latest"` is skipped, because
     every build re-resolves it and there is no pin to move.
   - **each module pin** to the newest PowerShell Gallery version.
     Prereleases are considered only for entries with `"prerelease": true`.
3. If anything moved, it commits the result to the fixed `deps-update` branch,
   force-pushes it, and opens a PR (or refreshes the open one) titled, for example,
   `fix(deps): bump engine to v0.1.0-beta.8 and ExchangeOnlineManagement to 3.11.1`.
4. If nothing moved and a PR is still open, the PR is closed as superseded.

Because the branch is rebuilt from `beta` on every run, a version that lands
while the PR is open **amends that PR**. You never get a queue of partial
PRs. The `fix(deps):` title is the semantic-release knob, so squash-merging the
PR cuts a `-beta.N` release. GA follows the normal `beta` → `main` merge.

### Commits you add to the PR are safe

Sometimes a bump needs more than the pin. For example, a module release
fixes a vulnerability and you want to raise the runtime minimum that
`startup.ps1` enforces. Push that commit onto `deps-update` like any other
branch. Once the branch has a commit that the workflow did not make, later
runs **never force-push over it**. If newer versions turn up, the workflow
comments on the PR once per new version set instead. Merge commits from
GitHub's **Update branch** button do not count as hand-made.

## `provider/modules.json`

```json
{
  "modules": [
    { "name": "ExchangeOnlineManagement", "version": "3.11.1" }
  ]
}
```

| Field | Required | Meaning |
|---|---|---|
| `name` | yes | Module name in the gallery |
| `version` | yes | The exact version CI installs and tests against. Bumped by the workflow. |
| `prerelease` | no | `true` lets the workflow move the pin to prerelease versions |
| `repository` | no | A registered PSResourceGet repository (default `PSGallery`) |

The file is yours (fork-owned, like everything under `provider/`). An empty
`modules` list, or no file at all, turns module checks off. The engine
ignores the file, because it only reads `settings.tfps.json`, the
`*.tfps.json` manifests and the scripts.

**The pin is not the runtime minimum.** Your scripts run inside the
practitioner's PowerShell, using whatever module version *they* installed.
The floor you enforce (for example `Import-Module -MinimumVersion` in
`provider/scripts/startup.ps1`) and the version you document stay under your
control, and the workflow never changes them. Raise them by hand when a new version
is genuinely required.

### How CI uses the pins

`test.yml` runs `.template/build/Install-ProviderModules.ps1` before the unit
and E2E suites, on Windows and Linux. It installs exactly the pinned versions
and imports each one in a child process, so a module release that no longer
installs or loads on one of those platforms fails the dependency PR's checks.
If your unit tests stub the module's cmdlets (usually necessary, because the
real ones need a live service), they keep working: the module is installed,
not imported into the test session.

## Checking by hand

From the repo root:

```powershell
./.template/build/Update-Dependencies.ps1 -WhatIf | Format-Table   # report only
./.template/build/Update-Dependencies.ps1                          # move the pins in place
./.template/build/Install-ProviderModules.ps1                      # install what is pinned
```

The objects it emits have `Status` `updated`, `available` (with `-WhatIf`),
`current` or `skipped`. Set `GH_TOKEN` if you hit GitHub's anonymous API
rate limit.

To run the workflow now instead of waiting for the daily run:

```
gh workflow run 'Dependency Updates'
```

## Setup

The setup is the same as for `template-sync.yml`:

- **Settings → Actions → General → "Allow GitHub Actions to create and approve
  pull requests"** should be on. If it is off and there is no token (below),
  the run still pushes `deps-update`, but GitHub refuses to let it open the PR.
  The run then opens, or refreshes, a **"Dependency updates available"
  issue** instead. The issue has the same version table and a one-click link
  that opens the PR from the branch. A PR you open yourself runs CI normally.
  The issue closes itself once a PR is open or nothing is outdated any more.
- **`TFPS_TEMPLATE_SYNC_TOKEN`** (recommended): PRs opened with the default
  `GITHUB_TOKEN` do not trigger CI, and an untested dependency PR defeats the
  purpose. When the secret exists the workflow uses it, and the PR's checks run
  on their own. This workflow needs only the token's contents,
  pull-requests and issues permissions. Without the secret, close and reopen the PR to
  start CI.

GitHub disables scheduled workflows in public repos after 60 days without
activity. If that happens, re-enable the workflow in the Actions tab.

## Triggering on an engine release

The daily schedule picks up a new engine within a day. The engine's release
workflow also sends an `engine-released` dispatch to every repo listed in its
[`.github/dependents.txt`](https://github.com/markdomansky/terraform-provider-powershell/blob/beta/.github/dependents.txt),
so those repos get their PR within minutes. GitHub delivers the dispatch only
to the workflow file on your **default branch**: if new work lands on `beta`
and the default is `main`, the workflow runs only after `beta` has been merged
into `main` at least once. That merge is also what the daily schedule needs.

To trigger a run by hand from anywhere else, send the same dispatch:

```
gh api repos/OWNER/terraform-provider-NAME/dispatches -f event_type=engine-released
```

The token that sends it needs **Contents: read and write** on the target repo,
which is the permission GitHub requires for `repository_dispatch`.

## Opting out

- **Engine only:** set `"engine_version": "latest"`. Note that builds then
  are not reproducible.
- **Modules only:** empty or delete `provider/modules.json`.
- **Everything:** disable the workflow in the Actions tab, or delete the file.
  A deleted file comes back with the next template sync.
