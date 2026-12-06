# Installer.MSIX

Reads MSIX and AppX package or bundle metadata. Use `Get-MSIXInfo -Path` for local installer projection. Use `Get-MSIXTopLevelInfo -Stream` for the outer manifest and optional signature-part hash only. Its `-Uri` form requires [WinGet.Download](../WinGet.Download/README.md), closes the range stream it opens, and never falls back to a full download.

```powershell
$partial = Get-MSIXBundlePackagePartialInfo -Path $BundlePath -Architecture arm64 -IncludePackageSignature
```

`Get-MSIXPartialInfo` reads outer fields. The separate bundle command selects one exact authored architecture from stored application members, with no inferred architecture fallback. Both restore and leave open a borrowed seekable stream. Check `Status` before using `Metadata`. Hashing a signature part does not verify the signature or the whole package. The native family registers outer partial inspection only (leaving extraction and nested bundle selection to separate commands). See [MSIX/AppX internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/msix-appx/overview.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
