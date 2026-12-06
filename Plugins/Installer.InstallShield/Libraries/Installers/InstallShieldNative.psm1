# SPDX-License-Identifier: Apache-2.0

# The independently staged adapter can use the MSI backend if it was staged too.
Import-CabinetDependency
$MsiPath = Join-Path $PSScriptRoot '../../../Installer.MSI/Libraries/Installers/MSI.psm1'
if ([IO.File]::Exists($MsiPath)) {
  Import-Module $MsiPath -Global -ErrorAction Stop
}
Import-Module (Join-Path $PSScriptRoot 'InstallShield.psm1') -Global -ErrorAction Stop

function Test-InstallShieldSetup {
  <#
  .SYNOPSIS
    Recognize the outer formats supported by the native InstallShield facade without extracting payloads.
  .PARAMETER Path
    The candidate executable, with any external media still beside it.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([Parameter(Mandatory)][string]$Path)

  try {
    $ResolvedPath = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
  } catch {
    return $false
  }

  $Stream = $null
  try {
    $Stream = [IO.File]::Open($ResolvedPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $IsPe = $Stream.Length -ge 2 -and $Stream.ReadByte() -eq 0x4D -and $Stream.ReadByte() -eq 0x5A
    $Stream.Position = 0

    if ($IsPe) {
      # 1. Modern overlay: PackageForTheWeb cabinet, encoded InstallShield/ISSetupStream, or plain records.
      $OverlayOffset = Get-PEOverlayOffset -Stream $Stream
      if ($OverlayOffset -gt 0 -and $OverlayOffset -lt $Stream.Length) {
        if ([Dumplings.InstallShield.InstallShieldOverlayExtractor]::ProbeOverlay($Stream, $OverlayOffset, 16MB, 4096)) {
          return $true
        }
      }

      # 2. Classic InstallShield 3 FILE resources probed directly from the open stream.
      try {
        foreach ($Resource in @(Get-PEResourceInfo -Path $ResolvedPath | Where-Object TypeName -CEQ 'FILE')) {
          if ([string]::IsNullOrWhiteSpace([string]$Resource.Name) -or $Resource.Size -le 4) { continue }
          if ([Dumplings.InstallShield.InstallShieldClassicExtractor]::ProbeStream($Stream, ($Resource.Offset + 4), ($Resource.Size - 4), $true)) {
            return $true
          }
        }
      } catch { $null = $_ }
    } else {
      # 3. Raw InstallShield 3 Setup30 archive.
      try {
        $RawInfo = Get-InstallShieldClassicArchiveInfo -Path $ResolvedPath
        if ($RawInfo -and $RawInfo.Entries.Count -gt 0) { return $true }
      } catch { $null = $_ }
    }
  } catch {
    return $false
  } finally {
    if ($Stream) { $Stream.Dispose() }
  }

  # 4. External-media classic archives beside a .exe launcher.
  if ([IO.Path]::GetExtension($ResolvedPath) -ieq '.exe') {
    $ParentDir = [IO.Path]::GetDirectoryName($ResolvedPath)
    if ($ParentDir) {
      foreach ($Sibling in @(Get-ChildItem -LiteralPath $ParentDir -File -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -imatch '^(?:setup\.pkg|_setup\.lib|.+\.z|.+\.\d+)$'
          })) {
        try {
          $SiblingInfo = Get-InstallShieldClassicArchiveInfo -Path $Sibling.FullName
          if ($SiblingInfo -and $SiblingInfo.Entries.Count -gt 0) { return $true }
        } catch { $null = $_ }
      }
    }
  }

  # 5. External media (Setup.ini + sibling MSI/script/cabinet) or InstallShield 3 runtime engine.
  try {
    if (& (Get-Module InstallShield) { param($P) Get-InstallShieldExternalMediaInfo -Path $P } $ResolvedPath) {
      return $true
    }
  } catch { $null = $_ }
  try {
    if (& (Get-Module InstallShield) { param($P) Get-InstallShieldClassicEngineInfo -Path $P } $ResolvedPath) {
      return $true
    }
  } catch { $null = $_ }

  return $false
}

