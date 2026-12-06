# Installer.Burn

Reads WiX Burn bundle registration, scope evidence, and attached payloads. `Get-BurnInfo` reports the bundle identity without resolving the ProductCode of a chained MSI. `Expand-BurnInstaller` selects embedded files by logical name or wildcard and returns `FileInfo` objects. It does not fetch external payloads or detached cabinets.

```powershell
$bundle = Get-BurnInfo -Path $InstallerPath
```

## Partial MSI and cabinet ownership

`Get-BurnPartialMsiInfo` reads the exact authored `-ContainerId` and `-PayloadId`. Supply a synchronous `-ReadMsi` callback, such as the [MSI partial reader](../Installer.MSI/README.md#read-a-database), and opt into decoded MSI spooling with `-MaximumSpoolBytes`. The result is base-database evidence and does not represent a transformed MSI, integrity check, or outer-family match. A borrowed `-Stream` is restored and left open.

On Windows, `Get-BurnUXPayload` returns DTF `CabFileInfo` entries backed by a live on-disk cabinet. For `-Path`, remove the cabinet at an entry's `Cabinet.FullName` only after closing its readers. With `-StubPath`, the cabinet remains caller-owned. See [cabinet backends](../Installer.Toolkit/README.md#cabinet-and-archive-ownership) and [Burn internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/burn/overview.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
