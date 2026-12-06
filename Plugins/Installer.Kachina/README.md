# Installer.Kachina

`Test-KachinaInstaller` validates the Kachina record stream and configuration. `Get-KachinaInfo` can identify a configuration-only updater without an embedded application payload. It reports available payloads and runtime requirements without fetching remote content. Kachina is separate from [MicaSetup](../Installer.MicaSetup/README.md).

## Extract files

`Expand-KachinaInstaller` returns `FileInfo` objects. For embedded media, installed-mode extraction can also reconstruct updater and uninstaller executables. On configuration-only media, pass `-RawEntries` to export the bounded records under `_kachina/entries` when no installed payload is available.

```powershell
Expand-KachinaInstaller -Path ./BetterGI-Setup.exe -DestinationPath ./inspection -RawEntries -Name 'config.json' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/kachina/workflow.md), and the [focused tests](../../Tests/Installers/Kachina.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
