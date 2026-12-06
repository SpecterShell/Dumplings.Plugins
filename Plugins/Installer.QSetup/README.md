# Installer.QSetup

The native adapter probes record framing without interpreting `Setup.txt`. The direct `Test-QSetup` command attempts metadata inspection and also recognizes a complete split kernel without its companion. `Get-QSetupInfo` can report metadata from a readable `Setup.txt` even when the record table is incomplete. `CanExpand` describes layout completeness, while `CanExpandAllPayloads` also accounts for missing external files. Neither flag verifies every compressed body.

## Extract files

Pass explicit `-CompanionPath` values for split, spanned, and non-SFX media. `Expand-QSetupInstaller` returns `FileInfo` objects. `-RawRecords` writes decoded bodies from the requested physical layer without following a nested wrapper. Use the original inputs for extraction because inspection clears record paths that referred to temporary reconstructed media.

```powershell
Expand-QSetupInstaller -Path ./Setup.exe -DestinationPath ./extracted -Name '*.exe' -CollisionAction Error
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/qsetup/workflow.md), and the [focused tests](../../Tests/Installers/QSetup.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
