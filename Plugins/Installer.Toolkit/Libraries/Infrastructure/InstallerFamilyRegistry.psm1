# SPDX-License-Identifier: Apache-2.0
Import-Module (Join-Path $PSScriptRoot 'FileSystem.psm1') -Scope Local -ErrorAction Stop
. (Join-Path $PSScriptRoot '../../Invoke-IndependentInstallerCommand.ps1')

function Get-InstallerToolkitLibraryRoot {
  <#
  .SYNOPSIS
    Return the absolute path to the Installer.Toolkit Libraries directory.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ()

  Join-Path (Split-Path -Parent $PSScriptRoot) ''
}

function Get-NativeInstallerFamilyInitializerPath {
  <#
  .SYNOPSIS
    Return the absolute path to Initialize-NativeInstallerFamily.ps1 owned by Installer.Toolkit.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ()

  Join-Path (Split-Path -Parent $PSScriptRoot) 'NativeFamily/Initialize-NativeInstallerFamily.ps1'
}

function Resolve-InstallerPluginModulePath {
  <#
  .SYNOPSIS
    Resolve a sibling or Toolkit module path anchored to the caller's plugin store.
  .PARAMETER Owner
    Single plugin ID (for example 'Installer.MSI' or 'Installer.Toolkit').
  .PARAMETER RelativePath
    Owner-relative path to the module file (for example 'Libraries/Installers/MSI.psm1').
  .PARAMETER PluginRoot
    Root directory of the calling plugin; sibling owners resolve beneath its parent store directory
    so relocated standalone stages never silently borrow modules from another checkout.
  .PARAMETER Optional
    Return $null when the validated target file is absent from the store instead of throwing.
    Invalid plugin IDs or path traversal attempts always throw.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][string]$Owner,
    [Parameter(Mandatory)][string]$RelativePath,
    [Parameter(Mandatory)][string]$PluginRoot,
    [switch]$Optional
  )

  if ($Owner -cnotmatch '\A[A-Za-z][A-Za-z0-9.-]*\z') {
    throw "Invalid plugin owner ID '$Owner'."
  }
  if ([string]::IsNullOrWhiteSpace($RelativePath) -or
    [IO.Path]::IsPathRooted($RelativePath) -or
    $RelativePath -match '[:\x00-\x1f]') {
    throw "Expected a plugin-relative module path, not '$RelativePath'."
  }
  $Segments = $RelativePath -split '[\\/]'
  if ($Segments -contains '..' -or $Segments -contains '.') {
    throw "Plugin module path '$RelativePath' must not contain dot segments."
  }

  $OwnerRoot = if ($Owner -ceq 'Toolkit' -or $Owner -ceq 'Installer.Toolkit') {
    [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  } else {
    $ResolvedCallerRoot = [IO.Path]::GetFullPath($PluginRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $StoreRoot = Split-Path -Parent $ResolvedCallerRoot
    if ([string]::IsNullOrWhiteSpace($StoreRoot)) {
      throw "Cannot determine plugin store root from '$PluginRoot'."
    }
    [IO.Path]::GetFullPath((Join-Path $StoreRoot $Owner))
  }
  $OwnerPrefix = $OwnerRoot.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
  $Candidate = [IO.Path]::GetFullPath((Join-Path $OwnerRoot $RelativePath))
  $Comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  if (-not $Candidate.StartsWith($OwnerPrefix, $Comparison)) {
    throw "Resolved module path '$RelativePath' escapes plugin owner '$Owner'."
  }
  if ([IO.File]::Exists($Candidate)) {
    return $Candidate
  }
  if ($Optional) {
    return $null
  }
  throw "Required plugin module '$Owner/$RelativePath' was not found at '$Candidate'."
}

function Read-InstallerPluginSpecification {
  param ([string]$Path)

  $File = Get-Item -LiteralPath $Path -ErrorAction Stop
  if ($File -isnot [IO.FileInfo] -or $File.Extension -ine '.psd1') { throw 'Expected a trusted filesystem .psd1 plugin manifest.' }
  $Manifest = Import-PowerShellDataFile -LiteralPath $File.FullName -ErrorAction Stop
  $Spec = if ($Manifest['PrivateData'] -is [Collections.IDictionary]) { $Manifest.PrivateData['DumplingsInstallerPlugin'] }
  if ($Spec -isnot [Collections.IDictionary] -or $Spec['ContractVersion'] -isnot [int] -or $Spec.ContractVersion -ne 1 -or
    $Spec['Id'] -isnot [string] -or $Spec.Id -cnotmatch '\A[A-Za-z][A-Za-z0-9.-]*\z' -or
    $Spec['Factory'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Spec.Factory)) {
    throw "Invalid installer plugin descriptor or unsupported contract version in '$($File.Name)'."
  }
  foreach ($key in $Spec.get_Keys()) {
    if ($key -cnotin 'ContractVersion', 'Id', 'Factory', 'Requires') { throw "Unknown installer plugin field '$key' in '$($File.Name)'." }
  }
  # Validate once for standalone imports and preset definitions, before running plugin code.
  if ($Spec.Contains('Requires') -and $Spec.Requires -isnot [array]) { throw "Expected a Requires array in '$($File.Name)'." }
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($name in $Spec['Requires']) {
    if ($name -isnot [string] -or [string]::IsNullOrWhiteSpace($name) -or !$seen.Add($name)) { throw "Invalid or repeated capability in '$($File.Name)'." }
  }
  @{ Path = $File.FullName; Spec = $Spec }
}

function Import-InstallerFamilyPlugin {
  <#
  .SYNOPSIS
    Load a trusted, independently installed PowerShell family plugin in this process.
  .PARAMETER Path
    Literal path to a PowerShell module manifest with a versioned PrivateData.DumplingsInstallerPlugin descriptor.
    No directory scanning, download or fallback is performed. Module code has the caller's privileges.
  .PARAMETER Configuration
    Options for this instance. The factory validates them before returning a family descriptor.
  .PARAMETER Service
    Available service instances keyed by capability. Only required services declared in the manifest are passed to the factory.
  .OUTPUTS
    One family descriptor for New-InstallerFamilyRegistry. The caller chooses its lifetime and whether to combine it with other families.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][string]$Path,
    [ValidateNotNull()][Collections.IDictionary]$Configuration = @{},
    [ValidateNotNull()][Collections.IDictionary]$Service = @{}
  )

  Initialize-InstallerFamilyInstance -Definition (Read-InstallerPluginSpecification $Path) -Configuration $Configuration -Service $Service
}

