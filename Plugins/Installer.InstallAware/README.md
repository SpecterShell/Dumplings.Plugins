# Installer.InstallAware

The native family probe requires an embedded project entry such as `mia.lib` or a `.mia` file. The direct `Test-InstallAware` command accepts the broader archive evidence used by `Get-InstallAwareInfo`. A generic 7z overlay alone does not confirm the family.

`Get-InstallAwareInfo` reports outer PE identity and archive entries. `NestedInstallerFiles` and `MsiPayloads` list candidates without confirming the executed child or its ARP owner. The reader does not evaluate the project script. Analyze the selected payload separately.

## Extract project files

`Expand-InstallAwareInstaller` returns `FileInfo` objects for selected members of the project archive. It does not unpack a selected nested installer.

```powershell
Expand-InstallAwareInstaller -Path ./MaestroSetup.exe -DestinationPath ./extracted -Name 'mia.lib' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/installaware/workflow.md), and the [focused tests](../../Tests/Installers/InstallAware.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
