# Installer.IExpress

`Get-IExpressInfo` reads WExtract command resources and cabinet catalogs. Use `Commands` and `ExecutedPayloads` to identify the configured child. `NestedFiles` lists catalog entries, so an MSI in that list is not necessarily launched or responsible for ARP.

The native family probe checks WExtract identity and a bounded cabinet header without unpacking it. The direct `Test-IExpress` command attempts full inspection instead.

## Extract files

`Expand-IExpressInstaller` returns output path strings. It stages the embedded cabinets temporarily and applies `-MaximumExpandedBytes` per cabinet export (ignoring the combined wrapper total). Cabinet handling uses [Installer.Toolkit](../Installer.Toolkit/README.md).

```powershell
$Paths = Expand-IExpressInstaller -Path ./NM34_x64.exe -DestinationPath ./extracted -Name 'nmsetup.vbs' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/iexpress/workflow.md), and the [focused tests](../../Tests/Installers/IExpress.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