function Initialize-InstallerFamilyInstance {
  param ($Definition, $Configuration, $Service)

  $Spec = $Definition.Spec
  $Injected = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  foreach ($Key in $Spec['Requires']) {
    if ($Service.get_Keys() -cnotcontains $Key -or $null -eq $Service[$Key]) {
      throw "Installer plugin '$($Spec.Id)' requires service '$Key'."
    }
    $Injected.Add($Key, $Service[$Key])
  }
  $Module = Import-Module -Name $Definition.Path -Scope Local -PassThru -ErrorAction Stop
  $Factory = $Module.ExportedFunctions[$Spec.Factory]
  if (!$Factory) { throw "Installer plugin '$($Spec.Id)' does not export factory '$($Spec.Factory)'." }
  $Family = @(& $Factory -Configuration $Configuration -Services $Injected -ErrorAction Stop)
  if ($Family.Count -ne 1 -or $Family[0].Id -cne $Spec.Id) { throw "Installer plugin '$($Spec.Id)' must return one descriptor with that ID." }
  $null = New-InstallerFamilyRegistry -Plugin $Family
  $Family[0]
}

function New-InstallerFamilyPluginDefinition {
  <#
  .SYNOPSIS
    Prepare a trusted family manifest for Start-DumplingsPluginRuntime without importing its code.
  .PARAMETER Path
    Installed family module manifest. The family ID identifies the runtime instance.
  .PARAMETER Configuration
    Settings passed to the plugin factory when the runtime applies the definition.
  .PARAMETER Binding
    Optional map from declared service name to a specific provider ID. Unbound services require exactly one provider.
  .OUTPUTS
    A Core plugin definition providing installer.family. The standalone toolkit does not depend on Core.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs a definition without importing the plugin or changing external state.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [ValidateNotNull()][Collections.IDictionary]$Configuration = @{},
    [ValidateNotNull()][Collections.IDictionary]$Binding = @{}
  )

  $definition = Read-InstallerPluginSpecification $Path
  $requires = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($name in $definition.Spec['Requires']) {
    $requires.Add($name, $Binding[$name])
  }
  foreach ($key in $Binding.Keys) {
    if (!$requires.ContainsKey($key)) { throw "Undeclared service binding '$key' for '$($definition.Spec.Id)'." }
  }
  # Capture the private function itself so a deferred Apply also works after
  # this module's caller changes directory or defines a command of the same name.
  $initialize = Get-Command Initialize-InstallerFamilyInstance -CommandType Function
  @{
    Id = $definition.Spec.Id; Config = $Configuration; Requires = $requires; Provides = @('installer.family')
    Apply = {
      param ($context, $settings)
      $context.Provide('installer.family', (& $initialize $definition $settings $context.Services))
    }.GetNewClosure()
  }
}

function New-InstallerFamilyRegistry {
  <#
  .SYNOPSIS
    Index a fixed set of installer families and their aliases.
  .PARAMETER Plugin
    Descriptors with Id, Aliases, a Probe scriptblock and an Operations dictionary.
    Callbacks run synchronously in the invoking runspace.
    Optional PartialInspection declares Fields and an Invoke callback receiving
    a borrowed seekable stream and options. It must not run a full-file probe.
  .OUTPUTS
    A registry for Invoke-InstallerFamilyOperation. Registration order does not determine selection.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory index. No external state changes.')]
  [CmdletBinding()]
  param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plugin)

  $names = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($entry in $Plugin) {
    if ([string]::IsNullOrWhiteSpace($entry.Id) -or $entry.Probe -isnot [scriptblock] -or $entry.Operations -isnot [Collections.IDictionary]) {
      throw 'An installer family needs an ID, a Probe scriptblock and an Operations dictionary.'
    }
    foreach ($key in $entry.Operations.Keys) {
      if ($key -in 'Probe', 'Detect', 'InspectPartial' -or $entry.Operations[$key] -isnot [scriptblock]) { throw "Invalid operation '$key' on family '$($entry.Id)'." }
    }
    $partial = $entry.PartialInspection
    if ($null -ne $partial) {
      if ($partial -isnot [Collections.IDictionary] -or $partial.Invoke -isnot [scriptblock] -or
        $partial.Fields -isnot [array] -or !$partial.Fields.Count) { throw "Invalid partial inspection contract on family '$($entry.Id)'." }
      $fields = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      foreach ($field in $partial.Fields) {
        if ($field -isnot [string] -or [string]::IsNullOrWhiteSpace($field) -or !$fields.Add($field)) { throw "Invalid partial inspection fields on family '$($entry.Id)'." }
      }
      foreach ($key in $partial.Keys) { if ($key -cnotin 'Fields', 'Invoke') { throw "Unknown partial inspection field '$key' on family '$($entry.Id)'." } }
    }
    foreach ($name in (@($entry.Id) + @($entry.Aliases))) {
      if ($null -eq $name) { continue }
      if ([string]::IsNullOrWhiteSpace($name) -or !$names.TryAdd($name, $entry)) { throw "Invalid or duplicate installer family name '$name'." }
    }
  }
  [pscustomobject]@{ Plugins = @($Plugin); ByName = $names }
}

function Get-EnabledInstallerFamilyRegistry {
  <#
  .SYNOPSIS
    Return the runspace's preset-selected families. Without a preset the registry is empty.
  #>
  if ($script:ActiveFamilyRegistry) { return $script:ActiveFamilyRegistry }
  if ($script:ActivePipeline) { return $script:ActivePipeline.ToRegistry() }
  New-InstallerFamilyRegistry -Plugin @()
}

$script:PipelineTierRank = @{
  Container  = 50
  Structured = 100
  Wrapper    = 200
  Known      = 300
}

[NoRunspaceAffinity()]
class DumplingsInstallerPipeline {
  hidden [Collections.Generic.List[object]]$Entries = [Collections.Generic.List[object]]::new()
  hidden [Collections.Generic.Dictionary[string, object]]$ByName = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  hidden [Collections.Generic.HashSet[string]]$EnabledFamilies
  hidden [Collections.Generic.HashSet[string]]$DisabledFamilies
  hidden [Collections.Generic.HashSet[string]]$DisabledTiers
  hidden [object]$SyncRoot = [object]::new()

