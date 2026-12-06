# WinGet.Inventory

Read Windows ARP and AppX registrations and compare them with logical WinGet manifests. Select the owner through the [plugin store](../../README.md#loading) on PowerShell 7.4 or later.

```powershell
$Installed = @(Get-WinGetInstalledEntry)
$Matches = Find-WinGetManifestInstalledEntryMatch -Manifest $Manifest -InstalledEntry $Installed
```

`Get-WinGetInstalledARPEntry` and `Get-WinGetInstalledAppXEntry` expose the separate collections. ARP enumeration can include hidden `SystemComponent` rows when requested. `Get-WinGetManifestMatchKey` derives manifest identity keys, while the match result identifies ProductCode, UpgradeCode, PackageFamilyName, or normalized name/publisher matches.

Supply `-InstalledEntry` for captured or synthetic data. Without it, the matcher queries the current Windows installation. `Compare-WinGetInstalledEntrySnapshot` compares captured entries without installing anything. These helpers do not build a WinGet source index or attest that the matched package's installer ran successfully.

Use the [installed-state workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/workflows/installed-state.md) for visible/hidden ARP interpretation and VM evidence. Model normalization belongs to [WinGet.Manifest](../WinGet.Manifest/README.md).

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
