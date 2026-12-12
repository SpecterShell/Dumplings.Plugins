#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

function Resolve-DumplingsSourceScriptPath {
  param ([string]$Path)

  $Item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  if ($Item -isnot [IO.FileInfo] -or $Item.Extension -ne '.ps1') {
    throw "Expected a filesystem .ps1 file at '$Path'."
  }
  $Item.FullName
}

function Register-DumplingsSourceProvider {
  <#
  .SYNOPSIS
    Register a source provider from trusted coordinator code before the registry is sealed.
  .PARAMETER Registry
    The run-owned provider registry. Register services directly outside the reserved 'source' capability.
  .PARAMETER Id
    The provider ID referenced by a task's Source.Provider field.
  .PARAMETER ScriptPath
    A trusted filesystem .ps1 file accepting -Options, -Services, and -Scope.
  .PARAMETER ValidateOptionsPath
    An optional trusted filesystem .ps1 file accepting -Options and throwing on invalid options.
  .PARAMETER Requires
    A dictionary of service capabilities to provider IDs. Null or empty IDs select the unique provider.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Dumplings.Core.ProviderRegistry]$Registry,
    [Parameter(Mandatory)]
    [ArgumentCompleter({
        param($c, $p, $w, $a, $b)
        $Candidates = [Collections.Generic.List[object]]::new()
        if ($b.ContainsKey('Registry') -and $b['Registry'] -is [Dumplings.Core.ProviderRegistry]) {
          try {
            foreach ($ProviderId in $b['Registry'].GetProviderIds('source')) {
              $Candidates.Add([pscustomobject]@{ Value = $ProviderId; ToolTip = "Registered source provider '$ProviderId'" })
            }
          } catch { $null = $_ }
        }
        $PluginsDir = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
        if ([IO.Directory]::Exists($PluginsDir)) {
          try {
            foreach ($Dir in [IO.Directory]::EnumerateDirectories($PluginsDir, 'Source.*')) {
              $SrcDef = Join-Path $Dir 'Assets/Data/Source.psd1'
              if (-not [IO.File]::Exists($SrcDef)) { continue }
              $Text = [IO.File]::ReadAllText($SrcDef)
              $M = [regex]::Match($Text, "(?m)^\s*Provider\s*=\s*'([^']+)'")
              if ($M.Success) {
                $Prov = $M.Groups[1].Value
                $Candidates.Add([pscustomobject]@{ Value = $Prov; ToolTip = "Source provider '$Prov' ($([IO.Path]::GetFileName($Dir)))" })
              }
            }
          } catch { $null = $_ }
        }
        if (Get-Command -Name Find-DumplingsCompletionMatch -ErrorAction Ignore) {
          Find-DumplingsCompletionMatch -Candidate $Candidates.ToArray() -WordToComplete $w
        }
      })]
    [string]$Id,
    [Parameter(Mandatory)][string]$ScriptPath,
    [ValidateNotNullOrEmpty()][string]$ValidateOptionsPath,
    [ValidateNotNull()][Collections.IDictionary]$Requires = @{}
  )

  $Requirements = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($Capability in $Requires.get_Keys()) {
    if ($Capability -isnot [string] -or [string]::IsNullOrWhiteSpace($Capability) -or $Capability -ceq 'source') {
      throw "Source provider '$Id' has an invalid service capability '$Capability'."
    }
    $ServiceId = $Requires[$Capability]
    if ($null -ne $ServiceId -and ($ServiceId -isnot [string] -or ($ServiceId.Length -gt 0 -and [string]::IsNullOrWhiteSpace($ServiceId)))) {
      throw "Source provider '$Id' has an invalid provider ID for service capability '$Capability'."
    }
    $Requirements.Add($Capability, $ServiceId)
  }

  $Registry.Register('source', $Id, [pscustomobject]@{
      PSTypeName          = 'Dumplings.Core.SourceProviderDescriptor'
      ScriptPath          = Resolve-DumplingsSourceScriptPath $ScriptPath
      ValidateOptionsPath = if ($PSBoundParameters.ContainsKey('ValidateOptionsPath')) { Resolve-DumplingsSourceScriptPath $ValidateOptionsPath }
      Requires            = $Requirements
    })
}

