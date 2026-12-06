# Installer.ActualInstaller

`Test-ActualInstaller` checks for a supported package layout. `Get-ActualInstallerInfo` reads the compiled setup and operation records, including metadata-only setup EXEs. For a setup that declares external data, pass the corresponding file as `-CompanionFile` to inspect its payload catalog. Conditional operations and helper templates do not by themselves prove final installed files.

## Extract files

`Expand-ActualInstallerInstaller` returns `FileInfo` objects for the files it writes. Normal extraction uses mapped payload paths and requires the declared companion for split media. `-RawEntries` copies embedded containers, while `-MetadataEntries` exports the individual metadata files. These two modes are mutually exclusive and neither takes `-CompanionFile`.

```powershell
Expand-ActualInstallerInstaller -Path ./Setup.exe -CompanionFile ./payload.7z -DestinationPath ./extracted -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/actual-installer/workflow.md), and the [focused tests](../../Tests/Installers/ActualInstaller.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
