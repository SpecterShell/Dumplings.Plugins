# Installer.MicaSetup

`Test-MicaSetupInstaller` checks for a supported managed configuration host and the WPF `publish.7z` stream descriptor. It does not decode the archive body. `Get-MicaSetupInfo` reports supported compiled options and marks unresolved expressions without loading the installer assembly. A corrupt payload can leave structural identity intact while `CanExpand` is false.

## Extract files

`Expand-MicaSetupInstaller` returns `FileInfo` objects. The normal selection includes the configured uninstaller if enabled, present, and matched. `-RawResources` exports WPF stream and byte-array resources instead. A resolved password stays out of public option evidence. A dynamic password blocks both modes.

```powershell
Expand-MicaSetupInstaller -Path ./MicaSetup.exe -DestinationPath ./inspection -RawResources -Name 'resources/setups/publish.7z' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/micasetup/workflow.md), and the [focused tests](../../Tests/Installers/MicaSetup.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
