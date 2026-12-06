# Installer.InstallMate

`Test-InstallMate` recognizes supported TIZ framing. `Get-InstallMateInfo` reads legacy configuration or package database records when the layout is known. A recognized header can still accompany an unsupported file-record revision. Check `CanExpand` and diagnostics before assuming a payload can be exported. Loader downloads are reported as evidence and are not fetched.

## Check extraction support

`Expand-InstallMateInstaller` streams selected files to the destination and returns `FileInfo` objects. It rejects unmapped file-record revisions without guessing offsets.

```powershell
$Info = Get-InstallMateInfo -Path ./Setup.exe
$Info | Select-Object CanExpand, ExtractedFiles, Diagnostics
```

See [plugin loading](../../README.md#loading), the [family workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/installmate/workflow.md), and the [focused tests](../../Tests/Installers/InstallMate.Tests.ps1). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