function ConvertFrom-InstallShieldOwnedScratchPath {
  param (
    [AllowNull()][string]$Value,
    [string]$ScratchRoot,
    [string]$ScratchPrefix,
    [switch]$NullIfInside
  )

  if ([string]::IsNullOrEmpty($Value)) { return $Value }
  if ($Value.Equals($ScratchRoot, [StringComparison]::OrdinalIgnoreCase)) { return $null }
  if ($Value.StartsWith($ScratchPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    if ($NullIfInside) { return $null }
    return $Value.Substring($ScratchPrefix.Length)
  }
  return $Value
}

function ConvertFrom-InstallShieldOwnedScratchPathArray {
  param (
    [AllowNull()][object[]]$Values,
    [string]$ScratchRoot,
    [string]$ScratchPrefix
  )

  if ($null -eq $Values -or $Values.Count -eq 0) { return [string[]]@() }
  $Out = [string[]]::new($Values.Count)
  for ($Index = 0; $Index -lt $Values.Count; $Index++) {
    $Out[$Index] = ConvertFrom-InstallShieldOwnedScratchPath -Value ([string]$Values[$Index]) -ScratchRoot $ScratchRoot -ScratchPrefix $ScratchPrefix
  }
  return $Out
}

function Clear-InstallShieldOwnedScratchState {
  param (
    [Parameter(Mandatory)][psobject]$Result,
    [Parameter(Mandatory)][string]$ScratchRoot
  )

  $TrimmedRoot = [IO.Path]::GetFullPath($ScratchRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
  $ScratchPrefix = $TrimmedRoot + [IO.Path]::DirectorySeparatorChar

  $Result.ExtractedPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $Result.ExtractedPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
  $Result.ExtractedFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Result.ExtractedFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
  $Result.MsiFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Result.MsiFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
  $Result.InxFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Result.InxFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
  $Result.OblFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Result.OblFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
  $Result.CabFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Result.CabFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
  $Result.SfxFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Result.SfxFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix

  if ($Result.MsiPayloadSelection) {
    $Result.MsiPayloadSelection.SelectionRoot = ConvertFrom-InstallShieldOwnedScratchPath -Value $Result.MsiPayloadSelection.SelectionRoot -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
    $Result.MsiPayloadSelection.SetupIniResolvedPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $Result.MsiPayloadSelection.SetupIniResolvedPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
    $Result.MsiPayloadSelection.SelectedMsiResolvedPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $Result.MsiPayloadSelection.SelectedMsiResolvedPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
  }
  if ($Result.SelectedMsiInfo -and $Result.SelectedMsiInfo.PSObject.Properties['Path']) {
    $Result.SelectedMsiInfo.Path = ConvertFrom-InstallShieldOwnedScratchPath -Value $Result.SelectedMsiInfo.Path -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
  }
  if ($Result.PackageForTheWebInfo) {
    $Result.PackageForTheWebInfo.NestedSetupResolvedPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $Result.PackageForTheWebInfo.NestedSetupResolvedPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
  }
  if ($Result.AdvancedUiInfo) {
    if ($Result.AdvancedUiInfo.PSObject.Properties['Path']) {
      $Result.AdvancedUiInfo.Path = ConvertFrom-InstallShieldOwnedScratchPath -Value $Result.AdvancedUiInfo.Path -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
    }
    foreach ($Pkg in @($Result.AdvancedUiInfo.Packages)) {
      foreach ($PkgFile in @($Pkg.Files)) {
        if ($PkgFile -and $PkgFile.PSObject.Properties['ResolvedPath']) {
          $PkgFile.ResolvedPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $PkgFile.ResolvedPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
        }
      }
    }
  }
  foreach ($Pkg in @($Result.SuitePackages)) {
    foreach ($PkgFile in @($Pkg.Files)) {
      if ($PkgFile -and $PkgFile.PSObject.Properties['ResolvedPath']) {
        $PkgFile.ResolvedPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $PkgFile.ResolvedPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
      }
    }
  }
  if ($Result.InstallScriptInfo) {
    if ($Result.InstallScriptInfo.PSObject.Properties['CompiledScriptPath']) {
      $Result.InstallScriptInfo.CompiledScriptPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $Result.InstallScriptInfo.CompiledScriptPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
    }
    if ($Result.InstallScriptInfo.PSObject.Properties['Path'] -and $Result.InstallScriptInfo.Path -and $Result.InstallScriptInfo.Path.StartsWith($ScratchPrefix, [StringComparison]::OrdinalIgnoreCase)) {
      $Result.InstallScriptInfo.Path = $Result.Path
    }
  }
  if ($Result.InstallShieldCabinetSupport) {
    $Support = $Result.InstallShieldCabinetSupport
    $Support.ExtractionRoot = ConvertFrom-InstallShieldOwnedScratchPath -Value $Support.ExtractionRoot -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix -NullIfInside
    $Support.HeaderFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Support.HeaderFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
    $Support.CatalogFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Support.CatalogFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
    if ($Support.PSObject.Properties['ExtractedFiles']) {
      $Support.ExtractedFiles = ConvertFrom-InstallShieldOwnedScratchPathArray -Values $Support.ExtractedFiles -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
    }
    foreach ($CollectionName in 'SupportEntries', 'RegistrySets', 'RegistryWrites', 'CabinetFileGroups', 'CabinetComponents', 'MediaSetupTypes', 'MediaVersions', 'ShellFolders', 'Shortcuts') {
      foreach ($Item in @($Support.$CollectionName)) {
        if ($Item -and $Item.PSObject.Properties['HeaderPath']) {
          $Item.HeaderPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $Item.HeaderPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
        }
      }
    }
  }
  foreach ($CollectionName in 'RegistryWrites', 'MediaRegistrySets', 'MediaRegistryWrites', 'ConditionalMediaRegistryWrites', 'CabinetFileGroups', 'CabinetComponents', 'MediaSetupTypes', 'MediaShellFolders', 'MediaShortcuts', 'ConditionalMediaShortcuts') {
    foreach ($Item in @($Result.$CollectionName)) {
      if ($Item -and $Item.PSObject.Properties['HeaderPath']) {
        $Item.HeaderPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $Item.HeaderPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
      }
    }
  }
  foreach ($Prq in @($Result.PrerequisiteDefinitions)) {
    if ($Prq -and $Prq.PSObject.Properties['Path']) {
      $Prq.Path = ConvertFrom-InstallShieldOwnedScratchPath -Value $Prq.Path -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
    }
  }
  foreach ($PrqEv in @($Result.PrerequisiteEvidence)) {
    if ($PrqEv -and $PrqEv.Definition -and $PrqEv.Definition.PSObject.Properties['Path']) {
      $PrqEv.Definition.Path = ConvertFrom-InstallShieldOwnedScratchPath -Value $PrqEv.Definition.Path -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
    }
  }
  if ($Result.ElevationRequirementEvidence) {
    foreach ($Prq in @($Result.ElevationRequirementEvidence.SelectedAdministrativePrerequisites)) {
      if ($Prq -and $Prq.PSObject.Properties['Path']) {
        $Prq.Path = ConvertFrom-InstallShieldOwnedScratchPath -Value $Prq.Path -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
      }
    }
  }
  if ($Result.InstallShieldRelease) {
    foreach ($Ev in @($Result.InstallShieldRelease.Evidence)) {
      if ($Ev -and $Ev.PSObject.Properties['Detail'] -and $Ev.Detail -and $Ev.Detail.StartsWith($ScratchPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        $Ev.Detail = $Ev.Detail.Substring($ScratchPrefix.Length)
      }
    }
  }
  foreach ($Route in @($Result.InstallShieldStructuralRoutes)) {
    if ($Route -and $Route.Evidence -and $Route.Evidence.PSObject.Properties['HeaderPath']) {
      $Route.Evidence.HeaderPath = ConvertFrom-InstallShieldOwnedScratchPath -Value $Route.Evidence.HeaderPath -ScratchRoot $TrimmedRoot -ScratchPrefix $ScratchPrefix
    }
  }
  return $Result
}

function Get-InstallShieldSetupInfo {
  <#
  .SYNOPSIS
    Read native InstallShield metadata without writing beside the input by default.
  .PARAMETER Path
    The source executable.
  .PARAMETER DestinationPath
    Optional caller-owned extraction directory. When omitted, a private temporary
    scratch directory is created for inspection and removed before returning.
  .PARAMETER SuiteOnly
    Return the Advanced UI view, whose Path identifies the extracted Setup.xml
    when a caller-owned DestinationPath is supplied.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)][string]$Path, [string]$DestinationPath, [switch]$SuiteOnly)

  $OwnsDestination = [string]::IsNullOrWhiteSpace($DestinationPath)
  if ($OwnsDestination) { $DestinationPath = New-TempFolder }
  try {
    $Result = Get-InstallShieldInfo -Path $Path -DestinationPath $DestinationPath -ErrorAction Stop
    if ($OwnsDestination) {
      $Result = Clear-InstallShieldOwnedScratchState -Result $Result -ScratchRoot $DestinationPath
    }
    if (!$SuiteOnly) { return $Result }
    if (!$Result.AdvancedUiInfo) { throw 'The InstallShield installer is not Advanced UI media.' }
    return $Result.AdvancedUiInfo
  } finally {
    if ($OwnsDestination) { Remove-Item -LiteralPath $DestinationPath -Recurse -Force -ErrorAction SilentlyContinue }
  }
}

