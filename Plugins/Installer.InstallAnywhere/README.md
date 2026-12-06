# Installer.InstallAnywhere

Reads InstallAnywhere media with a validated outer ZIP and nested project metadata. `Get-InstallAnywhereInfo` projects compiled identity, ARP, actions, and rules. `Get-InstallAnywhereActionEligibility` evaluates supported rules against an explicit `-PlatformName`, leaving target-state rules unknown without testing the host.

```powershell
$info = Get-InstallAnywhereInfo -Path $SetupPath
$eligibility = Get-InstallAnywhereActionEligibility -Info $info -PlatformName 'Windows 11'
```

`Expand-InstallAnywhereInstaller` returns `FileInfo` objects for selected outer ZIP members. This exposes packaged files and does not represent the file tree that installation would create. See [InstallAnywhere internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/installanywhere/overview.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
