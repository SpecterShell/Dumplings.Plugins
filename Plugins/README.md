# Plugins

Each directory owns one plugin. Owners use the same `Plugin.psd1` descriptor and keep their paths in a checkout or standalone export.

The [layout guide](../docs/plugin-layout.md) defines the fields and directory conventions. The [migration record](../docs/plugin-layout-migration.md) lists the qualification checks.

## Loading

Register the store in `Preset.yaml`, then select plugins by name. Core resolves their `Dependencies` before importing their declared command modules. Copying a store into `Modules` does not activate it.

`Modules` lists implementation modules in import order. `Initialize.ps1` provides explicit runspace setup where needed. `Runtime.ps1` supplies service behavior and Cordis lifecycle hooks (`$Context.On(...)`), with defaults and schema validation in separate files. Keep public commands in one implementation module so help and completion remain intact. Heavy optional plugins (41 `Installer.*` and `Source.*` owners) set `Activation = 'Lazy'` so workers defer loading their `Modules` until first use.

From a Dumplings host, export selected owners and their dependencies to a new directory:

```powershell
./Utilities/Testing/New-DumplingsPluginStage.ps1 -Plugin Data.Conversion,Network.GitHub,Credentials.Token -Destination ./Sandbox/PluginStore
. ./Sandbox/PluginStore/Import-Plugins.ps1
```

The exported importer loads commands without activating instances or running hooks. Add `-IncludeCore` during export when the consumer needs preset-driven activation. There is no generated index, separate packaging recipe or file remapping.

## Sources and services

Source plugins keep reader and validator declarations in `Assets/Data/Source.psd1`. Their declared `RunnerStarting` hook registers the provider. Those private declarations do not replace the common plugin descriptor.

Runtime factories declare provided and required capabilities. Core supplies identity, defaults and configured bindings before activation. An installation dependency makes code available. A service binding chooses a provider instance. Task ordering uses `DependsOn` in the task configuration.

## Installer families

`Installer.Toolkit` owns shared binary, archive, PE and family-registry mechanics. Family plugins own their parser code and assets. Managed sources live under `Source/Managed`, native decoder sources under `Source/Native`, and runtime binaries or data under `Assets`.

A standard PowerShell family manifest exposes the independent factory. A configured `Runtime.ps1` registers that factory into `Installer.Toolkit`'s `installer.pipeline` service via `$Context.Effect(...)`. Installing an optional family does not activate it. GPL families require explicit preset selection or an explicit standalone import.

`Installer.MSI` owns database readers, extraction, the `installer.msi` capability, and the `msi` pipeline contribution (`Reader: Native | Managed`). `Installer.AdvancedInstaller` binds `installer.msi` from `Installer.MSI`.

## Distribution

Exports copy complete owner directories with their source and legal material. They preserve file-specific licenses. See the [store notices](../THIRD-PARTY-NOTICES.md), shared [installer license reference](../Licenses/Installers/README.md), and each owner's notices before redistribution.

Toolkit includes the pinned WiX corresponding-source archive for its cabinet assemblies and MSI's database assemblies. Shared assemblies retain their own terms. An owner export contains the selected plugins with their original per-file licenses.