function Get-InstallShieldSuiteInfo {
  <#
  .SYNOPSIS
    Extract the executable's Setup.xml and return the native Advanced UI catalog.
  .PARAMETER Path
    The suite executable, not an already extracted Setup.xml file.
  .PARAMETER DestinationPath
    Optional caller-owned extraction directory. When omitted, temporary scratch
    files are removed before returning.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)][string]$Path, [string]$DestinationPath)

  Get-InstallShieldSetupInfo -Path $Path -DestinationPath $DestinationPath -SuiteOnly
}

function Get-InstallShieldSetupScriptInfo {
  <#
  .SYNOPSIS
    Read the InstallScript analysis chosen by the native installer facade.
  .PARAMETER Path
    The installer executable; raw .inx files are not outer installers.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)][string]$Path)

  InstallShieldInstallScript\Get-InstallShieldInstallScriptInfo -Path $Path
}

function Get-InstallShieldSetupMsi {
  <#
  .SYNOPSIS
    Read the MSI selected by Setup.ini without guessing which parcel a suite will run.
  .PARAMETER Path
    The installer executable.
  .PARAMETER Name
    Optional reviewed MSI name constraint supported by the native reader.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)][string]$Path, [string]$Name)

  $Scratch = New-TempFolder
  try {
    $Info = Get-InstallShieldInfo -Path $Path -DestinationPath $Scratch -ErrorAction Stop
    if ($Info.AdvancedUiInfo) { throw 'Advanced UI uses a suite catalog. Use AdvancedUI to inspect its MSI parcels.' }
    $Options = @{ Installer = $Info }
    if ($PSBoundParameters.ContainsKey('Name')) { $Options.Name = $Name }
    $Msi = Get-InstallShieldMsiInfo @Options -ErrorAction Stop
    if ($Msi.Path.StartsWith($Scratch + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
      $Msi.Path = $null
    }
    $Msi
  } finally { Remove-Item -LiteralPath $Scratch -Recurse -Force -ErrorAction SilentlyContinue }
}

