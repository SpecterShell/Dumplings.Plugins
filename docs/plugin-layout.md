# Plugin layout

Every plugin owner in `Modules/Dumplings.Plugins/Plugins/` uses this descriptor layout in the checkout and in exports.

## Ownership

A plugin owns a capability, a selectable implementation, or a resource lifecycle. Its directory name and descriptor `Id` must match exactly. Installer family IDs such as `nsis` and preset instance IDs have their own meaning.

Source providers, credentials, task contexts, transports and installer families define their own contracts in modules and runtime services. The store descriptor describes how to load the owner.

Keep shared mechanics in a dependency with a named owner, such as `Installer.Toolkit`. A helper file does not need its own plugin. Do not put implementation files in an unowned `Shared` directory.

## Directory tree

```text
Plugins/<PluginId>/
+-- Plugin.psd1                 data-only identity and load declarations
+-- <PluginId>.psm1             command implementation, when needed
+-- Initialize.ps1              optional runspace setup
+-- Runtime.ps1                 optional runtime definition factory
+-- Defaults.psd1               optional configuration defaults
+-- Config.schema.json          optional configuration schema
+-- Libraries/                  additional cohesive PowerShell modules
|   `-- <PluginId>.<Area>.psm1
+-- Hooks/                      declared runner lifecycle scripts
|   `-- <Phase>.ps1
+-- Assets/                     runtime data and pinned binaries
|   +-- Assemblies/
|   +-- Data/
|   `-- Schemas/
+-- Source/                     managed/native source and required build inputs
|   +-- Managed/
|   `-- Native/
+-- Tools/                      development and maintenance commands
+-- Tests/                      plugin-specific tests and fixture builders
|   `-- Support/
+-- README.md
+-- LICENSE
+-- NOTICE                      when applicable
`-- THIRD-PARTY-NOTICES.md       when applicable
```

Only `Plugin.psd1`, `README.md` and the applicable license text are required files. Do not create empty folders, placeholder modules, empty factories or no-op initializers to match the diagram. Third-party license texts can live under `Assets/Licenses` with references from the notices.

Use `<PluginId>.psm1` for a single command implementation. Keep substantial, cohesive modules under `Libraries` when a plugin needs several. Their basenames must be unique within a loaded composition, for example `WinGet.Manifest.Serialization.psm1`. Do not introduce an umbrella module that imports and re-exports every command. Do not split code into one small file per function.

Use `Internal`-suffixed modules for private module APIs when needed. Supporting executable `.ps1` files belong under `Libraries` with descriptive names. `Hooks` contains lifecycle phases only. Ordinary data catalogs belong under `Assets/Data` beside no entry points.

## Descriptor

`Plugin.psd1` is a PowerShell data file (it is neither a native module manifest nor an executable bootstrap). Core validates it with `Read-DumplingsPluginDescriptor` without importing code.

```powershell
@{
  Id = 'Network.GitHub'
  Version = '0.1.0'
  Description = 'GitHub REST and GraphQL request commands.'
  License = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies = @()
  Modules = @('Network.GitHub.psm1')
}
```

Use this property order for every descriptor. Optional fields follow `Modules` in the order below. Omit unused optional fields.

| Property | Contract |
| --- | --- |
| `Id` | Required case-sensitive plugin ID matching its directory. Keep the existing Core ID pattern. |
| `Version` | Required package version. It is independent of descriptor, service and installer-format versions. |
| `Description` | Required short description of the owned capability. |
| `License` | Required SPDX expression for project-authored code. File-specific and third-party terms remain authoritative. |
| `PowerShellVersion` | Required minimum PowerShell version, at least 7.4. It does not imply Windows-only support. |
| `Dependencies` | Required array of plugin IDs whose code must be available. An empty array is valid. |
| `Modules` | Required ordered array of owner-relative implementation module paths. An empty array is valid. |
| `Initialize` | Optional literal path, always `Initialize.ps1`, for runspace setup that imports alone cannot express. |
| `Runtime` | Optional literal path, always `Runtime.ps1`, returning one runtime definition for configured instances. |
| `Defaults` | Optional literal path, always `Defaults.psd1`, containing non-secret configuration defaults. |
| `ConfigSchema` | Optional literal path, always `Config.schema.json`, validating the resolved configuration. |
| `Hooks` | Optional array of lifecycle phase names. Each names exactly `Hooks/<Phase>.ps1`. |

Unknown properties and incorrect property casing are errors. Entry-point paths are literal, relative to the owner, and must resolve inside it. No globs, ancestor searches or caller-working-directory fallbacks are permitted. A descriptor must not contain credentials or executable expressions.

`Modules` lists the modules to import. The modules declare their own public commands and aliases. Native installer family manifests are separate entry points for `Import-InstallerFamilyPlugin` and stay with their owners.

