# Dumplings.Plugins

Dumplings.Plugins provides the task providers, WinGet tools, and static installer parsers used by [Dumplings](https://github.com/SpecterShell/Dumplings). Plugins use the same `Plugin.psd1` layout in the checkout and in standalone exports.

## Loading

Use PowerShell 7.4 or later. Windows-specific commands and external dependencies are documented by their plugins. For a Dumplings host, register the checkout as a `core:plugin-store` in `Preset.yaml` and select the owners you need. Store paths are relative to the preset. Use `config` and `bind` for runtime instances that declare those options. A dependency loads code but does not activate an instance.

To load a trusted preset without starting tasks, use a local [Dumplings.Core checkout](https://github.com/SpecterShell/Dumplings.Core) and the host's pinned [PowerShell modules](https://github.com/SpecterShell/Dumplings/blob/HEAD/PowerShellModules.psd1). From this repository:

```powershell
./Utilities/Import-CheckoutPlugins.ps1 -PresetPath ../MyAutomation/Preset.yaml -CorePath ../Dumplings.Core
```

The checkout loader imports selected modules and initializers, then activates configured instances without running task hooks. See [plugin loading](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/plugin-loading.md) for preset examples, runtime cleanup, and command-only loading.

## Standalone exports

From this repository, build a ZIP of a parser and its declared dependencies without bundling Core. The destination must not exist, and its parent must already exist.

```powershell
./Utilities/Export-InstallerPluginArchive.ps1 -Plugin Installer.Burn -Destination ../Burn.zip -CorePath ../Dumplings.Core
```

The utility uses Core's exporter and returns a `FileInfo` for the ZIP. Core is needed to build this archive, though importing the Burn commands afterward does not require it. After extraction, open a fresh shell at the export root:

```powershell
. ./Import-Plugins.ps1 -Plugin Installer.Burn
Get-PEArchitectureInfo -Path (Join-Path $PSHOME 'pwsh.exe')
```

This reads local PE metadata without running the executable. The export importer loads modules and initializers. It does not apply preset settings, run hooks, or register family instances. For a manual family registry, use the [native family entry point](Plugins/Installer.Toolkit/Libraries/NativeFamily/README.md) directly; the store's `Plugin.psd1` does not expose one.

For a directory export, use Core's `Export-DumplingsPluginStore`. `-IncludeDevelopment` retains owner tests and tools. `-IncludeCore` bundles the Core host, which the generated importer can load with `-Runtime`. That flag makes Core commands available without activating instances. Use a preset to activate configured services.

## Plugin guide

Core boots through the `Activation = 'Host'` plugins ([Host.Environment](Plugins/Host.Environment/README.md), [Host.Preferences](Plugins/Host.Preferences/README.md), [Host.Secrets](Plugins/Host.Secrets/README.md), [Host.Logging](Plugins/Host.Logging/README.md), [Host.MemoryProfiler](Plugins/Host.MemoryProfiler/README.md), [Host.Telemetry](Plugins/Host.Telemetry/README.md), and [Runner.TaskLoop](Plugins/Runner.TaskLoop/README.md)) and runs tasks through the registered providers. [Task.Package](Plugins/Task.Package/README.md) and [Task.Simple](Plugins/Task.Simple/README.md) supply the contexts using [Task.Base](Plugins/Task.Base/README.md). [Task.Commands](Plugins/Task.Commands/README.md) supplies state and effect commands. [Browser.Common](Plugins/Browser.Common/README.md) owns the shared browser lease hook and `WebDriverLeasePool` broker used by [Browser.WebDriver](Plugins/Browser.WebDriver/README.md) and [Browser.Playwright](Plugins/Browser.Playwright/README.md). [Messaging.Core](Plugins/Messaging.Core/README.md) owns queues and formatting, with separate [Telegram](Plugins/Messaging.Telegram/README.md) and [Matrix](Plugins/Messaging.Matrix/README.md) transports. User-facing commands across `Installer.Toolkit`, `WinGet.*`, `Task.Commands`, and `Installer.MSI` provide cold-safe `[ArgumentCompleter]` tab completion, and `Data.*`, `WinGet.Manifest`, `WinGet.Update`, and `Task.Commands` use compiled C# hot-path engines. See the [task authoring guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/SKILL.md) for scoped task configuration and dry runs.

[WinGet.Manifest](Plugins/WinGet.Manifest/README.md) owns `Read-WinGetManifest`, serialization, and offline validation. [WinGet.Authoring](Plugins/WinGet.Authoring/README.md) edits models and saves local manifest sets, while [WinGet.Update](Plugins/WinGet.Update/README.md) projects release state onto a baseline. The Dumplings host preset still uses [WinGet.Submission](Plugins/WinGet.Submission/README.md). The [local repository](Plugins/WinGet.Repository.Local/README.md), [GitHub repository](Plugins/WinGet.Repository.GitHub/README.md), [read chain](Plugins/WinGet.Repository.ReadChain/README.md), and [publication](Plugins/WinGet.Publication/README.md) services are opt-in and selected through bindings. See the [manifest authoring guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-winget-manifest/SKILL.md).

[Installer.Toolkit](Plugins/Installer.Toolkit/README.md) provides shared parser infrastructure and the `installer.pipeline` service (`WinGet.Analysis` dispatches through `installer.pipeline`, and enabled parser plugins register themselves via `$Context.Effect(...)`). Select optional GPL family backends explicitly in `Preset.yaml` (`Installer.AdvancedInstaller`, `Installer.Inno`, `Installer.NSIS`, `Installer.QtInstallerFramework`, and `Installer.SetupFactory` are single-owner plugins). [Installer.MSI](Plugins/Installer.MSI/README.md) owns the database commands, provides `installer.msi`, and registers the `msi` pipeline contribution (`Reader: Native | Managed` in `Defaults.psd1`). See the [installer analysis guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/SKILL.md) for family entry points and VM validation. Do not run unknown installers on the host.

See the [plugin layout](docs/plugin-layout.md) for descriptor and export conventions, [browse the owners](Plugins/README.md), or consult the [shared helpers guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/SKILL.md).

## Tests

Run the standalone family smoke check without a Core checkout. It checks explicit family loading and negative probes; full format coverage lives in Pester. Omit `-ParsersOnly` and pass `-PresetPath` and `-CorePath` to check a host composition.

```powershell
pwsh -NoProfile -File ./Utilities/Test-PluginCheckout.ps1 -ParsersOnly
```

Use Pester for the [store suites](Tests/) and owner tests under `Plugins/<id>/Tests`. The Dumplings host's [regression runner](https://github.com/SpecterShell/Dumplings/blob/HEAD/Utilities/Testing/Invoke-Regression.ps1) discovers both. Fixture helpers honor `DUMPLINGS_TEST_OFFLINE=1` and `DUMPLINGS_TEST_FIXTURE_ROOT`. By default, the fixture cache is `Dumplings-TestFixtures` beside the enclosing Dumplings checkout, or beside this checkout when standalone.

## License

The store defaults to [Apache License 2.0](LICENSE). File-specific terms and third-party licenses still apply, including GPL terms for the marked parser backends. Exports retain owner source and legal files. They do not relicense those owners. Before redistribution, check the owner's license and notices, the store's [NOTICE](NOTICE) and [third-party notices](THIRD-PARTY-NOTICES.md), and the [installer license reference](Licenses/Installers/README.md).
