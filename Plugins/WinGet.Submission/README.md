# WinGet.Submission

Generate and submit manifests through Dumplings' ordinary package submission path. Select this command owner through the [plugin store](../../README.md#loading) on PowerShell 7.4 or later.

Task scripts normally call `Submit-DumplingsTaskManifest -Context $Context` from [Task.Commands](../Task.Commands/README.md), or complete an accepted task update. That layer applies the submission gate and package claim. The lower-level `Send-WinGetManifest -Task $Task` expects a package context with configuration, current state, and installer files. It is not a generic YAML upload command.

The workflow acquires a reference through [WinGet.Repository](../WinGet.Repository/README.md), projects changes through [WinGet.Update](../WinGet.Update/README.md), and validates before writing review output or publishing. Dry behavior uses the runner preference. It does not disable state writes or messaging in other commands.

## PR and reference policy

A captured reference revision is carried into branch creation. `New-WinGetSubmissionPlan` enforces the four legal `winget-pkgs` PR shapes, splits rollback removals with `MaxRollbackRemovalPullRequests` (default `2`), and closes higher-version open PRs from the same author. `UseExactPublishedVersionAsReference` (`false` by default in `Defaults.psd1`) authors with the configured `ManifestVersion`, `AllowLowerVersionPendingPullRequestUpdate` (`false` by default) gates lower-version pending PR updates with tie-breaking, `Get-WinGetGitHubPullRequestForHead` cleans up unused candidate branches on failure, and in-place updates remove stale published localizations. A candidate identical to a self-authored PR planned for replacement, or an empty branch diff, stops redundant submission. A comparison failure after retries warns and continues. Successfully closed PRs are excluded from later closure passes.

Pending-package references, trusted authors, and in-place updates for existing PRs are opt-in policies. Follow the [submission references](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-winget-manifest/references/submission/workflow.md) for settings, credentials, refusal cases, validation logs, and safe dry runs; do not duplicate those policies in task scripts.

`Runtime.ps1` registers the `RunnerStarting` claim-registry hook via `$Context.On('runner:starting', ...)` (no legacy `Hooks/` directory). [WinGet.Publication](../WinGet.Publication/README.md) is an explicitly bound service path. Importing either owner does not migrate tasks or make their PR policies interchangeable.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
