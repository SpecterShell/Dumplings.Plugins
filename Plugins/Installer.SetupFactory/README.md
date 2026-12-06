# Installer.SetupFactory

This owner exposes `Get-SetupFactoryInfo` for metadata, `Expand-SetupFactoryInstaller` for extraction, and registers the `setup-factory` pipeline contribution when selected in `Preset.yaml`. See [preset loading](../../README.md#loading).

`Test-SetupFactory` reports whether the inspection call succeeded. It is not the backend's archive probe. `Expand-SetupFactoryInstaller` returns extracted path strings. It selects installed files by default, or bootstrap records with `-RawEntries`.

See the [Setup Factory workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/setup-factory/workflow.md) for analysis and validation.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
