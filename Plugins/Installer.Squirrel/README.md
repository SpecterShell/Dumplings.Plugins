# Installer.Squirrel

Reads Squirrel.Windows, Clowd.Squirrel, and Velopack package evidence. `Get-SquirrelInfo` can recover package metadata from a generic ZIP route without proving a setup launcher or its switches. Use `-RequireSetupLauncher` or `Test-SquirrelSetupLauncher` when you need the stricter launcher evidence used by the family registry.

```powershell
$info = Get-SquirrelInfo -Path $SetupPath -RequireSetupLauncher
```

The registry has no expansion operation for this family. `ConvertFrom-SquirrelReleases` remains a compatibility export for text supplied by the caller. Its implementation and the separate HTTP feed provider belong to [Source.SquirrelReleases](../Source.SquirrelReleases/README.md). See [Squirrel and Velopack internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/squirrel/overview.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
