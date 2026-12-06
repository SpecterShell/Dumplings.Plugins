# WinGet publication

Use PowerShell 7.4 or later and select a configured instance through the [plugin store](../../README.md#loading). This owner generates and validates manifests through a bound reader, writer, and optional PR target. Activation borrows those services without making repository writes.

```yaml
- id: publication
  name: WinGet.Publication
  config:
    Mode: PullRequest
    BaseRef: master
    ForkBaseRef: master
  bind:
    read: local-first
    write: submission-fork
    pullRequest: upstream
```

The snippet assumes all referenced provider IDs are selected in the same service group. `read`, `write`, and `pullRequest` request `winget.repository.read`, `winget.repository.write`, and `winget.repository.pull-request` respectively.

`Mode: Commit` requires `Branch` (omit `BaseRef`). Bind the same repository to `write` and `pullRequest` for a same-repository PR. Fork publication requires `ForkBaseRef`. Repository owners are configured independently of the token account.

Bind task providers through an ordered `publish` array. An explicit empty array disables submission. Task commands still require `EnableSubmit`, including in dry mode. `Invoke-WinGetManifestPublication -Dry` generates a validated plan without remote writes. Supply `-OutputPath` to save review manifests.

The reader supplies a complete baseline document set, which may be a local draft. A configured pending-PR policy can supply one when the package is absent. Authentication failures, invalid drafts and network errors do not count as absence.

## PR policy

Configure policy on each publication instance. No repository or policy settings are taken from global preferences.

```yaml
PendingPackage:
  Enabled: true
  Action: UpdatePullRequest
  TrustedAuthors: [maintainer]
  SearchLimit: 30
ExistingPackage:
  Action: UpdatePullRequest
  TrustedAuthors: [maintainer]
  SearchLimit: 30
BlockingAuthors: [reviewer]
CloseOldPullRequests: true
```

`PendingPackage` defaults to disabled. When enabled, it uses the highest valid trusted addition and defaults to updating that PR. `ExistingPackage.Action: UpdatePullRequest` allows a newer trusted pending version to supply the baseline. Its default is `NewPullRequest`, using the published baseline. Both policies accept `NewPullRequest` to create a separate submission. Discovery verifies the complete single-package delta and pinned manifests. An in-place update requires the PR head to belong to the configured writer and still match the inspected commit. Default branches cannot be amended. If the commit succeeds but title editing fails, an `AwaitingTitle` receipt retains that partial result for retry.

Without `BlockingAuthors`, other authors block submission. An empty array permits all authors. The bound token account never blocks itself, even when it differs from the fork owner. A selected trusted reference is handled by its own policy. An identical self-authored PR remains open with its existing validation results. Changed self-authored PRs are closed once, after replacement succeeds. Mixed-package PRs and PRs whose comparison failed remain open. Discovery and comparison outages warn without stopping a new submission.

Before opening a new PR, publication checks the latest destination for the complete plan. If every addition already matches and every deletion is absent, it returns `Unchanged`. A failed comparison warns and continues. PR creation retains its configured implicit retries and reconciles an already-created PR as the result.

## Version removal

`RemoveLastVersion: true` requires removal of the complete published baseline version. `false` disables automatic removal. When omitted, a reused installer URL across different versions infers removal from pinned destination manifests, never from an uncommitted local draft. Explicit-removal failures stop before branch creation. Inferred-removal failures warn and publish without deletion. Verified deletions and candidate manifests share one commit. Removal already present in a trusted reference is preserved and rechecked against the destination. Conflicting removals are rejected without combining them. Recovery identifies the full plan, including deletions.

## Deferred metadata

Confirmed target-scoped receipts are written to `Data.yaml` for StateFormat 2 tasks when state writes are enabled. They include snapshot and source versions, repository identities, manifest roots, baseline provenance and content hashes. Manifest text and live services are excluded. Ambiguous PR outcomes retain the committed branch for reconciliation. The repository PR helper preserves configured HTTP retries and returns a verified existing PR when a retry reports it already exists.

`Ice.ps1` retains the original publication bindings. Delivery fills only missing fields for the saved version and locale. Open PRs are patched at a verified head. Merged versions receive an exact-version metadata PR, or a direct commit for commit-mode publication. Completed targets are retained when another target fails. Changed or ambiguous bindings fail closed. Dry runs consume no retry budget. Tasks without a publication binding retain legacy Ice delivery.

Importing this plugin does not change the host preset or migrate task files. See [task publication bindings](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/lifecycle.md#create-the-task-files) for task configuration. Direct hosts can use `New-WinGetManifestPublicationDefinition` and `Invoke-WinGetManifestPublication`; installer files supplied by the task remain borrowed.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
