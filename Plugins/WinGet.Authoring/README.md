# WinGet.Authoring

Create and edit logical WinGet manifest models and save validated multi-file sets. Select this command owner through the [plugin store](../../README.md#loading) on PowerShell 7.4 or later. Its analysis and download dependencies supply commands without providing an implicit publication service.

## Usage

With collected default-locale metadata and a local copy of the submitted installer:

```powershell
$Suggestion = Get-WinGetInstallerManifestSuggestion -InstallerUrl $InstallerUrl -InstallerPath $InstallerPath -PackageVersion $Version
if ($Suggestion.HasBlockingDiagnostics) { throw (($Suggestion.Diagnostics | Where-Object IsBlocking).Message -join "`n") }
$Manifest = New-WinGetManifest -PackageIdentifier $PackageIdentifier -PackageVersion $Version -DefaultLocalization $DefaultLocalization -Installer $Suggestion.Installers
Save-WinGetManifest -Manifest $Manifest -Path $VersionDirectory -WhatIf
```

Reuse the suggestion's `Installers` and `Analysis`. Suggestions requiring review are not automatically authored. Without `-InstallerPath`, suggestion generation can download the artifact. Confirm that any supplied local file corresponds to its public URL.

Installer and locale add/set/remove commands return a changed model. `Set-WinGetManifestValue` and `Remove-WinGetManifestValue` address focused model fields through JSON Pointer paths. `-DefaultLocalization` expects a dictionary (a locale tag string is invalid here). Read the returned model after each mutation.

`Save-WinGetManifest` optimizes a copy, validates the model and staged documents, then replaces the complete local version leaf with rollback on replacement failure. `-WhatIf` previews the operation and `-PassThru` returns its result. It does not submit a PR or execute an installer.

The [authoring workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-winget-manifest/references/manifest/model-and-files.md) covers field targets, identity, locales, and evidence. [WinGet.Manifest](../WinGet.Manifest/README.md) owns the model and serializer. The checkout [CLI](../../Utilities/WinGetManifest.ps1) exposes the same authoring operations.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
