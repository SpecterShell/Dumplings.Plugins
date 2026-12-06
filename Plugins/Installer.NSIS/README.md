# Installer.NSIS

This owner exposes `Get-NSISInfo` for metadata, `Expand-NSISInstaller` for extraction, and registers the `nsis` pipeline contribution when selected in `Preset.yaml` (with optional `Defaults.psd1` limits). See [preset loading](../../README.md#loading).

Use `Get-NSISFormatInfo` for format evidence and `Get-NSISInstallerSwitchInfo` for static switch evidence. `Get-NSISInfo` can take `-Architecture`, `-Scope` and simulated environment, command line, or filesystem inputs. The result is scenario-based evidence and does not represent an observed installation. `Expand-NSISInstaller` returns `FileInfo` objects.

See the [NSIS workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/nsis/workflow.md) for analysis and validation.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
