# Data.Versioning

This owner registers the `[WinGetVersion]` and `[ChunkVersion]` type accelerators during initialization. It uses [Installer.Toolkit](../Installer.Toolkit/README.md) to load the managed source. Use the [store loader](../../README.md#loading) or standalone export importer so initialization runs. There is no command module or runtime instance to activate.

## Choosing a comparer

Use `[WinGetVersion]` for WinGet ordering. It compares dot-separated parts by their leading UInt64 number and then by case-insensitive suffix, with an unsuffixed part sorting after the same number with a suffix. Oversized numeric prefixes become text. Trailing zero parts do not affect order. It also handles `Unknown`, `Latest`, and approximate forms such as `< 2.0`.

Use `[ChunkVersion]` for task version ordering. It groups on `-`, `+`, and `_` and compares numeric and letter runs within each group. Numeric runs are not limited to UInt64, and text is compared case-insensitively. Unlike SemVer, build metadata can change order. The type rejects empty or whitespace-only versions.

```powershell
$Latest = $ManifestVersions | Sort-Object { [WinGetVersion]$_ } -Bottom 1
```

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE) and the [WinGet attribution](THIRD-PARTY-NOTICES.md).
