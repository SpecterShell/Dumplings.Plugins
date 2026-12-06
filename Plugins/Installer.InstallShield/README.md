# Installer.InstallShield

Reads InstallShield launcher, Advanced UI suite, cabinet, and InstallScript media. `Get-InstallShieldInfo` can extract support files to classify a launcher. With no `-DestinationPath`, the direct command uses a sibling `_u` directory. Pass an explicit directory to keep output away from the input.

```powershell
$info = Get-InstallShieldInfo -Path $SetupPath -DestinationPath $OutputDirectory
```

`Expand-InstallShield`, `Expand-InstallShieldInstaller`, and `Expand-InstallShieldCabinet` return the destination directory as a string. Native registry `Inspect` and `Expand` use a temporary output directory when none is supplied and retain it on success. `Selected-Msi` cleans its scratch output and does not return a path into it.

## Optional MSI reading

The EXE-only composition does not require [Installer.MSI](../Installer.MSI/README.md). Load or stage it and its dependencies for full MSI metadata or legacy ISM database inspection. The standalone adapter imports the MSI module when it is staged beside this owner. The direct selected-MSI helper delegates to `Get-MsiInstallerInfo` on Windows without silently selecting a different backend.

The separate `InspectPartial` operation reads the MSI selected by the supported type-4 overlay's root `Setup.ini`. It takes a synchronous `ReadMsi` callback in `Options`, restores a borrowed launcher stream, and requires a nonzero `MaximumSpoolBytes` to decode the selected MSI to disk. The result is provisional base-database evidence, with no transforms or whole-file verification.

See [store loading](../../README.md#loading), the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md), and [InstallShield internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/installshield/overview.md).

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