function Expand-InstallShieldSetup {
  <#
  .SYNOPSIS
    Expand embedded InstallShield payloads without executing the launcher.
  .PARAMETER Path
    The source executable.
  .PARAMETER DestinationPath
    Caller-owned extraction directory. Defaults to a new temporary directory retained on success.
  .PARAMETER Name
    Native payload name or path wildcard.
  .PARAMETER CollisionAction
    Noninteractive collision behavior.
  .PARAMETER MaximumExpandedBytes
    Native aggregate decoded output limit in bytes.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][string]$Path,
    [string]$DestinationPath,
    [string]$Name = '*',
    [ValidateSet('Error', 'Skip', 'Overwrite', 'Rename')][string]$CollisionAction = 'Rename',
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumExpandedBytes = 8GB
  )

  $OwnsDestination = [string]::IsNullOrWhiteSpace($DestinationPath)
  if ($OwnsDestination) { $DestinationPath = New-TempFolder }
  try {
    Expand-InstallShieldInstaller -Path $Path -DestinationPath $DestinationPath -Name $Name `
      -CollisionAction $CollisionAction -MaximumExpandedBytes $MaximumExpandedBytes -ErrorAction Stop
  } catch {
    if ($OwnsDestination) { Remove-Item -LiteralPath $DestinationPath -Recurse -Force -ErrorAction SilentlyContinue }
    throw
  }
}

Export-ModuleMember -Function Test-InstallShieldSetup, Get-InstallShieldSetupInfo, Get-InstallShieldSuiteInfo, Get-InstallShieldSetupScriptInfo, Get-InstallShieldSetupMsi, Expand-InstallShieldSetup
