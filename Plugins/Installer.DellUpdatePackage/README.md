# Installer.DellUpdatePackage

`Test-DellUpdatePackage` checks structural Dell Update Package identity and the MUP configuration. `Get-DellUpdatePackageInfo` reads inventory and configured execution separately from any ARP identity recovered from the selected installer. `-CommandLine` supplies a virtual invocation for static passthrough analysis. It does not launch the wrapper.

The native family adapter uses `Get-DellUpdatePackageStandaloneInfo`. It can inspect a directly selected MSI through the Windows reader in [Installer.MSI](../Installer.MSI/README.md), but does not recursively analyze selected EXEs. For host-backed nested analysis, use [WinGet.Analysis](../WinGet.Analysis/README.md).

## Inspect and extract

```powershell
$Info = Get-DellUpdatePackageInfo -Path ./Dell-Update.exe -SkipNestedAnalysis
$Info | Select-Object Configuration, CommandBehavior, PayloadFiles
```

`Expand-DellUpdatePackage` returns `FileInfo` objects from the selected archive catalog without recursively expanding the configured installer. Direct callers using `Test-DellUpdatePackage -PassThru` own the returned context. Keep it open if passing it as `-AnalysisContext`, then release its `ArchiveContext` with `Close-InstallerArchiveRange` in `finally`.

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/dell-update-package/workflow.md), and the [focused tests](../../Tests/Installers/DellUpdatePackage.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
