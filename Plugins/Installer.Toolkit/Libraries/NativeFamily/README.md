# Standalone Dumplings installer parser

Keep the selected owner and its transitive `Plugin.psd1` dependencies as siblings under `Plugins`. See the [store layout and export guide](../../../../docs/plugin-layout.md). For this Wise example, run from the store root on Windows with PowerShell 7.4 or later and set `$InstallerPath` to a local Wise installer. Pass the family's native module manifest (avoiding its store descriptor).

```powershell
Import-Module ./Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1
$family = Import-InstallerFamilyPlugin -Path ./Plugins/Installer.Wise/Installer.Wise.psd1
$registry = New-InstallerFamilyRegistry -Plugin $family
$info = Invoke-InstallerFamilyOperation -Registry $registry -Family $family.Id -Operation Inspect -Path $InstallerPath
$info | Select-Object Family, Applicability, DiagnosticKind, DiagnosticMessage, Result
```

This creates an explicit registry without activating a preset. For a manifest that declares capabilities in `PrivateData.DumplingsInstallerPlugin.Requires`, supply them by name with `Import-InstallerFamilyPlugin -Service`. Check `$family.Operations.Keys` for operations such as `Expand`, and `$family.PartialInspection` for `InspectPartial`. See the [Toolkit registry contract](../../README.md#registry-dispatch) for result envelopes and the family README for native options and output ownership.

The [sibling-layout tests](../../../../Tests/Installers/InstallerFamilySiblingLayout.Tests.ps1) check copied owner trees without packaging. Real-media cases use the durable fixture cache and skip absent fixtures.

Manifest-driven adapters list their commands and support modules under `PrivateData.NativeParser`. Each native command runs in a fresh PowerShell runspace in the caller's process. This isolates session state without isolating process privileges. Load only trusted modules.

For a manifest-driven adapter, `NativeParser.ShareDefaultTypeTable = $true` reuses PowerShell's default type metadata within that adapter. Omit the setting for parsers that install or modify type data. Before opting in another family, compare its probe, inspection and any supported extraction against real fixtures. Variables, modules and error history remain private to each call.
