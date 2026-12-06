# Installer.CreateInstall

`Test-CreateInstall` checks for a compiled Gentee project in a PE. A valid installer can have no GEA payload. Conversely, `Get-CreateInstallInfo` can report a readable GEA catalog when it cannot decode the program. `ExtractedFiles` lists physical archive entries, while `InstalledFiles` describes compiled group targets where available. Unknown Gentee conditions stay unresolved.

## Extract files

`Expand-CreateInstallInstaller` returns `FileInfo` objects for files written from the GEA catalog (it does not run a simulated installation). Set `-VolumePath` on inspection and extraction if companions are in a separate directory. Missing companions can leave metadata readable but block expansion. Password-protected archives are unsupported. An extraction failure does not roll back files already written.

```powershell
Expand-CreateInstallInstaller -Path ./Setup.exe -DestinationPath ./extracted -Name '*.exe' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/createinstall/workflow.md), and the [focused tests](../../Tests/Installers/CreateInstall.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
