# Installer.SevenZipSfx

Reads 7-Zip SFX executables with a validated configuration and embedded archive. `Get-SevenZipSfxInfo` reports configured commands and archive members. A command record shows what the wrapper can launch; it does not establish runtime selection or the visible uninstall entry.

```powershell
[string[]]$paths = Expand-SevenZipSfx -Path $SetupPath -Name 'setup.exe' -DestinationPath $OutputDirectory -CollisionAction Error
```

`Expand-SevenZipSfx` returns individual file path strings (without returning a destination directory or `FileInfo` objects). It closes the archive range it opens and leaves the exported files for the caller. See [7-Zip SFX internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/7z-sfx/overview.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
