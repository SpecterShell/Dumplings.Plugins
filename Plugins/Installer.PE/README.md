# PE analysis

Reads PE dependency evidence without executing the binary. `Get-PEDependencyInfo` examines direct and delay imports and .NET runtime metadata. Pass known DLLs or sidecars with `-RelatedFile` to include them in the analysis. Review `RecommendedPackageDependencies` and `Diagnostics` together. Import and framework evidence can suggest dependencies but does not prove what the target machine needs.

```powershell
$info = Get-PEDependencyInfo -Path $ProgramPath -RelatedFile $RuntimeConfigPath
```

`Get-PEDotNetBundleInfo` reads .NET single-file bundle metadata. Basic layout, architecture, and partial resource reads, including `Get-PEArchitectureInfo`, belong to [Installer.Toolkit](../Installer.Toolkit/README.md). See [store loading](../../README.md#loading) and the [portable installer workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/portable/workflow.md).

The implementation is licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