  DumplingsInstallerPipeline([Collections.IDictionary]$Configuration) {
    $this.EnabledFamilies = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $this.DisabledFamilies = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $this.DisabledTiers = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $Configuration) {
      foreach ($Name in @($Configuration['EnabledFamilies'])) {
        if (-not [string]::IsNullOrWhiteSpace([string]$Name)) { $null = $this.EnabledFamilies.Add([string]$Name) }
      }
      foreach ($Name in @($Configuration['DisabledFamilies'])) {
        if (-not [string]::IsNullOrWhiteSpace([string]$Name)) { $null = $this.DisabledFamilies.Add([string]$Name) }
      }
      foreach ($Tier in @($Configuration['DisabledTiers'])) {
        if (-not [string]::IsNullOrWhiteSpace([string]$Tier)) { $null = $this.DisabledTiers.Add([string]$Tier) }
      }
    }
  }

  hidden [bool] IsAllowed([object]$Descriptor) {
    $Tier = if ($Descriptor.PSObject.Properties['Tier'] -and -not [string]::IsNullOrWhiteSpace([string]$Descriptor.Tier)) {
      [string]$Descriptor.Tier
    } else { 'Known' }
    if ($this.DisabledTiers.Contains($Tier)) { return $false }

    $Names = [Collections.Generic.List[string]]::new()
    $Names.Add([string]$Descriptor.Id)
    if ($Descriptor.PSObject.Properties['Aliases']) {
      foreach ($Alias in @($Descriptor.Aliases)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$Alias)) { $Names.Add([string]$Alias) }
      }
    }
    if ($Descriptor.PSObject.Properties['PluginId'] -and -not [string]::IsNullOrWhiteSpace([string]$Descriptor.PluginId)) {
      $Names.Add([string]$Descriptor.PluginId)
    }
    foreach ($Name in $Names) {
      if ($this.DisabledFamilies.Contains($Name)) { return $false }
    }
    if ($this.EnabledFamilies.Count -gt 0) {
      $Matched = $false
      foreach ($Name in $Names) {
        if ($this.EnabledFamilies.Contains($Name)) { $Matched = $true; break }
      }
      if (-not $Matched) { return $false }
    }
    return $true
  }

  [scriptblock] Register([object]$Descriptor) {
    if ($null -eq $Descriptor -or [string]::IsNullOrWhiteSpace([string]$Descriptor.Id)) {
      throw 'An installer pipeline descriptor requires a nonempty Id.'
    }
    if ($Descriptor -is [Collections.IDictionary]) {
      $Descriptor = [pscustomobject]$Descriptor
    }
    $Tier = if ($Descriptor.PSObject.Properties['Tier'] -and -not [string]::IsNullOrWhiteSpace([string]$Descriptor.Tier)) {
      [string]$Descriptor.Tier
    } else { 'Known' }
    if ($Tier -cnotin 'Container', 'Structured', 'Wrapper', 'Known') {
      throw "Invalid installer pipeline tier '$Tier' for family '$($Descriptor.Id)'."
    }
    if (-not $this.IsAllowed($Descriptor)) {
      return {}
    }

    $Names = [Collections.Generic.List[string]]::new()
    $Names.Add([string]$Descriptor.Id)
    if ($Descriptor.PSObject.Properties['Aliases']) {
      foreach ($Alias in @($Descriptor.Aliases)) {
        if ($null -eq $Alias) { continue }
        $Text = [string]$Alias
        if ([string]::IsNullOrWhiteSpace($Text)) { throw "Invalid installer family alias on '$($Descriptor.Id)'." }
        $Names.Add($Text)
      }
    }

    [Threading.Monitor]::Enter($this.SyncRoot)
    try {
      foreach ($Name in $Names) {
        if ($this.ByName.ContainsKey($Name)) {
          throw "Duplicate installer pipeline family name '$Name'."
        }
      }
      $this.Entries.Add($Descriptor)
      foreach ($Name in $Names) {
        $this.ByName[$Name] = $Descriptor
      }
    } finally {
      [Threading.Monitor]::Exit($this.SyncRoot)
    }

    $PipelineRef = $this
    $EntryRef = $Descriptor
    $RegisteredNames = $Names.ToArray()
    return {
      $PipelineRef.Unregister($EntryRef, $RegisteredNames)
    }.GetNewClosure()
  }

  hidden [void] Unregister([object]$Entry, [string[]]$Names) {
    [Threading.Monitor]::Enter($this.SyncRoot)
    try {
      $null = $this.Entries.Remove($Entry)
      foreach ($Name in $Names) {
        $Current = $null
        if ($this.ByName.TryGetValue($Name, [ref]$Current) -and [object]::ReferenceEquals($Current, $Entry)) {
          $null = $this.ByName.Remove($Name)
        }
      }
    } finally {
      [Threading.Monitor]::Exit($this.SyncRoot)
    }
  }

  [object[]] GetDescriptors([string]$Tier = $null) {
    [Threading.Monitor]::Enter($this.SyncRoot)
    try {
      $List = [Collections.Generic.List[object]]::new()
      foreach ($Entry in $this.Entries) {
        $EntryTier = if ($Entry.PSObject.Properties['Tier'] -and -not [string]::IsNullOrWhiteSpace([string]$Entry.Tier)) {
          [string]$Entry.Tier
        } else { 'Known' }
        if (-not [string]::IsNullOrEmpty($Tier) -and $EntryTier -cne $Tier) { continue }
        $List.Add($Entry)
      }
      $Sorted = @($List | Sort-Object -Property @(
          @{ Expression = {
              $T = if ($_.PSObject.Properties['Tier'] -and -not [string]::IsNullOrWhiteSpace([string]$_.Tier)) { [string]$_.Tier } else { 'Known' }
              switch ($T) { 'Container' { 50 } 'Structured' { 100 } 'Wrapper' { 200 } default { 300 } }
            }
          },
          @{ Expression = {
              if ($_.PSObject.Properties['Priority'] -and $null -ne $_.Priority) { [int]$_.Priority } else { 0 }
            }
          },
          @{ Expression = { [string]$_.Id } }
        ))
      return $Sorted
    } finally {
      [Threading.Monitor]::Exit($this.SyncRoot)
    }
  }

  [object] GetByName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return $null }
    [Threading.Monitor]::Enter($this.SyncRoot)
    try {
      $Value = $null
      if ($this.ByName.TryGetValue($Name, [ref]$Value)) { return $Value }
      return $null
    } finally {
      [Threading.Monitor]::Exit($this.SyncRoot)
    }
  }

  [bool] ContainsName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    [Threading.Monitor]::Enter($this.SyncRoot)
    try {
      return $this.ByName.ContainsKey($Name)
    } finally {
      [Threading.Monitor]::Exit($this.SyncRoot)
    }
  }

  [pscustomobject] ToRegistry() {
    [Threading.Monitor]::Enter($this.SyncRoot)
    try {
      $RegistryPlugins = [Collections.Generic.List[object]]::new()
      $RegistryByName = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($Entry in $this.Entries) {
        if ($Entry.PSObject.Properties['Probe'] -and $Entry.Probe -is [scriptblock] -and
          $Entry.PSObject.Properties['Operations'] -and $Entry.Operations -is [Collections.IDictionary]) {
          $RegistryPlugins.Add($Entry)
          $RegistryByName[[string]$Entry.Id] = $Entry
          if ($Entry.PSObject.Properties['Aliases']) {
            foreach ($Alias in @($Entry.Aliases)) {
              if (-not [string]::IsNullOrWhiteSpace([string]$Alias)) { $RegistryByName[[string]$Alias] = $Entry }
            }
          }
        }
      }
      return [pscustomobject]@{ Plugins = $RegistryPlugins.ToArray(); ByName = $RegistryByName }
    } finally {
      [Threading.Monitor]::Exit($this.SyncRoot)
    }
  }

  [void] Clear() {
    [Threading.Monitor]::Enter($this.SyncRoot)
    try {
      $this.Entries.Clear()
      $this.ByName.Clear()
    } finally {
      [Threading.Monitor]::Exit($this.SyncRoot)
    }
  }
}

