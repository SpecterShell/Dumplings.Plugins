# Installer.DotNetInstaller

`Test-DotNetInstaller` checks the configuration without staging cabinet payloads. `Get-DotNetInstallerInfo` resolves configured execution routes and can read the selected nested MSI through the Windows reader in [Installer.MSI](../Installer.MSI/README.md). Use `-ConfigurationPath` for a local primary XML override, `-ReferencedConfigurationPath` for local reference XML, and `-CompanionPath` for supplied payload files. Unresolved references and download actions are reported without fetching remote files.

## Extract files

`Expand-DotNetInstaller` accepts the same local inputs and returns output paths as strings. It expands the selected files from the cabinet sets and copies matching supplied payloads without running them. Cabinet staging is temporary. Linked cabinet sets require the [Windows cabinet backend](../Installer.Toolkit/README.md).

```powershell
$Paths = Expand-DotNetInstaller -Path ./Setup.exe -DestinationPath ./extracted -Name '*.msi' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/dotnetinstaller/workflow.md), and the [focused tests](../../Tests/Installers/DotNetInstaller.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
