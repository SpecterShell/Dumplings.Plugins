# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

function ConvertTo-WinGetPublicationReleaseDate {
  <#
  .SYNOPSIS
    Normalize a release timestamp or date string into an ISO yyyy-MM-dd date string.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ($Time)

  $Culture = [Globalization.CultureInfo]::InvariantCulture
  $Date = [datetimeoffset]::MinValue
  if ($Time -is [DateOnly]) { return $Time.ToString('yyyy-MM-dd', $Culture) }
  if ($Time -is [datetimeoffset] -or $Time -is [datetime]) { return $Time.ToUniversalTime().ToString('yyyy-MM-dd', $Culture) }
  if ($Time -is [string] -and [datetimeoffset]::TryParse($Time, $Culture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$Date)) {
    return $Date.ToUniversalTime().ToString('yyyy-MM-dd', $Culture)
  }
}

function New-WinGetPublicationManifest {
  <#
  .SYNOPSIS
    Project a candidate release onto a repository's logical manifest baseline.
  .PARAMETER Task
    Task context containing candidate state and borrowed installer files.
  .PARAMETER Manifest
    Logical baseline from the selected reader. No repository operations occur here.
  .PARAMETER ManifestVersion
    Optional authoring policy supplied by the publication instance.
  .PARAMETER Services
    Optional installer update services, separate from repository bindings.
  .PARAMETER SkipInstallerAnalysis
    Preserve the caller's explicit analysis policy.
  .PARAMETER PreserveReleaseNotes
    Preserve existing locale release notes when performing an in-place/historical update.
  .PARAMETER Logger
    Task logger receiving a message and level.
  .OUTPUTS
    One updated logical manifest. Candidate installer entries are not mutated.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Projects in-memory data and delegates installer acquisition to the existing updater.')]
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)]$Manifest,
    [string]$ManifestVersion,
    [Collections.IDictionary]$Services,
    [switch]$SkipInstallerAnalysis,
    [switch]$PreserveReleaseNotes,
    [scriptblock]$Logger = { param($Message, $Level) Write-Verbose "[$Level] $Message" }
  )

  $Identifier = $Task.Config['WinGetNewPackageIdentifier'] ?? $Task.Config['WinGetNewIdentifier'] ?? $Task.Config['WinGetPackageIdentifier'] ?? $Task.Config['WinGetIdentifier']
  $Version = $Task.CurrentState.Contains('RealVersion') ? $Task.CurrentState.RealVersion : $Task.CurrentState.Version
  $Installers = Copy-Object $Task.CurrentState.Installer
  if ($Task.CurrentState['ReleaseTime']) {
    $Date = (ConvertTo-WinGetPublicationReleaseDate $Task.CurrentState.ReleaseTime) ?? (throw 'Invalid WinGet ReleaseTime.')
    foreach ($Installer in $Installers) {
      $Installer.ReleaseDate = if ($null -eq $Installer['ReleaseDate']) { $Date } else {
        (ConvertTo-WinGetPublicationReleaseDate $Installer['ReleaseDate']) ?? (throw 'Invalid installer ReleaseDate.')
      }
    }
  }
  $Options = @{}
  if ($Task.PSObject.Properties['InstallerFileEvidence']) { $Options.InstallerFileEvidence = $Task.InstallerFileEvidence }
  if ($Task.PSObject.Properties['InstallerVerifications'] -and $null -ne $Task.InstallerVerifications) { $Options.InstallerVerifications = $Task.InstallerVerifications }
  if ($Task.Config.Contains('InstallerVerification') -and $null -ne $Task.Config['InstallerVerification']) { $Options.InstallerVerificationConfig = $Task.Config['InstallerVerification'] }
  if ($Task.PSObject.Properties['Path'] -and -not [string]::IsNullOrWhiteSpace([string]$Task.Path)) { $Options.TaskRootPath = [string]$Task.Path }
  if ($Task.PSObject.Properties['InstallerSignatureRecords']) { $Options.SignatureTask = $Task }
  if ($Task.Config.Contains('WinGetInstallerAcquisitionPolicy')) { $Options.InstallerAcquisitionPolicy = $Task.Config['WinGetInstallerAcquisitionPolicy'] }
  if ($PSBoundParameters.ContainsKey('ManifestVersion')) {
    $Options.ManifestVersion = Get-WinGetAuthoringManifestVersion -ManifestVersion $ManifestVersion
  } elseif ($Task.Config.Contains('WinGetManifestVersion')) {
    $Options.ManifestVersion = Get-WinGetAuthoringManifestVersion -ManifestVersion $Task.Config['WinGetManifestVersion']
  }
  $EffectiveServices = @{}
  $TaskServices = if ($Task.PSObject.Properties['Services']) { $Task.Services } else { $null }
  if ($TaskServices -is [Collections.IDictionary]) {
    foreach ($SvcKey in 'WinGet.Download', 'Network.Web', 'WinGet.Update.Parser', 'WinGet.Update.Partial', 'Network.InstallerTracking.SidecarFetcher') {
      if ($TaskServices.Keys -ccontains $SvcKey) { $EffectiveServices[$SvcKey] = $TaskServices[$SvcKey] }
    }
  }
  if ($Services) {
    foreach ($SvcKey in $Services.Keys) { $EffectiveServices[$SvcKey] = $Services[$SvcKey] }
  }
  if ($EffectiveServices.Count -gt 0) { $Options.Services = $EffectiveServices }
  if ($SkipInstallerAnalysis) { $null = & $Logger 'Skipping installer analysis while generating WinGet manifests as configured' 'Info' }
  Update-WinGetManifest -Manifest $Manifest -NewPackageIdentifier $Identifier -PackageVersion $Version -InstallerEntries $Installers -LocaleEntries $Task.CurrentState.Locale -InstallerFiles $Task.InstallerFiles @Options -ReplaceInstallers:$Task.Config['WinGetReplaceMode'] -SkipInstallerAnalysis:$SkipInstallerAnalysis -PreserveReleaseNotes:$PreserveReleaseNotes -Logger $Logger
}

Export-ModuleMember -Function ConvertTo-WinGetPublicationReleaseDate, New-WinGetPublicationManifest