function New-InstallerPipeline {
  <#
  .SYNOPSIS
    Create a Cordis-managed installer parser pipeline with optional family and tier filtering.
  .PARAMETER Configuration
    Optional dictionary supporting EnabledFamilies, DisabledFamilies, and DisabledTiers.
  .OUTPUTS
    A DumplingsInstallerPipeline instance.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an in-memory pipeline instance.')]
  [CmdletBinding()]
  [OutputType([DumplingsInstallerPipeline])]
  param ([Collections.IDictionary]$Configuration = @{})

  [DumplingsInstallerPipeline]::new($Configuration)
}

function Get-InstallerPipeline {
  <#
  .SYNOPSIS
    Return the active runspace installer pipeline, creating an empty one if none is bound.
  #>
  [CmdletBinding()]
  [OutputType([DumplingsInstallerPipeline])]
  param ()

  if ($null -eq $script:ActivePipeline) {
    $script:ActivePipeline = [DumplingsInstallerPipeline]::new(@{})
  }
  return $script:ActivePipeline
}

function Set-ActiveInstallerPipeline {
  <#
  .SYNOPSIS
    Bind the active runspace installer pipeline and return the previously bound pipeline.
  .PARAMETER Pipeline
    The pipeline to bind, or $null to clear the binding.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Updates runspace-local active pipeline state for Cordis Effect scoping.')]
  [CmdletBinding()]
  param ([AllowNull()][DumplingsInstallerPipeline]$Pipeline)

  $Previous = $script:ActivePipeline
  $script:ActivePipeline = $Pipeline
  return $Previous
}

function New-InstallerPipelinePluginDefinition {
  <#
  .SYNOPSIS
    Build a Cordis Runtime.ps1 plugin definition that contributes a parser to installer.pipeline via Effect.
  .PARAMETER Descriptor
    Either a static descriptor dictionary/object or a scriptblock receiving ($Context, $Config)
    and returning a descriptor with Id, Tier, Probe/Operations and/or Analyze.
  .PARAMETER ManifestPath
    Optional legacy .psd1 installer family manifest path. When supplied, the family factory is
    invoked and merged with any extra Descriptor fields (such as Tier, Analyze, StructuralProbe).
  .PARAMETER Requires
    Optional additional Cordis service requirements map.
  .PARAMETER Provides
    Optional additional Cordis capabilities provided by this plugin.
  .OUTPUTS
    A Cordis runtime definition hashtable suitable for returning from Runtime.ps1.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs a Cordis runtime definition without activating it.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param (
    [object]$Descriptor,
    [string]$ManifestPath,
    [Collections.IDictionary]$Requires = @{},
    [string[]]$Provides = @()
  )

  $LegacyDefinition = if ($ManifestPath) { Read-InstallerPluginSpecification -Path $ManifestPath } else { $null }
  $ReqMap = [ordered]@{
    'installer.pipeline' = $null
  }
  if ($LegacyDefinition) {
    foreach ($Cap in $LegacyDefinition.Spec['Requires']) {
      if (-not $ReqMap.Contains($Cap)) { $ReqMap[$Cap] = $null }
    }
  }
  foreach ($Key in $Requires.Keys) {
    $ReqMap[$Key] = $Requires[$Key]
  }
  $ProvList = [Collections.Generic.List[string]]::new()
  if ($LegacyDefinition) { $ProvList.Add('installer.family') }
  foreach ($Cap in $Provides) {
    if (-not [string]::IsNullOrWhiteSpace($Cap) -and -not $ProvList.Contains($Cap)) { $ProvList.Add($Cap) }
  }

  $InitializeLegacy = Get-Command -Name Initialize-InstallerFamilyInstance -CommandType Function
  $GetPipeline = Get-Command -Name Get-InstallerPipeline -CommandType Function
  $DescriptorSource = $Descriptor
  $LegacyDefRef = $LegacyDefinition

  @{
    Provides = $ProvList.ToArray()
    Requires = $ReqMap
    Apply    = {
      param($Context, $Config)
      $Pipeline = if ($Context.Services.ContainsKey('installer.pipeline') -and $null -ne $Context.Services['installer.pipeline']) {
        $Context.Services['installer.pipeline']
      } else {
        & $GetPipeline
      }

      $Entry = $null
      if ($null -ne $LegacyDefRef) {
        $LegacyServices = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        foreach ($Cap in $LegacyDefRef.Spec['Requires']) {
          if ($Context.Services.ContainsKey($Cap)) { $LegacyServices[$Cap] = $Context.Services[$Cap] }
        }
        $Entry = & $InitializeLegacy $LegacyDefRef $Config $LegacyServices
        $Context.Provide('installer.family', $Entry)
      }

      $Extra = if ($DescriptorSource -is [scriptblock]) {
        & $DescriptorSource $Context $Config
      } else {
        $DescriptorSource
      }

      if ($null -eq $Entry) {
        if ($null -eq $Extra) { throw "Installer pipeline plugin '$($Context.Id)' produced no descriptor." }
        $Entry = if ($Extra -is [Collections.IDictionary]) { [pscustomobject]$Extra } else { $Extra }
      } elseif ($null -ne $Extra) {
        $Props = if ($Extra -is [Collections.IDictionary]) {
          $Extra.GetEnumerator()
        } else {
          $Extra.PSObject.Properties
        }
        foreach ($Prop in $Props) {
          $Name = if ($Prop -is [Collections.DictionaryEntry]) { [string]$Prop.Key } else { $Prop.Name }
          $Value = $Prop.Value
          $Entry | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
        }
      }

      if (-not $Entry.PSObject.Properties['PluginId']) {
        $Entry | Add-Member -NotePropertyName PluginId -NotePropertyValue $Context.Id -Force
      }

      if ($Context.PSObject.Methods['LoadModules']) {
        $LazyCtx = $Context
        $LoadedState = @{ Done = $false }
        $EnsureModules = {
          if (-not $LoadedState.Done) {
            $null = $LazyCtx.LoadModules()
            $LoadedState.Done = $true
          }
        }.GetNewClosure()

        foreach ($CallbackName in @('Analyze', 'StructuralProbe', 'Probe')) {
          if ($Entry.PSObject.Properties[$CallbackName] -and $Entry.$CallbackName -is [scriptblock]) {
            $OriginalCallback = $Entry.$CallbackName
            $WrappedCallback = {
              & $EnsureModules
              & $OriginalCallback @args
            }.GetNewClosure()
            $Entry | Add-Member -NotePropertyName $CallbackName -NotePropertyValue $WrappedCallback -Force
          }
        }
        if ($Entry.PSObject.Properties['Operations'] -and $Entry.Operations -is [Collections.IDictionary]) {
          $WrappedOps = [ordered]@{}
          foreach ($OpKey in @($Entry.Operations.Keys)) {
            $OpVal = $Entry.Operations[$OpKey]
            if ($OpVal -is [scriptblock]) {
              $OrigOp = $OpVal
              $WrappedOps[$OpKey] = {
                & $EnsureModules
                & $OrigOp @args
              }.GetNewClosure()
            } else {
              $WrappedOps[$OpKey] = $OpVal
            }
          }
          $Entry | Add-Member -NotePropertyName Operations -NotePropertyValue $WrappedOps -Force
        }
      }

      $null = $Context.Effect({
          param($EffectContext)
          $Pipeline.Register($Entry)
        }.GetNewClosure())
    }.GetNewClosure()
  }
}

