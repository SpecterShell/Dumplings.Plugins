# WinGet.Update

Project task installer and locale entries onto an existing logical manifest model. Select this command owner through the [plugin store](../../README.md#loading) on PowerShell 7.6 or later.

```powershell
$Updated = Update-WinGetManifest -Manifest $Manifest -PackageVersion $Version -InstallerEntries $InstallerEntries -LocaleEntries $LocaleEntries -InstallerFiles $InstallerFiles
```

The input entries describe changes (they are not complete physical YAML documents). Normal mode matches each existing effective installer. `-ReplaceInstallers` constructs the result from entries with a matching baseline. Explicit entry values take precedence over parser output. See the [task projection contract](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/manifest/update-contract.md) for selectors, wildcard matching, locales, and field ownership.

## Acquisition and analysis

`-InstallerAcquisitionPolicy` separates byte acquisition from analysis. `Full` (the default) requires complete bytes even when the task supplies `InstallerSha256`. `CachedOnly` is explicit opt-in and avoids acquiring a complete new file. When bytes are present, a declared hash must match (it is never replaced silently).

Supplied `InstallerFiles` remain caller-owned. The operation reuses downloads and qualified parser evidence, then cleans up only its own files. Cache keys include file identity and parser inputs in addition to the URL.

`-SkipInstallerAnalysis` skips parsing and nested extraction while still allowing acquisition, hashing, date handling, and caller validation. Full analysis blocks a definitive incompatible declared type. Incomplete or indeterminate metadata preserves affected fields with diagnostics. It refreshes qualified existing fields without filling in every absent optional field.

`-InstallerAnalysisMode Partial` needs an explicitly supplied `WinGet.Update.Partial` service. It never silently falls back to a full parser. Pass prior remote observations via `-PartialObservations` to bind them explicitly against acquired complete, SHA-256 verified artifacts while preserving source/member identity and transport counters across retries. See [WinGet.Analysis.Partial](../WinGet.Analysis.Partial/README.md) for integrity and projection limits.

This owner returns a model. It does not save or publish it. Use [WinGet.Authoring](../WinGet.Authoring/README.md) for local saves or the configured task submission path.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