`Dependencies` selects code without activating a runtime service instance. Service `Provides`, `Requires` and `Apply` stay in the runtime definition. Source IDs such as `github-release`, installer aliases, operation catalogs and task factory names belong to their domain service. Keep them out of Core's descriptor schema.

External PowerShell module and assembly requirements remain explicit in the owning implementation and distribution lock data. Do not resolve another Dumplings plugin through an ambient `PSModulePath`. Core resolves its ID from registered stores.

## Loading and lifecycle

Core reads the registered stores and validates the selected dependency graph without importing code. Duplicate IDs across stores fail. The runner preset controls selection and instance settings.

For the selected dependency closure, import declared modules in order, then run each owner's initializer in the importing runspace. Initializers must not repeat imports already declared by `Modules`. Preserve the existing dot-source semantics where callers need declared types. Imports and initializers must tolerate repeated load attempts without duplicate registrations or managed type definitions.

Core calls `Runtime.ps1` for explicitly selected runtime owners. The script returns a definition with no setup side effects. Core uses the descriptor's plugin ID and the preset row's instance ID. Loading a dependency does not activate a runtime instance.

Use one runtime factory contract across plugin kinds. The factory takes no parameters, uses its own script root for private implementation paths, and emits exactly one dictionary. Keep setup output off the success stream.

| Runtime member | Contract |
| --- | --- |
| `Provides` | Array of capability names the instance will publish. |
| `Requires` | Map from capability names to default provider instance IDs, or null for sole-provider resolution. Preset bindings override these defaults. |
| `Apply` | Script block with `param ($Context, $Config)`. It registers services, hooks and resource cleanup through the existing context. |

The runtime factory does not emit a second `Id` or configuration defaults. Core builds the resolved instance record. Domain service objects keep their own interfaces and output contracts. A source reader and an installer parser do not need identical result properties.

Resolve configuration from the owner's defaults and the preset instance configuration before applying the runtime. The defaults file is the sole source of default values. Schemas validate values and do not supply another set of defaults. Require a runtime entry when configuration or service bindings are supplied. Credentials come through the credential service binding; never copy secret files into a plugin.

Declare hooks using Core's existing phases: `RunnerStarting`, `WorkerStarting`, `BeforeTask`, `AfterTask`, `TaskCompleted`, `WorkerStopping`, `BeforeForcedWorkerStop` and `RunnerStopping`. Reject a declared phase with a missing script. Do not run undeclared scripts merely because they are present in `Hooks`.

Hooks and runtime callbacks retain their current runspace ownership. Store paths and detached data when crossing runspaces. A module object or PowerShell script block is not automatically safe to invoke from another thread. Startup follows dependency order. Cleanup runs in reverse, attempts every owner, and remains idempotent after failure or forced worker termination.

## Source and installed paths

Core's `Export-DumplingsPluginStore` copies selected owners and their declared dependencies to `<destination>/Plugins/<PluginId>/`. It preserves each owner-relative path. Shared sources and assemblies stay in their owning dependency. The export retains source, build inputs, notices and license texts. It leaves out owner `Tests` and `Tools` unless you pass `-IncludeDevelopment`.

The root `Import-Plugins.ps1` loads commands and initializers using the same descriptors. By default it imports all included owners. Use `-Plugin` to select a subset and its dependencies. It does not activate runtime instances or run lifecycle hooks. Use a Core preset for configured instances. Pass `-IncludeCore` when the client needs a bundled Core host.

Every selectable plugin has its own directory. For example, `Installer.AdvancedInstaller` binds `installer.msi` from `Installer.MSI` for MSI database reads. Keep optional backends independently selectable, and keep assembly paths and managed source lists explicit.

## Tests and documentation

Keep plugin tests and synthetic builders with their implementation. Store-level `Tests` holds cross-plugin suites and shared fixture helpers. The regression runner discovers both locations. Use the durable fixture cache for real media and `$TestDrive` for generated output.

Each README states what the plugin owns, its public commands or services, configuration, dependencies, platform limits, test command and license. Include only relevant sections. Domain evidence, parser binary layouts and workflow recipes stay in their existing focused references.

Keep license headers, corresponding source and required build scripts with parser distributions. Store-wide installer notices live in [`Licenses/Installers`](../Licenses/Installers/). Keep export-required notices with their owners so they travel with the exported files.

## DSH references

The installed DSH plugins use `package.json` for package identity, entry points, exports and publication metadata. Their directory trees differ. The useful pattern is explicit ownership and composition through Cordis without copying npm's `src` and compiled `lib` folders.

The [DSH loader](https://github.com/deepseek-ai/deepseek-harness/tree/master/vendor/loader) and [patch loader](https://github.com/deepseek-ai/deepseek-harness/tree/master/vendor/include) keep plugin implementation names separate from configured instance IDs. Dumplings retains that distinction in `Preset.yaml`. Its PowerShell modules also need unique identities for command discovery, help, mocks and completion.
