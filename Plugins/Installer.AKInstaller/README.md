# Installer.AKInstaller

`Test-AKInstaller` recognizes supported native archives, AKInstallerMSI wrappers, and directly embedded MSI databases with AKInstallerMSI builder identity. An MSI-wrapper match does not establish which database runs. `Get-AKInstallerInfo` reads native project and registry evidence or selects the configured nested MSI. Nested MSI inspection uses the Windows reader from [Installer.MSI](../Installer.MSI/README.md).

## Extract files

`Expand-AKInstaller` returns one object with `Files`, `ExpandedBytes`, and `EntryCount`. `Files` contains the caller-owned `FileInfo` outputs. `EntryCount` includes selected entries skipped on collision. The normal catalog uses installed or configured names. `-RawEntries` exports physical entries under `_akinstaller`. A directly embedded database is selected as `embedded.msi`.

```powershell
$Export = Expand-AKInstaller -Path ./regipay-setup.exe -DestinationPath ./extracted -Name '*.msi' -CollisionAction Error
$Export.Files
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/akinstaller/workflow.md), and the [focused tests](../../Tests/Installers/AKInstaller.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
