# Tauri executable inspection

`Provider.Tauri` inspects the Tauri application PE without running it. It is not an installer parser. For a public static updater feed, use [Source.TauriUpdater](../Source.TauriUpdater/README.md) instead.

`Test-TauriExecutable` checks for supported asset-map or framework marker evidence. `Get-TauriExecutableInfo` returns PE metadata, bundle and asset evidence, and unresolved fields. A marker-only application can be identified without any extractable assets. Inspect `CanExpand` before extracting. Extraction requires supported generated maps with a single encoding, either Brotli or supported raw bytes.

```powershell
$Info = Get-TauriExecutableInfo -Path $ApplicationExe
$Info.CanExpand
```

`Expand-TauriExecutable` writes selected assets and returns the files it wrote. Use `-Name` to filter and `-DestinationPath` to choose the extraction root. Omission creates a temporary directory. `-MaximumExpandedBytes` bounds cumulative output (2 GiB by default), and `-CollisionAction` defaults to `Prompt`. The scanner does not make an installer type or updater compatibility claim.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE) and the [Tauri references](THIRD-PARTY-NOTICES.md).
