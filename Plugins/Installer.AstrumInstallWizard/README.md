# Installer.AstrumInstallWizard

`Test-AstrumInstallWizard` recognizes supported single-file, tiny, and spanned setups by validating the logical catalog. `Get-AstrumInstallWizardInfo` reads configuration, registry, and payload evidence. Earlier option layouts and unassigned operation fields can remain opaque even when detection succeeds. Pass the same explicit, physically ordered `-CompanionFile` list to each command when inspecting spanned media.

## Extract files

`Expand-AstrumInstallWizard` returns `FileInfo` objects for written payloads. With no `-Name` filter, it also copies the footer-referenced uninstaller if its installed path resolves. `-RawEntries` adds configuration, descriptors, and other raw ranges under `_astrum`. Tiny and spanned backing files are parser-owned and separate from the files written to your destination.

```powershell
Expand-AstrumInstallWizard -Path ./Setup.exe -DestinationPath ./extracted -Name '*.exe' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/astrum-installwizard/workflow.md), and the [focused tests](../../Tests/Installers/AstrumInstallWizard.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
