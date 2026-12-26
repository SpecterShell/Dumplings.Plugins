# WinGet publication

Use PowerShell 7.6 or later and select a configured instance through the [plugin store](../../README.md#loading). This owner generates and validates manifests through a bound reader, writer, and optional PR target. Activation borrows those services without making repository writes.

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

`PendingPackage` defaults to disabled. When enabled, it uses the highest valid trusted addition and defaults to updating that PR. `ExistingPackage.Action: UpdatePullRequest` allows a newer trusted pending version to supply the baseline. Its default is `NewPullRequest`, using the published baseline. Both policies accept `NewPullRequest` to create a separate submission. Discovery verifies the complete single-package delta and pinned manifests. An in-place update requires the PR head to belong to the configured writer and still match the inspected commit. Default branches cannot be amended. When an in-place update needs to rename a PR authored by another account, an optional `GitHubPullRequestAuthorTokens` map in `$Global:DumplingsSecret` (`Secret.yaml` / `DUMPLINGS_SECRET`) can supply an author-specific token matched case-insensitively on the rechecked PR author login; the token is verified via `GET /user` before committing, passed explicitly only to `SetPullRequestTitle`, and never falls back to the bot token if configured but empty, malformed, ambiguous, mismatched, or unverifiable. If the commit succeeds but title editing fails, an `AwaitingTitle` receipt retains that partial result for retry without exposing credentials in errors.

Without `BlockingAuthors`, other authors block submission. An empty array permits all authors. The bound token account never blocks itself, even when it differs from the fork owner. A selected trusted reference is handled by its own policy. An identical self-authored PR remains open with its existing validation results. Changed self-authored PRs are closed once, after replacement succeeds. Mixed-package PRs and PRs whose comparison failed remain open. Discovery and comparison outages warn without stopping a new submission.

Before opening a new PR, publication checks the latest destination for the complete plan. If every addition already matches and every deletion is absent, it returns `Unchanged`. A failed comparison warns and continues. PR creation retains its configured implicit retries and reconciles an already-created PR as the result.

## PR body customization and hooks

Configure attribution templates and character limits per publication instance under `PullRequestBody`:

```yaml
PullRequestBody:
  Template: null
  ActionsTemplate: "Automated by [🥟 {{RepositoryOwner}}/Dumplings](https://github.com/{{RepositoryOwner}}/Dumplings) in workflow run [#{{RunNumber}}](https://github.com/{{RepositoryOwner}}/Dumplings/actions/runs/{{RunId}})."
  LocalTemplate: "Created by [🥟 Dumplings](https://github.com/{{OriginOwner}}/Dumplings)."
  MaxLength: 65536
  OverflowBehavior: Truncate
  SectionSeparator: "\n\n"
```

- `Template` overrides both Actions and Local defaults when non-null (`Template: ""` suppresses default attribution). `ActionsTemplate` and `LocalTemplate` override only their respective environments.
- Supported placeholders (single-pass substitution, validated at activation across all configured templates): `{{RepositoryOwner}}`, `{{RunNumber}}`, `{{RunId}}`, `{{OriginOwner}}`, `{{PublicationId}}`, `{{PackageIdentifier}}`, `{{PackageVersion}}`, `{{SourceVersion}}`, `{{Title}}`, `{{Kind}}`, `{{ActionShape}}`. Escape literal double braces as `\{{` / `\}}`; stray or unknown `{{...}}` sequences fail activation.
- `MaxLength` accepts integers `128..65536` (default `65536`) measured in Unicode scalar values (runes), matching GitHub's PR body limit. Under `OverflowBehavior: Truncate` (default), required sections (`<!-- dumplings:ice-metadata -->`, attribution, `Reference manifests:`, and `Required = $true` plugin sections) are preserved intact and optional plugin sections are truncated on rune boundaries (never splitting surrogate pairs) or omitted with a warning; required sections exceeding `MaxLength` always fail. `OverflowBehavior: Throw` rejects any overflow.
- Cordis plugins registered in the **same worker realm** as the selected `WinGet.Publication` instance can contribute at creation time via `$Context.On('winget:pull-request-body', { param($Payload) $Payload.Sections.Add(...) })` using a string or dictionary `{ Id; Content; Priority; Position; Required; Managed }` (`Position`: `Before` or `After`, default `After`; sorted by `Priority`, then registration order). Setting `Managed = $true` (requires an explicit `Id` matching `\A[A-Za-z0-9._:-]{1,64}\z`) wraps the section in `<!-- dumplings:section:<id>:start -->` / `<!-- dumplings:section:<id>:end -->` markers so it can be updated in place later; optional managed sections are omitted whole rather than mid-marker truncated on overflow. Composition runs once per newly prepared PR action (Primary, Removal, or Ice follow-up PR; never for Commit mode, already-matched primaries, in-place title updates, or journal replays), persists the exact body as `BodyBase64` in `PendingPublicationPlans` / Ice `Attempt.BodyBase64`, and replays it verbatim on retry. A disposed publication runtime fails visibly rather than silently dropping contributors. If a contributor throws before `Prepared` is persisted, operators can retry with `-Force` (which also bypasses ordinary blocking-PR checks) or recover an advance-recorded `-RecoverableSubmission` intent on eligible version bumps.
- After a PR is created, plugins can add, update, or remove managed sections via `Update-WinGetPublicationPullRequestBody` or `$Publication.UpdatePullRequestBody($PullRequestNumber, $SectionId, $Content[, $Position])` (`Position`: `BeforeTrailingMetadata` [default], `End`, or `Start`). Updates perform a single fresh `GET /pulls/{n}` immediately before `PATCH` (via `UpdatePullRequestBody` when supported by the PR adapter) and preserve recognized trailing bot metadata appended by `winget-pkgs` (such as `\n ###### Microsoft Reviewers: [Open in CodeFlow](...)` and trailing non-Dumplings HTML comments) verbatim at the tail of the body. Because GitHub's `PATCH /pulls/{n}` does not support conditional `If-Match` writes, preservation applies to the body observed in that fresh `GET`.
- Branch-action PR settlement also emits a best-effort `winget:pull-request-published` hook after the settled PR receipt is persisted (listener failures warn without rolling back the receipt).
- When a rollback (`TargetVersion < LatestPublished`) replaces a higher version via `AddAndRemove`, the PR title uses `Rollback: <Id> version <ver>` (pure older-version `Add` remains `Add version`; upgrades with `RemoveLastVersion` remain `New version`). When a rollback spans multiple PRs (for example `Update` + `Remove`, or `AddAndRemove` + `Remove`), publication retains the pending plan until all actions settle and then cross-links the open sibling PRs via the managed `rollback-context` section (including on `Resume-DumplingsTaskPublicationPlan` recovery), explaining why the rollback occurred and why it was split across multiple PRs.

## Version removal

`RemoveLastVersion: true` requires removal of the complete published baseline version. `false` disables automatic removal. When omitted, a reused installer URL across different versions infers removal from pinned destination manifests, never from an uncommitted local draft. Explicit-removal failures stop before branch creation. Inferred-removal failures warn and publish without deletion. Verified deletions and candidate manifests share one commit. Removal already present in a trusted reference is preserved and rechecked against the destination. Conflicting removals are rejected without combining them. Recovery identifies the full plan, including deletions.

## Deferred metadata

Confirmed target-scoped receipts are written to `Data.yaml` when state writes are enabled. They include snapshot and source versions, repository identities, manifest roots, baseline provenance and content hashes. Manifest text and live services are excluded. Ambiguous PR outcomes retain the committed branch for reconciliation. The repository PR helper preserves configured HTTP retries and returns a verified existing PR when a retry reports it already exists.

`Ice.ps1` retains the original publication bindings. Delivery fills only missing fields for the saved version and locale. Open PRs are patched at a verified head. Merged versions receive an exact-version metadata PR, or a direct commit for commit-mode publication. Completed targets are retained when another target fails. Changed or ambiguous bindings fail closed. Dry runs consume no retry budget.

See [task publication bindings](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/lifecycle.md#create-the-task-files) for task configuration. Direct hosts can use `New-WinGetManifestPublicationDefinition` and `Invoke-WinGetManifestPublication`; installer files supplied by the task remain borrowed.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
