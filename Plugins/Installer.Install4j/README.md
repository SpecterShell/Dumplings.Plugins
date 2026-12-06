# Installer.Install4j

Reads install4j Windows launcher, startup, and configuration evidence. `Test-Install4jInstaller` can also recognize standalone configuration or evidence-only media. The native family probe requires a PE and structural launcher or ContentCollector evidence. Use `Get-Install4jFormatInfo` to distinguish family recognition from selection of a supported descriptor.

```powershell
[string]$directory = Expand-Install4jInstaller -Path $SetupPath -Name 'i4jparams.conf' -DestinationPath $OutputDirectory -CollisionAction Error
```

The extractor returns the destination directory as a string, even when it chooses a temporary directory. The caller owns that output. A ContentCollector table without a descriptor can supply direct entries but does not enable nested payload decoding. See [supported routes and scratch handling](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/install4j/parser-implementation.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
