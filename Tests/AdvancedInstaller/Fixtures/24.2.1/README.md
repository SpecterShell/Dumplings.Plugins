# Advanced Installer 24.2.1 fixture

This recipe packages one text file into an embedded-MSI EXE. It creates the project with Caphyon's [documented CLI](https://docs.advancedinstaller.com/command-line.html), saves the AIP and records hashes of the compiler, project, input, and output. Rebuilding should reproduce the layout and contents, not necessarily the exact EXE bytes. The builder can generate new package and bootstrapper IDs.

Run the build only in the approved Windows guest with an authorized Advanced Installer installation. Confirm the VM with the group first. The recipe does not install or activate the builder and does not run the generated setup. To write just the AIC file and text input, omit all three build parameters.

```powershell
pwsh -NoProfile -File ./New-AdvancedInstallerFixture.ps1 -DestinationPath C:\FixtureWork\AI2421 -ApprovedGuestBuild -CompilerPath $env:ADVINST_COM -BuilderMsi C:\FixtureWork\AdvancedInstaller-24.2.1.msi
```

Get the builder MSI from [the versioned Caphyon download](https://storage.advancedupdater.cloud/downloads/24.2.1/advinst.msi). Its [published WinGet pin](https://github.com/microsoft/winget-pkgs/blob/master/manifests/c/Caphyon/AdvancedInstaller/24.2.1/Caphyon.AdvancedInstaller.installer.yaml) is `339962A606722B9458961023288FC899363A5ACD2BC1699E8C49E8E619D757B1`. The recipe checks both the MSI hash and the installed engine version and signature. It does not use account details or license keys.

The compiler places `DumplingsAI2421.exe` in `DumplingsAI2421-SetupFiles` under the project directory. The local regression cache holds the EXE, `build-evidence.json`, AIP, AIC, and text input under `Builders/AdvancedInstaller/24.2.1/ControlledMedia/`. Keep the evaluation build local and do not publish or redistribute it.

The pinned EXE SHA-256 is `259971A54545D4178DFCC5FC9CA04264D8B3143F6303FCA98EF360FBB89A3D71`. It selects one embedded MSI with SHA-256 `D6B1FD941A41F11C51A4B7E1890B14E8CEA813A07A00D695F5421930199A1B37`. The signed engine and saved AIP establish the compiler version. The MSI's Summary Information names the evaluation installer and does not record a builder version. The regression verifies that distinction without launching the EXE or the MSI.
