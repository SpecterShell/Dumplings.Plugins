# WinGet.Repository.GitHub

Publish `winget.repository.read`, `winget.repository.write`, and `winget.repository.pull-request` over one configured GitHub client. Use PowerShell 7.6 or later. Activation creates the client without making requests.

Load this owner through Core or run `. ./Import-Plugins.ps1 -Plugin WinGet.Repository.GitHub` from a standalone export. `Plugin.psd1` loads the Git transport and repository dependencies. Importing `WinGet.Repository.GitHub.psm1` directly only exposes the definition factory after its dependencies are loaded. It does not load the transport.

## Configuration

Select an instance through the [plugin store](../../README.md#loading). Configure `Owner`, `Repository`, and `ManifestPath`, with an empty path for the repository root. `Ref` selects the baseline ref. Optionally set `SyncUpstream: true` (default `false`) on a fork with an explicit unqualified branch `Ref` so write-authorized callers (such as non-dry publication) can lazily call `POST /repos/{owner}/{repo}/merge-upstream` at most once per run before the first remote read. Optionally add `ForceSyncUpstream: true` (default `false`, requires `SyncUpstream: true`) to force-reset the fork's configured tracked branch (`Ref`) to the live head of the upstream parent's same-named default branch (`PATCH ... force=true` followed by read-back verification, returning `Reset`) when `merge-upstream` fails with a conflict/sync refusal, produces a non-fast-forward `merge`, reports `none` while the heads differ, or a non-forced ref sync hits a non-fast-forward 422; topic branches and non-matching refs are never mutated. Bind `credential.token` to a [credential instance](../Credentials.Token/README.md), whose account can differ from the repository owner. This explicit service binding is distinct from the ordinary API wrapper's environment token.

## Reads and writes

Read results report `Found` or typed absence. API, permission, and document errors throw. `Provenance.Revision` identifies the resolved commit. Pass `GetVersions`' `Snapshot` to the three-argument `ReadManifests` overload to retain that Git tree. The two-argument form resolves the ref again.

Writes require an explicit branch and expected head. `Commit` returns the expected SHA without writing when content already matches. For an existing topic branch, `GetPlanCommit(ref, changes)` rejects changes outside the approved set. Keep the original base SHA in `changes.BaseSha`. `IsPlanApplied(ref, changes)` checks the complete plan against the current target without writing.

`FastForward` attempts one non-forced update per fork/upstream branch pair in a Core run, sharing its synchronization lock with `SyncUpstream` so concurrent `POST /merge-upstream` and `PATCH` operations cannot race. Ordinary one-argument `GetVersions` and `ReadManifests` calls never synchronize forks (preserving read-only and dry-run isolation); only two-argument `GetVersions($id, @{ AllowUpstreamSync = $true })` with `SyncUpstream: true` triggers lazy once-per-run `merge-upstream` (in `ThreadJob` runs across all workers; in `Process` mode at most once per worker process). `OpenPullRequest` reconciles duplicates and ambiguous responses against planned repositories, refs, and head SHA. A supplied `TestChanges` callback can also qualify the PR diff.

`CreateBranchFromTarget(topic, sha, target, baseRef)` first uses the reference API. A specific missing-object response can select Git transport after the fork relationship is verified. It fetches the pinned upstream commit and creates only an absent topic branch. Existing refs and the fork's base branch are never overwritten. The temporary workspace is removed on success, failure or cancellation. Authentication is scoped to the Git child process.

Policy consumers can read the bound account (or verify an explicit caller-supplied `SecureString` token through `GetAuthenticatedUser(token)`), inspect complete PR file lists, read manifests at a pinned PR head, patch a PR title with the bound account or an explicit `SecureString` credential via `SetPullRequestTitle(number, title, token)`, and obtain exact version-removal paths. Search results are hints and do not serve as package evidence. PR reads verify the configured base repository, and fork reads reuse the explicitly bound credential.

Use [WinGet.Publication](../WinGet.Publication/README.md) for coordinated manifest publication. The repository client alone does not apply task submission policy. Direct Core hosts use `New-WinGetGitHubRepositoryDefinition` to define the same services.

## License

[Apache-2.0](LICENSE).
