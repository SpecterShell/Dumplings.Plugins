# GitHub release source

`github-release` reads a release for a GitHub `Repository` in `owner/name` form. The runtime registers the task reader with the [Network.GitHub](../Network.GitHub/README.md) client, and `Invoke-DumplingsTaskSource` passes through the matched release object so the task can select assets.

```yaml
Source:
  Provider: github-release
  Options:
    Repository: microsoft/PowerToys
```

## Task `Source.Options`

When only `Repository` is supplied, `github-release` calls `/releases/latest` directly. When any optional filter below is set, it queries `/releases?per_page=<PerPage>`, skips draft releases (and prereleases unless `IncludePrerelease: true`), and returns the first release matching all configured filters:

- `Repository` (required, string): GitHub repository in `owner/name` form.
- `IncludePrerelease` (optional, bool, default `false`): include GitHub prereleases when scanning `/releases`.
- `TagPattern` (optional, regex string): regular expression matched against `tag_name`.
- `AssetPattern` (optional, regex string): regular expression that must match at least one release asset's `name`.
- `PerPage` (optional, integer `1..100`, default `30`): page size for the `/releases` query.

Example for a repository publishing prereleases or multiple release streams:

```yaml
Source:
  Provider: github-release
  Options:
    Repository: Owner/Repo
    IncludePrerelease: true
    TagPattern: '^v\d'
    AssetPattern: 'Setup\.exe$'
    PerPage: 20
```

> **Plugin config vs. task options:** `Config.schema.json` validates **plugin-level** HTTP transport settings configured in `Preset.yaml` (`ConnectionTimeoutSeconds`, `OperationTimeoutSeconds`, `UserAgent`). Task-level `Source.Options` keys above are validated per task by `Test-GitHubReleaseOptions.ps1`.

The command module also exports `New-GitHubReleaseServiceDefinition` and `New-GitHubReleaseHttpDefinition` for standalone composition. They return definitions, and loading them does not register the task source. Bind `credential.token` and `github.release-http` explicitly for the `github.release` callback, then pass the repository (and optional filter parameters) at call time. The supplied transport accepts only the official HTTPS release endpoints, disables redirects, and sends no Bearer header when the credential returns null.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
