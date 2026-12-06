# Installer.AdvancedInstaller

Use `Get-AdvancedInstallerInfo` for bootstrapper metadata and `Get-AdvancedInstallerFormatInfo` for layout evidence. `Expand-AdvancedInstaller` extracts selected payloads and returns the destination directory path, even for one file.

Select this owner in `Preset.yaml` to register the `advanced-installer` pipeline contribution and bind `installer.msi` to [Installer.MSI](../Installer.MSI/README.md). This owner takes no configuration and uses `installer.msi` for its `Selected-Msi` operation.

`Get-AdvancedInstallerMsiInfo` reads the selected MSI with the native Windows database reader. The service closes the database and removes its temporary extraction directory, so the result's `Path` is not a retained file. Use `-Architecture` when the bootstrapper selects different MSI paths by host architecture. `Get-AdvancedInstallerPartialMsiInfo` instead reads a supported embedded MSI range without extracting it. Its default reader is `Get-MsiPartialInfo`. Supply `-ReadMsi` for a synchronous callback taking `Stream`, `Offset`, and `Length` and returning detached metadata.

See the [Advanced Installer workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/advanced-installer/workflow.md) for payload selection and validation.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
