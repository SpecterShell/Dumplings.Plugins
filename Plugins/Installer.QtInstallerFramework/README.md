# Installer.QtInstallerFramework

This owner exposes `Get-QtInstallerFrameworkInfo` for metadata, `Expand-QtInstallerFramework` for extraction, and registers the `qt-installer-framework` pipeline contribution when selected in `Preset.yaml` (with optional `Defaults.psd1` limits). See [preset loading](../../README.md#loading).

`Get-QtInstallerFrameworkFormatInfo` reports layout evidence for Windows installer media, including standalone DAT files. `Expand-QtInstallerFramework` returns extracted path strings and accepts optional local `-DataPath`, `-RepositoryPath`, and `-PackagePath` inputs. A detected online installer does not imply that payloads are available for extraction.

See the [Qt Installer Framework workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/qt-installer-framework/workflow.md) for analysis and validation.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
