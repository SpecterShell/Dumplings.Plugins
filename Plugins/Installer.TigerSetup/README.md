# Installer.TigerSetup

Reads Tiger Setup metadata and evaluates authored scope and option arguments without executing them. Use `Get-TigerSetupInfo` with `-Scope`, `-Option`, or `-CommandLine` to review scenario-specific identity and effects. A generated uninstaller is not an extractable application package.

```powershell
$info = Get-TigerSetupInfo -Path $SetupPath -Scope user
```

`Expand-TigerSetupInstaller` returns `FileInfo` objects. `-RawEntries` exposes engine or metadata bytes (without reconstructing installed files). To request uninstaller reconstruction with `-IncludeUninstaller`, pass an explicit supported `-Scope`. The output byte limit is `-MaximumBytes`. See the [Tiger Setup workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/tiger-setup/workflow.md) for compiled evidence and its runtime limits.

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
