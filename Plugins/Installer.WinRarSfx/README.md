# Installer.WinRarSfx

Reads WinRAR GUI SFX commands and archive members. `Get-WinRarSfxInfo` uses the SFX comment to report `Setup` and `Presetup` behavior as static evidence. It does not run the selected file or infer the inner installer's ARP identity from the outer launcher.

```powershell
[string[]]$paths = Expand-WinRarSfx -Path $SetupPath -Name 'setup.exe' -DestinationPath $OutputDirectory -CollisionAction Error
```

`Expand-WinRarSfx` returns individual file path strings. It stages the embedded RAR for extraction and leaves the exported files for the caller. See the [WinRAR SFX workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/winrar-sfx/workflow.md) for identifying the actual child installer.

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
