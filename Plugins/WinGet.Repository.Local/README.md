# WinGet.Repository.Local

Publish a read-only `winget.repository.read` service for a local working tree. Use PowerShell 7.6 or later and select a configured instance through the [plugin store](../../README.md#loading).

```yaml
- id: local-drafts
  name: WinGet.Repository.Local
  config:
    Path: ../winget-pkgs
    ManifestPath: manifests
```

`Path` resolves relative to the configuration file that supplied it. An empty `ManifestPath` reads from the repository root. Optionally set `StaleWarningDays` (an integer between `1` and `36500`; omit to disable) to emit one local-only warning per reader instance when the checkout's Git `HEAD` commit is older than that threshold (never performs network calls and stays silent for missing or non-Git directories). The service reads modified and untracked working-tree files directly without inspecting Git commit objects. It does not write manifests.

`GetVersions` and `ReadManifests` return `Found` or typed absence such as `MissingLocalRoot`. Malformed or incomplete documents throw. Successful reads include document hashes in provenance.

Pass the version listing's `Snapshot` as the third argument to `ReadManifests` to constrain the read to that listing. This does not freeze file contents: the working tree is read and hashed when requested. Use [WinGet.Repository.ReadChain](../WinGet.Repository.ReadChain/README.md) for ordered fallback.

Direct Core hosts can build a definition with `New-WinGetLocalRepositoryDefinition`. The exported `New-WinGetLocalManifestRepositoryDefinition` is a separate compatibility factory for `winget.manifest-repository`; its result is not the typed reader above.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