function Resolve-DumplingsTaskSource {
  <#
  .SYNOPSIS
    Validate a task's source configuration in the coordinator and bind its declared services.
  .PARAMETER Registry
    The sealed run-owned provider registry.
  .PARAMETER TaskName
    The name used to identify configuration errors.
  .PARAMETER Source
    A dictionary containing Provider and optionally an Options dictionary.
  .OUTPUTS
    A binding with the provider script path, task-owned options, and borrowed service instances.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Dumplings.Core.ProviderRegistry]$Registry,
    [Parameter(Mandatory)]
    [ArgumentCompleter({
        param($c, $p, $w, $a, $b)
        if (Get-Command -Name Complete-DumplingsTaskName -ErrorAction Ignore) {
          Complete-DumplingsTaskName -WordToComplete $w
        }
      })]
    [string]$TaskName,
    [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()]$Source
  )

  try {
    if ($Source -isnot [Collections.IDictionary]) { throw 'Source must be a dictionary.' }
    $Keys = $Source.get_Keys()
    foreach ($Key in $Keys) {
      if ($Key -isnot [string] -or $Key -cnotin 'Provider', 'Options') { throw "Unknown Source field '$Key'." }
    }
    $ProviderId = $Source['Provider']
    if ($ProviderId -isnot [string] -or [string]::IsNullOrWhiteSpace($ProviderId)) {
      throw 'Source.Provider must be a non-empty provider ID string.'
    }
    $Options = [ordered]@{}
    if ($Keys -ccontains 'Options') {
      if ($Source['Options'] -isnot [Collections.IDictionary]) { throw 'Source.Options must be a dictionary.' }
      $Options = Copy-DumplingsTaskConfiguration $Source['Options']
    }

    $Descriptor = $Registry.Resolve('source', $ProviderId)
    if ($Descriptor.PSObject.TypeNames -notcontains 'Dumplings.Core.SourceProviderDescriptor') {
      throw "Provider '$ProviderId' was not registered as a source provider."
    }
    $Services = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($Capability in $Descriptor.Requires.get_Keys()) {
      $Services.Add($Capability, $Registry.Resolve($Capability, $Descriptor.Requires[$Capability]))
    }
    if ($Descriptor.ValidateOptionsPath) {
      $null = & $Descriptor.ValidateOptionsPath -Options $Options
    }
  } catch {
    throw [InvalidOperationException]::new("Task '$TaskName' has an invalid source: $($_.Exception.Message)", $_.Exception)
  }

  [pscustomobject]@{
    ScriptPath = $Descriptor.ScriptPath
    Options    = $Options
    Services   = $Services
  }
}

function Invoke-DumplingsTaskSource {
  <#
  .SYNOPSIS
    Invoke a bound source provider in the current runspace and pass through its output.
  .DESCRIPTION
    With no arguments, use the binding and scope installed by the worker for the current task.
    Standalone callers must supply both explicitly.
  .PARAMETER Binding
    The task source binding from Resolve-DumplingsTaskSource.
  .PARAMETER Scope
    The caller-owned task resource scope. This function does not dispose it.
  #>
  [CmdletBinding(DefaultParameterSetName = 'CurrentTask')]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Explicit')][pscustomobject]$Binding,
    [Parameter(Mandatory, ParameterSetName = 'Explicit')][Dumplings.Core.ResourceScope]$Scope
  )

  if ($PSCmdlet.ParameterSetName -eq 'CurrentTask') {
    $Storage = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
    if ($null -eq $Storage -or $null -eq $Storage['SourceBinding'] -or $Storage['TaskScope'] -isnot [Dumplings.Core.ResourceScope]) {
      throw 'No source binding and resource scope are set for the current task. Invoke inside a configured task or supply both -Binding and -Scope.'
    }
    $Binding = $Storage['SourceBinding']
    $Scope = $Storage['TaskScope']
  }

  & $Binding.ScriptPath -Options $Binding.Options -Services $Binding.Services -Scope $Scope
}

