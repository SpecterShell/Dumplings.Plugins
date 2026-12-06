# Installer.Inno

This owner exposes `Get-InnoInfo` for metadata, `Expand-InnoInstaller` for extraction, and registers the `inno` pipeline contribution when selected in `Preset.yaml`. See [preset loading](../../README.md#loading).

`Get-InnoFormatInfo` returns layout and edition evidence. `Get-InnoPascalScriptInfo` reads compiled script statically and can include bounded disassembly. `Expand-InnoInstaller` returns `FileInfo` objects. Use `-Name` and `-Language` to select files and `-DiskSourcePath` for local split media.

See the [Inno Setup workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/inno/workflow.md) for analysis and validation.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