function Disable-InstallerParserPreset {
  <#
  .SYNOPSIS
    Unregister optional parsers and release their provider scopes in the calling runspace.
  #>
  $script:ActiveFamilyRegistry = $null
  if ($script:ParserRuntime) {
    try { $script:ParserRuntime.Dispose() } finally { $script:ParserRuntime = $null }
  }
}

function Get-InstallerParserPluginCatalog {
  <#
  .SYNOPSIS
    Build trusted installer runtime definitions without activating their factories.
  .PARAMETER Path
    Exact selected family manifests, which may come from different plugin stores.
    No checkout scan or implicit service definition is added.
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param (
    [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][string[]]$Path
  )

  foreach ($manifest in $Path) { New-InstallerFamilyPluginDefinition -Path $manifest }
}

function Enable-InstallerParserPreset {
  <#
  .SYNOPSIS
    Activate only installer plugins selected in a Core version 1 preset.
  .PARAMETER Path
    Preset YAML file. An empty Instances map disables all optional parsers.
  .PARAMETER Document
    In-memory Core version 1 preset with an Instances map. No file overlays are applied.
  .PARAMETER PatchPath
    Ordered overlays for the standalone file-based API only.
  .PARAMETER Catalog
    Explicit trusted runtime definitions for the selected plugins and their services.
    Use New-InstallerFamilyPluginDefinition with a native family manifest to build a definition.
    Pass an empty catalog with an empty Instances map to disable the active runtime.
  .PARAMETER PassThru
    Return the activated Toolkit-owned runtime for hook invocation. Release it through
    Disable-InstallerParserPreset. An empty selection returns nothing.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $BaseDir = try { (Get-Location -PSProvider FileSystem -ErrorAction Stop).ProviderPath } catch { $null }
        if (-not $BaseDir -or -not [IO.Directory]::Exists($BaseDir)) { return }
        $Files = [Collections.Generic.List[string]]::new()
        foreach ($Pattern in @('*.yaml', '*.yml')) {
          foreach ($File in [IO.Directory]::GetFiles($BaseDir, $Pattern)) {
            $Name = [IO.Path]::GetFileName($File)
            if ($Files -inotcontains $Name) { $Files.Add($Name) }
          }
        }
        foreach ($Name in ($Files | Sort-Object)) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Name -like "$Prefix*") {
            $Tip = if ($Name -ieq 'Preset.yaml') { 'Root Dumplings plugin preset manifest' } elseif ($Name -ilike '*Preset*') { "Dumplings preset overlay file ($Name)" } else { "YAML file in current directory ($Name)" }
            $Text = if ($Name -match "[\s#'`"`$,;{}()|&<>@]") { "'" + $Name.Replace("'", "''") + "'" } else { $Name }
            [System.Management.Automation.CompletionResult]::new($Text, $Name, [System.Management.Automation.CompletionResultType]::ParameterValue, $Tip)
          }
        }
      })]
    [string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Document')][AllowEmptyCollection()][object]$Document,
    [Parameter(Position = 1, ParameterSetName = 'Path')]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $BaseDir = try { (Get-Location -PSProvider FileSystem -ErrorAction Stop).ProviderPath } catch { $null }
        if (-not $BaseDir -or -not [IO.Directory]::Exists($BaseDir)) { return }
        $Files = [Collections.Generic.List[string]]::new()
        foreach ($Pattern in @('*.yaml', '*.yml')) {
          foreach ($File in [IO.Directory]::GetFiles($BaseDir, $Pattern)) {
            $Name = [IO.Path]::GetFileName($File)
            if ($Files -inotcontains $Name) { $Files.Add($Name) }
          }
        }
        foreach ($Name in ($Files | Sort-Object)) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Name -like "$Prefix*") {
            $Tip = if ($Name -ieq 'Preset.yaml') { 'Root Dumplings plugin preset manifest' } elseif ($Name -ilike '*Preset*') { "Dumplings preset overlay file ($Name)" } else { "YAML file in current directory ($Name)" }
            $Text = if ($Name -match "[\s#'`"`$,;{}()|&<>@]") { "'" + $Name.Replace("'", "''") + "'" } else { $Name }
            [System.Management.Automation.CompletionResult]::new($Text, $Name, [System.Management.Automation.CompletionResultType]::ParameterValue, $Tip)
          }
        }
      })]
    [string[]]$PatchPath = @(),
    [Parameter(Mandatory)][AllowEmptyCollection()][Collections.IDictionary[]]$Catalog,
    [switch]$PassThru
  )

  $read = @{ Catalog = $Catalog }
  if ($PSBoundParameters.ContainsKey('Document')) { $read.Document = $Document }
  else { $read.Path = $Path; $read.PatchPath = $PatchPath }
  $definitions = @(PluginPreset\Read-DumplingsPluginPreset @read)
  if (!$definitions.Count) { Disable-InstallerParserPreset; return }
  $runtime = PluginRuntime\Start-DumplingsPluginRuntime -Plugin $definitions -Confirm:$false
  try {
    $families = @(foreach ($definition in $definitions) {
        if ('installer.family' -cin $definition.Provides) { $runtime.Registry.Resolve('installer.family', $definition.Id) }
      })
    $registry = New-InstallerFamilyRegistry -Plugin $families
  } catch { $runtime.Dispose(); throw }
  # Publish only a fully validated registry. A bad replacement must not disable the old one.
  $previous = $script:ParserRuntime
  $script:ActiveFamilyRegistry = $registry
  $script:ParserRuntime = $runtime
  if ($previous) { $previous.Dispose() }
  if ($PassThru) { $runtime }
}

$ExecutionContext.SessionState.Module.OnRemove = { Disable-InstallerParserPreset }

