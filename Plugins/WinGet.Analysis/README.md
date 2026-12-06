# WinGet.Analysis

Analyze local installer evidence and project WinGet suggestions without executing the file. Select the owner through the [plugin store](../../README.md#loading) on PowerShell 7.4 or later.

```powershell
$Analysis = Get-WinGetInstallerAnalysis -Path $InstallerPath
$Analysis.ParserResults
$Analysis.SuggestedManifestFields
$Analysis.SuggestedManifestVariants
```

`Get-InstallerAnalysis` returns the provider-neutral evidence. `Get-WinGetInstallerAnalysis` adds WinGet field and variant suggestions. Review successful parser results separately from routing hints, diagnostics, and unsupported evidence. A suggestion is not an authored manifest or proof of unattended installation.

`WinGet.Analysis` dispatches through the `installer.pipeline` service provided by [Installer.Toolkit](../Installer.Toolkit/README.md) (`ScanBytes` defaults to `Defaults.psd1`). Enabled parser plugins contribute their descriptors via Cordis `$Context.Effect(...)` when selected in `Preset.yaml`. Optional GPL parsers (`Installer.AdvancedInstaller`, `Installer.Inno`, `Installer.NSIS`, `Installer.QtInstallerFramework`, and `Installer.SetupFactory`) are single-owner plugins and stay inactive unless selected explicitly.

Use [WinGet.Analysis.Partial](../WinGet.Analysis.Partial/README.md) for explicitly budgeted stream inspection. Full authoring workflows and family-specific interpretation belong in the [installer skill](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/SKILL.md). Source-backed metadata does not replace VM validation.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
