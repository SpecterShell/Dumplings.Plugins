# Installer.ZeroInstall

Reads Zero Install bootstrappers, local content and supplied feed XML. `Get-ZeroInstallInfo` can combine the launcher with `-FeedContent` or `-ContentDirectoryPath`. `ConvertFrom-ZeroInstallFeed` parses provided XML but does not fetch the feed, resolve trust, or select an implementation for the target machine.

```powershell
$info = Get-ZeroInstallInfo -Path $SetupPath -FeedContent $FeedXml
```

`Expand-ZeroInstallInstaller` returns written `FileInfo` objects for selected resources or local content. For a specific feed implementation, `Expand-ZeroInstallImplementation` uses caller-supplied retrieval sources and returns a result with files and digest evidence. Manifest digest checks apply to the reconstructed implementation and are separate from the outer setup's hash or signature. See [Zero Install internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/zero-install/overview.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