function Invoke-InstallerFamilyOperation {
  <#
  .SYNOPSIS
    Select a structurally matching outer installer and run a supported family operation.
  .PARAMETER Path
    Existing installer file. Resolves against the caller's PowerShell location.
  .PARAMETER Stream
    Borrowed readable, seekable input, including an HTTP range or bounded member
    stream. Requires an explicit Family and Operation InspectPartial. The
    operation restores its original position and leaves it open.
  .PARAMETER Family
    Canonical ID or alias. A named request never probes unrelated families.
  .PARAMETER Operation
    Detect (or Probe) for recognition only, Inspect for metadata, or a registered operation.
    InspectPartial invokes only the named family's declared stream reader,
    without its full-file probe or any acquisition fallback.
  .PARAMETER Options
    Family-specific options for the probe and operation, such as architecture for nested MSI selection.
  .PARAMETER Registry
    An explicit registry. By default use only the plugins selected by this runspace's preset.
  .OUTPUTS
    Family, Applicability, DiagnosticKind, Candidates, Evidence and Result. Candidates lists
    confirmed outer IDs. Result is the probe context for detection, or the native operation
    result. A recognized variant marked Unsupported by its probe never runs a payload operation.
    If metadata inspection fails after a confirmed match, DiagnosticKind is Incomplete
    and DiagnosticMessage carries the failure. Probe, extraction and selection errors propagate.
    InspectPartial keeps Applicability indeterminate and returns metadata-only
    evidence under Result. It never adds a confirmed outer candidate.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $Items = [Collections.Generic.List[object]]::new()
        $Pipeline = if (Get-Command -Name Get-InstallerPipeline -ErrorAction Ignore) { Get-InstallerPipeline } else { $null }
        if ($null -ne $Pipeline) {
          foreach ($Descriptor in @($Pipeline.GetDescriptors($null))) {
            $FamilyId = if ($Descriptor.PSObject.Properties['Id'] -and $Descriptor.Id) { [string]$Descriptor.Id } elseif ($Descriptor.PSObject.Properties['Family'] -and $Descriptor.Family) { [string]$Descriptor.Family } else { $null }
            $PluginId = if ($Descriptor.PSObject.Properties['PluginId'] -and $Descriptor.PluginId) { [string]$Descriptor.PluginId } else { $FamilyId }
            $OpsList = if ($Descriptor.PSObject.Properties['Operations'] -and $Descriptor.Operations) {
              if ($Descriptor.Operations -is [Collections.IDictionary]) { @($Descriptor.Operations.Keys) } else { @($Descriptor.Operations) }
            } else { @('Detect', 'Inspect') }
            $Tier = if ($Descriptor.PSObject.Properties['Tier'] -and $Descriptor.Tier) { [string]$Descriptor.Tier } else { 'Known' }
            if ($FamilyId -and $Seen.Add($FamilyId)) {
              $Items.Add([pscustomobject]@{ Value = $FamilyId; ToolTip = "$FamilyId ($PluginId, tier: $Tier, ops: $($OpsList -join ', '))" })
            }
            if ($Descriptor.PSObject.Properties['Aliases']) {
              foreach ($Alias in @($Descriptor.Aliases)) {
                if ($Alias -and $Seen.Add([string]$Alias)) {
                  $Items.Add([pscustomobject]@{ Value = [string]$Alias; ToolTip = "Alias for $FamilyId ($PluginId)" })
                }
              }
            }
          }
        }
        if ($Items.Count -eq 0 -and (Get-Command -Name Get-InstallerToolkitLibraryRoot -ErrorAction Ignore)) {
          $ToolkitLib = Get-InstallerToolkitLibraryRoot
          $PluginsRoot = Split-Path -Path (Split-Path -Path $ToolkitLib -Parent) -Parent
          if ($PluginsRoot -and [IO.Directory]::Exists($PluginsRoot)) {
            foreach ($Dir in [IO.Directory]::GetDirectories($PluginsRoot, 'Installer.*')) {
              $FolderName = [IO.Path]::GetFileName($Dir)
              if ($FolderName -ieq 'Installer.Toolkit') { continue }
              $ManifestPath = [IO.Path]::Combine($Dir, 'Plugin.psd1')
              if (-not [IO.File]::Exists($ManifestPath)) { continue }
              $FamilyName = $FolderName.Substring('Installer.'.Length)
              if (-not $Seen.Add($FamilyName)) { continue }
              $Description = $FolderName
              try {
                $Text = [IO.File]::ReadAllText($ManifestPath)
                $DescMatch = [regex]::Match($Text, "(?m)^\s*Description\s*=\s*'([^']+)'")
                if ($DescMatch.Success) { $Description = "$FolderName - $($DescMatch.Groups[1].Value)" }
              } catch { $Description = $FolderName }
              $Items.Add([pscustomobject]@{ Value = $FamilyName; ToolTip = $Description })
            }
          }
        }
        foreach ($Item in ($Items | Sort-Object -Property Value)) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Item.Value -like "$Prefix*") {
            $Text = if ($Item.Value -match "[\s#'`"`$,;{}()|&<>@]") { "'" + $Item.Value.Replace("'", "''") + "'" } else { $Item.Value }
            [System.Management.Automation.CompletionResult]::new($Text, $Item.Value, [System.Management.Automation.CompletionResultType]::ParameterValue, $Item.ToolTip)
          }
        }
      })]
    [string]$Family,
    [ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Tooltips = [ordered]@{
          Detect         = 'Detect whether the input matches the installer family without full payload inspection'
          Probe          = 'Alias for Detect: run structural family recognition only'
          Inspect        = 'Extract structured installer metadata (version, ARP, switches, scope, embedded payloads)'
          Expand         = 'Extract installer archive or payload files to a destination directory'
          InspectPartial = 'Run bounded stream-only partial metadata inspection without full-file probe'
          FormatInfo     = 'Read low-level installer format header and structure details'
          Script         = 'Extract or inspect embedded installer script logic'
        }
        $Candidates = [Collections.Generic.List[string]]::new()
        $BoundFamily = if ($fakeBoundParameters -and $fakeBoundParameters.Contains('Family')) { [string]$fakeBoundParameters['Family'] } else { $null }
        if (-not [string]::IsNullOrWhiteSpace($BoundFamily)) {
          $BoundFamily = $BoundFamily.Trim("'", '"')
          $Pipeline = if (Get-Command -Name Get-InstallerPipeline -ErrorAction Ignore) { Get-InstallerPipeline } else { $null }
          if ($null -ne $Pipeline) {
            foreach ($Descriptor in @($Pipeline.GetDescriptors($null))) {
              $FamilyId = if ($Descriptor.PSObject.Properties['Id'] -and $Descriptor.Id) { [string]$Descriptor.Id } elseif ($Descriptor.PSObject.Properties['Family'] -and $Descriptor.Family) { [string]$Descriptor.Family } else { $null }
              $Aliases = if ($Descriptor.PSObject.Properties['Aliases']) { @($Descriptor.Aliases) } else { @() }
              if ($FamilyId -ieq $BoundFamily -or $Aliases -icontains $BoundFamily) {
                $OpsList = if ($Descriptor.PSObject.Properties['Operations'] -and $Descriptor.Operations) {
                  if ($Descriptor.Operations -is [Collections.IDictionary]) { @($Descriptor.Operations.Keys) } else { @($Descriptor.Operations) }
                } else { @('Detect', 'Inspect') }
                foreach ($Op in $OpsList) {
                  if ($Op -and $Candidates -inotcontains [string]$Op) { $Candidates.Add([string]$Op) }
                }
                break
              }
            }
          }
        }
        if ($Candidates.Count -eq 0) {
          foreach ($Key in $Tooltips.Keys) { $Candidates.Add([string]$Key) }
        }
        foreach ($Op in $Candidates) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Op -like "$Prefix*") {
            $Tip = if ($Tooltips.Contains($Op)) { $Tooltips[$Op] } else { "Run the '$Op' family operation" }
            [System.Management.Automation.CompletionResult]::new($Op, $Op, [System.Management.Automation.CompletionResultType]::ParameterValue, $Tip)
          }
        }
      })]
    [string]$Operation = 'Inspect',
    [Collections.IDictionary]$Options = @{},
    $Registry
  )

  if (!$Registry) { $Registry = Get-EnabledInstallerFamilyRegistry }
  if ($Operation -eq 'InspectPartial') {
    if (!$Family) { throw 'Partial inspection requires an explicit Family.' }
    if (!$Registry.ByName.ContainsKey($Family)) { throw "Unknown installer family '$Family'." }
    $selected = $Registry.ByName[$Family]
    $partial = $selected.PartialInspection
    if (!$partial) {
      return [pscustomobject]@{ Family = $selected.Id; Applicability = 'indeterminate'; DiagnosticKind = 'Unsupported'; DiagnosticMessage = 'This family does not declare partial inspection.'; Candidates = [string[]]@(); Evidence = @(); Result = $null }
    }
    if ($Options.get_Keys() -icontains 'Path' -or $Options.get_Keys() -icontains 'Stream') { throw 'Specify the input with Path or Stream, not inside Options.' }
    $owned = $null
    $position = $null
    try {
      if ($PSCmdlet.ParameterSetName -eq 'Path') {
        $owned = [IO.File]::OpenRead((Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf))
        $Stream = $owned
      }
      if (!$Stream.CanRead -or !$Stream.CanSeek) { throw 'Partial inspection requires a readable, seekable stream.' }
      $position = $Stream.Position
      $observed = @(& $partial.Invoke $Stream $Options)
      if ($observed.Count -ne 1 -or $observed[0].Status -cnotin 'Complete', 'Incomplete' -or
        $observed[0].EvidenceOnly -isnot [bool] -or $observed[0].EvidenceOnly -cne $true -or
        $observed[0].WholeFileVerified -isnot [bool] -or $observed[0].WholeFileVerified -cne $false) {
        throw "Family '$($selected.Id)' returned an invalid partial evidence envelope."
      }
      $evidence = $observed[0]
      $sets = @{}
      foreach ($name in 'RequestedFields', 'ObtainedFields', 'UnavailableFields') {
        $set = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        if ($evidence.$name -isnot [array]) { throw "Family '$($selected.Id)' returned invalid partial field evidence." }
        foreach ($field in $evidence.$name) {
          if ($field -isnot [string] -or $partial.Fields -cnotcontains $field -or !$set.Add($field)) { throw "Family '$($selected.Id)' returned undeclared or repeated partial fields." }
        }
        $sets[$name] = $set
      }
      # A failed grouped read is atomic. Successful groups cannot conceal other
      # requested fields or introduce metadata outside the declared capability.
      $complete = $evidence.Status -ceq 'Complete'
      if (!$sets.RequestedFields.Count -or
        ($complete -and (!$sets.ObtainedFields.SetEquals($sets.RequestedFields) -or $sets.UnavailableFields.Count -or $null -eq $evidence.Metadata)) -or
        (!$complete -and ($sets.ObtainedFields.Count -or !$sets.UnavailableFields.SetEquals($sets.RequestedFields) -or $null -ne $evidence.Metadata))) {
        throw "Family '$($selected.Id)' returned inconsistent partial field evidence."
      }
      # Metadata completion does not assert a successful outer-family probe.
      return [pscustomobject]@{
        Family = $selected.Id; Applicability = 'indeterminate'
        DiagnosticKind = $evidence.Status -ceq 'Complete' ? $null : ($evidence.Reason -ceq 'Unsupported' ? 'Unsupported' : 'Incomplete')
        DiagnosticMessage = $evidence.Diagnostic; Candidates = [string[]]@(); Evidence = @(); Result = $evidence
      }
    } finally {
      if ($owned) { $owned.Dispose() }
      elseif ($null -ne $position) { $Stream.Position = $position }
    }
  }
  if ($PSCmdlet.ParameterSetName -eq 'Stream') { throw 'Stream input requires Operation InspectPartial.' }
  $file = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
  $plugins = $Registry.Plugins
  if ($Family) {
    if (!$Registry.ByName.ContainsKey($Family)) { throw "Unknown installer family '$Family'." }
    $plugins = @($Registry.ByName[$Family])
  }

  $isProbe = $Operation -in 'Detect', 'Probe'
  $result = [pscustomobject]@{
    Family = $null; Applicability = 'mismatch'; DiagnosticKind = $null; DiagnosticMessage = $null
    Candidates = [string[]]@(); Evidence = @(); Result = $null
  }
  $evidence = [Collections.Generic.List[object]]::new()
  $matchingIds = [Collections.Generic.List[string]]::new()
  foreach ($entry in $plugins) {
    $probe = & $entry.Probe $file $Options
    if ($probe.Applicability -notin 'match', 'indeterminate', 'mismatch' -or ($probe.Applicability -eq 'match' -and $probe.Role -notin 'outer', 'nested')) {
      throw "Family '$($entry.Id)' returned an invalid probe."
    }
    $evidence.Add([pscustomobject]@{ Family = $entry.Id; Applicability = $probe.Applicability; Role = $probe.Role })
    if ($Family -and $isProbe) { $result.Result = $probe.Context }
    if ($probe.Applicability -eq 'indeterminate') { $result.Applicability = 'indeterminate' }
    if ($probe.Applicability -eq 'match' -and $probe.Role -eq 'outer') {
      $matchingIds.Add($entry.Id)
      $selected = $entry
      $selectedProbe = $probe
    }
  }
  $result.Evidence = $evidence.ToArray()
  $matchingIds.Sort([StringComparer]::Ordinal)
  $result.Candidates = $matchingIds.ToArray()
  if ($matchingIds.Count -gt 1) {
    $result.Applicability = 'indeterminate'
    $result.DiagnosticKind = 'Ambiguous'
  } elseif ($matchingIds.Count -eq 1) {
    $result.Family = $selected.Id
    $result.Applicability = 'match'
    if ($selectedProbe.Unsupported) {
      $result.DiagnosticKind = 'Unsupported'
      if ($isProbe -or $Operation -eq 'Inspect') { $result.Result = $selectedProbe.Context }
    } elseif ($isProbe) { $result.Result = $selectedProbe.Context }
    elseif (!$selected.Operations.Contains($Operation)) { $result.DiagnosticKind = 'Unsupported' }
    elseif ($Operation -eq 'Inspect') {
      try { $result.Result = & $selected.Operations[$Operation] $file $Options $selectedProbe }
      catch [System.Management.Automation.PipelineStoppedException] { throw }
      catch [OperationCanceledException] { throw }
      catch [System.Management.Automation.ParameterBindingException] { throw }
      catch {
        # Keep the positive structural evidence even when a later decoder cannot read metadata.
        $result.DiagnosticKind = 'Incomplete'
        $result.DiagnosticMessage = $_.Exception.Message
      }
    } else {
      $result.Result = & $selected.Operations[$Operation] $file $Options $selectedProbe
    }
  }
  return $result
}

# Keep nested-analyzer callbacks strictly runspace-local so module-bound
# scriptblocks are never invoked across ThreadJob runspaces.
$Script:InstallerNestedAnalyzerRegistry = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)

function Register-InstallerNestedAnalyzer {
  <#
  .SYNOPSIS
    Register an installer analyzer callback (Generic or WinGet) for nested-payload recursion in the current runspace.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateSet('Generic', 'WinGet')][string]$Mode,
    [Parameter(Mandatory)][scriptblock]$Handler
  )

  $Script:InstallerNestedAnalyzerRegistry[$Mode] = $Handler
}

function Invoke-InstallerNestedAnalysis {
  <#
  .SYNOPSIS
    Invoke the registered nested installer analyzer without hard-coding WinGet.Analysis dependencies.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateSet('Generic', 'WinGet')][string]$Mode,
    [Collections.IDictionary]$Arguments = @{}
  )

  $Handler = $null
  if ($Script:InstallerNestedAnalyzerRegistry.TryGetValue($Mode, [ref]$Handler) -and $null -ne $Handler) {
    return & $Handler $Arguments
  }
  $CommandName = if ($Mode -eq 'WinGet') { 'Get-WinGetInstallerAnalysis' } else { 'Get-InstallerAnalysis' }
  $Fallback = Get-Command -Name $CommandName -ErrorAction Ignore | Select-Object -First 1
  if ($Fallback) {
    return & $Fallback @Arguments
  }
  throw "$CommandName is not loaded in the current runspace."
}

# Runspace-local optional MSI static-table enrichers (for example Chromium Enterprise),
# decoupling Installer.MSI from optional sibling plugins while supporting lazy activation.
# Track live registrations in an ordered list per kind so out-of-order disposal never resurrects
# a previously disposed handler.
$Script:InstallerMsiEnricherRegistry = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::OrdinalIgnoreCase)

function Register-InstallerMsiEnricher {
  <#
  .SYNOPSIS
    Register a runspace-local MSI static-table enricher and return an undo callback.
  .PARAMETER Kind
    Enricher slot identifier.
  .PARAMETER Handler
    Scriptblock accepting a hashtable of MSI static-table arguments (StaticTableInfo plus Database or ReadStream).
  #>
  [CmdletBinding()]
  [OutputType([scriptblock])]
  param (
    [Parameter(Mandatory)][ValidateSet('ChromiumEnterprise')][string]$Kind,
    [Parameter(Mandatory)][scriptblock]$Handler
  )

  $Stack = $null
  if (-not $Script:InstallerMsiEnricherRegistry.TryGetValue($Kind, [ref]$Stack)) {
    $Stack = [Collections.Generic.List[object]]::new()
    $Script:InstallerMsiEnricherRegistry[$Kind] = $Stack
  }
  $Token = [pscustomobject]@{ Handler = $Handler }
  $Stack.Add($Token)
  $Registry = $Script:InstallerMsiEnricherRegistry
  $TargetKind = $Kind
  return {
    $CurrentStack = $null
    if ($Registry.TryGetValue($TargetKind, [ref]$CurrentStack)) {
      $null = $CurrentStack.Remove($Token)
      if ($CurrentStack.Count -eq 0) {
        $null = $Registry.Remove($TargetKind)
      }
    }
  }.GetNewClosure()
}

function Get-InstallerMsiEnricher {
  <#
  .SYNOPSIS
    Return the currently registered runspace-local MSI static-table enricher handler, or $null.
  #>
  [CmdletBinding()]
  [OutputType([scriptblock])]
  param (
    [Parameter(Mandatory)][ValidateSet('ChromiumEnterprise')][string]$Kind
  )

  $Stack = $null
  if ($Script:InstallerMsiEnricherRegistry.TryGetValue($Kind, [ref]$Stack) -and $Stack.Count -gt 0) {
    $Top = $Stack[$Stack.Count - 1]
    if ($null -ne $Top -and $Top.Handler -is [scriptblock]) {
      return $Top.Handler
    }
  }
  return $null
}

function Invoke-InstallerFamilyCommand {
  <#
  .SYNOPSIS
    Invoke an optional/registered installer family parser command dynamically.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Command,
    [Collections.IDictionary]$Arguments = @{}
  )

  $Resolved = Get-Command -Name $Command -CommandType Function -ErrorAction Stop | Select-Object -First 1
  & $Resolved @Arguments
}

Export-ModuleMember -Function Import-InstallerFamilyPlugin, New-InstallerFamilyPluginDefinition, New-InstallerFamilyRegistry, Invoke-InstallerFamilyOperation, Get-EnabledInstallerFamilyRegistry, Get-InstallerParserPluginCatalog, Enable-InstallerParserPreset, Disable-InstallerParserPreset, New-InstallerPipeline, Get-InstallerPipeline, Set-ActiveInstallerPipeline, New-InstallerPipelinePluginDefinition, Invoke-IndependentInstallerCommand, Get-IndependentInstallerImportPath, Get-InstallerToolkitLibraryRoot, Get-NativeInstallerFamilyInitializerPath, Resolve-InstallerPluginModulePath, Register-InstallerMsiEnricher, Get-InstallerMsiEnricher, Register-InstallerNestedAnalyzer, Invoke-InstallerNestedAnalysis, Invoke-InstallerFamilyCommand
