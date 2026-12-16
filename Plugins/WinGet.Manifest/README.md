# WinGet.Manifest

Read, normalize, serialize, and validate WinGet manifests with PowerShell 7.6 or later. Select this command owner through the [plugin store](../../README.md#loading). It has no configured runtime instance.

## Usage

```powershell
$Manifest = Read-WinGetManifest -Path $VersionDirectory
$Result = Get-WinGetManifestValidationResult -Manifest $Manifest
$Documents = ConvertTo-WinGetManifestDocumentSet -Manifest $Manifest
$Content = ConvertTo-WinGetManifestYaml -Manifest $Manifest
```

The logical model separates identity, authored installer defaults, effective installers, default localization, and additional localizations. Serialization compacts common installer values and returns document dictionaries or a YAML content bundle. Singleton input becomes a multi-file set. Runtime-generated WinGet switches and return codes stay in validation evidence and are never treated as authored values.

`Optimize-WinGetManifest` returns a detached model with redundant locale and ARP fields removed. `Format-WinGetManifest` formats one physical dictionary without inferring or deleting metadata. Neither writes files. [WinGet.Authoring](../WinGet.Authoring/README.md) owns edits and validated local saves, [WinGet.Update](../WinGet.Update/README.md) owns release projection, and [WinGet.Publication](../WinGet.Publication/README.md) owns coordinated manifest publication.

## Schema selection and validation

`Get-WinGetAuthoringManifestVersion` resolves an explicit version, then the loaded `WinGetManifestVersion` preference, then [Configuration.psd1](Assets/Data/Configuration.psd1). Task submission can pass a task override. Do not copy a schema version into callers. Parsed models retain their declared version.

The validator returns structured diagnostics, the logical and merged manifests, effective installer evidence, and dependencies. `Test-WinGetManifest -Path $VersionDirectory` throws on errors and emits no successful result unless `-PassThru` is used. `-ErrorOnWarning` makes warnings blocking. Validation uses local schemas and does not download installers, run WinGet, or check remote dependency existence.

General schema evaluation belongs to [Data.YamlSchema](../Data.YamlSchema/README.md). Model, field-placement, locale, and authoring rules are in the [manifest skill](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-winget-manifest/SKILL.md).

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
