# Installer.Wise

Reads WiseScript overlays and Wise MSI launchers. `Get-WiseInfo` can identify a checksummed legacy overlay even when its script model is unsupported. A script payload catalog is not proof that each action runs or that a custom uninstall row is visible.

```powershell
$msi = Expand-WiseInstaller -Path $SetupPath -DestinationPath $MsiOutputPath -CollisionAction Error
```

The extractor returns a single MSI `FileInfo` from a validated direct or selected nested MSI (without extracting a general WiseScript file tree). `-DestinationPath` names the output file. `Get-WisePartialMsiInfo` provides a byte range only for direct, uncompressed `.WISE` MSI data. `Status: Supported` describes the range and does not guarantee that the MSI reader completed. Compressed WiseScript routes report `NoDirectMsiRange`. The direct partial helper is not a registered family-level partial operation. See [Wise internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/wise/overview.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
