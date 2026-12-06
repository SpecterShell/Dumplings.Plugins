# Installer.InstallForge

`Test-InstallForge` checks the compiled `SC.dat` setup identity. `Get-InstallForgeInfo` reports compiled configuration, registry and operation evidence, and the payload catalog when present. Some older media has readable configuration but no extractable payload. Runtime-backed variables remain unresolved.

## Extract files

`Expand-InstallForgeInstaller` returns `FileInfo` objects for selected payload files (excluding configuration-table entries). It skips the `empty.empty` placeholder. A missing payload archive or empty selection raises an error.

```powershell
Expand-InstallForgeInstaller -Path ./Setup.exe -DestinationPath ./extracted -Name '*.exe' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/installforge/workflow.md), and the [focused tests](../../Tests/Installers/InstallForge.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
