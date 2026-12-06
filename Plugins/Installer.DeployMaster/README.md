# Installer.DeployMaster

`Test-DeployMaster` attempts full inspection. `Get-DeployMasterInfo` distinguishes classic BZip2 media from locator-based packages. Classic media can yield identity, catalog, and registration evidence while leaving prerequisites or completion actions unresolved. For locator media, `BuiltInRegistrationVariants` tracks the normal-install candidates by scope and architecture. Portable-only mode suppresses that registration.

## Extract files

`Expand-DeployMasterInstaller` returns `FileInfo` objects. Without `-Name` it exports the available `Runtime` cores, `Metadata` records, and `Payload` files. This is the physical package layout (not an installed directory tree). Extraction does not roll back earlier outputs on failure.

```powershell
Expand-DeployMasterInstaller -Path ./SetupDeployMasterDemo.exe -DestinationPath ./extracted -Name 'Payload/*' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/deploymaster/workflow.md), and the [focused tests](../../Tests/Installers/DeployMaster.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
