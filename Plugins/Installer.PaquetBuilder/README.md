# Installer.PaquetBuilder

`Test-PaquetBuilder` checks a supported package or runtime layout. `Get-PaquetBuilderInfo` separates `PayloadFiles` and `RuntimeFiles` from recovered project metadata. Structural recognition does not establish that the script can be decoded or that the archive contains the selected ARP owner. When supported, nested MSI inspection uses the Windows reader in [Installer.MSI](../Installer.MSI/README.md).

## Extract files

`Expand-PaquetBuilderInstaller` returns `FileInfo` objects. `-ArchiveKind Payload` is the default. Choose `Runtime` to recover the engine or `All` to place the two selections under separate `Payload` and `Runtime` folders. A runtime-only route can still be recognized even when payload extraction is unsupported.

```powershell
Expand-PaquetBuilderInstaller -Path ./Setup.exe -DestinationPath ./inspection -ArchiveKind Runtime -Name 'ENG.exe' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/paquet-builder/workflow.md), and the [focused tests](../../Tests/Installers/PaquetBuilder.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
