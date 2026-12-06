# Installer.InstallBuilder

`Get-InstallBuilderInfo` can recover project metadata even where `Test-InstallBuilder` rejects the file. Detection requires a PE with a validated Metakit or CookFS layout. The result separates packaged paths from default, conditional, and excluded payloads. Computed rules that the reader cannot evaluate remain evidence (they do not establish installed state).

## Recover the compiled project

`Expand-InstallBuilderInstaller` returns `FileInfo` objects. Select `project.xml` to recover the project without requesting the application payload. Supported CookFS and Metakit files can be extracted at their compiled paths. Encrypted or unsupported CookFS compression cannot be expanded by this command even when project metadata is readable.

```powershell
Expand-InstallBuilderInstaller -Path ./Setup.exe -DestinationPath ./inspection -Name 'project.xml' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/installbuilder/workflow.md), and the [focused tests](../../Tests/Installers/InstallBuilder.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