function Select-DumplingsAsset {
  <#
  .SYNOPSIS
    Select the first matching release asset and emit a diagnostic listing available assets when none matches.
  .PARAMETER Assets
    Collection of release asset objects (for example GitHub release assets).
  .PARAMETER NamePattern
    Regular expression matched against the asset name property.
  .PARAMETER ExcludePattern
    Optional regular expression rejecting matching asset names.
  .PARAMETER Predicate
    Optional scriptblock receiving each candidate asset as $_ and returning truthy on match.
  .PARAMETER NameProperty
    Property name holding the asset filename. Defaults to 'name'.
  .PARAMETER Label
    Optional human-readable selector label included in the error message (for example 'x64 installer').
  #>
  [CmdletBinding()]
  param (
    [AllowEmptyCollection()][AllowNull()][object[]]$Assets = @(),
    [string]$NamePattern,
    [string]$ExcludePattern,
    [scriptblock]$Predicate,
    [ValidateNotNullOrEmpty()][string]$NameProperty = 'name',
    [string]$Label
  )

  $Items = @($Assets | Where-Object { $null -ne $_ })
  $Names = [Collections.Generic.List[string]]::new()
  foreach ($Item in $Items) {
    $Name = if ($Item -is [Collections.IDictionary]) {
      [string]$Item[$NameProperty]
    } elseif ($Item.PSObject.Properties[$NameProperty]) {
      [string]$Item.$NameProperty
    } else {
      [string]$Item
    }
    $Names.Add($Name)
    if ($NamePattern -and $Name -notmatch $NamePattern) { continue }
    if ($ExcludePattern -and $Name -match $ExcludePattern) { continue }
    if ($Predicate) {
      $Matched = @($Item | Where-Object $Predicate).Count -gt 0
      if (-not $Matched) { continue }
    }
    return $Item
  }

  $Criteria = [Collections.Generic.List[string]]::new()
  if ($Label) { $Criteria.Add($Label) }
  if ($NamePattern) { $Criteria.Add("NamePattern='$NamePattern'") }
  if ($ExcludePattern) { $Criteria.Add("ExcludePattern='$ExcludePattern'") }
  $CriteriaText = if ($Criteria.Count) { " ($($Criteria -join ', '))" } else { '' }
  $Preview = @($Names | Select-Object -First 20)
  $Suffix = if ($Names.Count -gt 20) { ", ... (+$($Names.Count - 20) more)" } else { '' }
  $Available = if ($Preview.Count) { ($Preview -join ', ') + $Suffix } else { '<none>' }
  throw "No matching asset found${CriteriaText}. Available assets ($($Names.Count)): [$Available]."
}

function Test-HasMeaningfulReleaseBody {
  <#
  .SYNOPSIS
    Return true when a release body contains substantive notes or a usable Full Changelog link.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([AllowNull()][AllowEmptyString()][string]$Body)

  if ([string]::IsNullOrWhiteSpace($Body)) { return $false }
  foreach ($RawLine in ($Body -split '\r?\n')) {
    $Line = $RawLine.Trim()
    if ([string]::IsNullOrEmpty($Line)) { continue }
    if ($Line -match '^#{1,6}\s*(?i:what''?s\s+changed|changelog|release\s+notes|changes)\s*:?\s*$') { continue }
    if ($Line -match '^#{1,6}\s*(?:\*{1,2}|_{1,2})?(?i:full\s+changelog)\b') { continue }
    if ($Line -match '^v?\d+(?:\.\d+)+\.\.\.v?\d+(?:\.\d+)+$') { continue }
    if ($Line -match '^[-*_]{3,}\s*$') { continue }
    return $true
  }
  return $false
}

Export-ModuleMember -Function Register-DumplingsSourceProvider, Resolve-DumplingsTaskSource, Invoke-DumplingsTaskSource, Select-DumplingsAsset, Test-HasMeaningfulReleaseBody
