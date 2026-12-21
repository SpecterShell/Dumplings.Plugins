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

  $HasKey = {
    param ($Target, [string]$Name)
    if ($Target -is [Collections.IDictionary]) { return ([Collections.IDictionary]$Target).Contains($Name) }
    return $false
  }
  $ReadField = {
    param ($Target, [string]$Name)
    if ($null -eq $Target) { return $null }
    if ($Target -is [Collections.IDictionary]) {
      if (([Collections.IDictionary]$Target).Contains($Name)) { return , $Target[$Name] }
      return $null
    }
    $Prop = $Target.PSObject.Properties[$Name]
    if ($Prop) { return , $Prop.Value }
    return $null
  }

  $TaskCfg = & $ReadField $Task 'Config'
  $TaskState = & $ReadField $Task 'CurrentState'
  $Identifier = (& $ReadField $TaskCfg 'WinGetNewPackageIdentifier') ?? (& $ReadField $TaskCfg 'WinGetIdentifier')
  $Version = if (& $HasKey $TaskState 'RealVersion') { $TaskState['RealVersion'] } else { & $ReadField $TaskState 'Version' }
  $Installers = Copy-Object (& $ReadField $TaskState 'Installer')
  $ReleaseTimeVal = & $ReadField $TaskState 'ReleaseTime'
  if ($ReleaseTimeVal) {
    $Date = (ConvertTo-WinGetPublicationReleaseDate $ReleaseTimeVal) ?? (throw 'Invalid WinGet ReleaseTime.')
    foreach ($Installer in $Installers) {
      $InstReleaseDate = & $ReadField $Installer 'ReleaseDate'
      $Installer.ReleaseDate = if ($null -eq $InstReleaseDate) { $Date } else {
        (ConvertTo-WinGetPublicationReleaseDate $InstReleaseDate) ?? (throw 'Invalid installer ReleaseDate.')
      }
    }
  }
  $Options = @{}
  $FileEv = & $ReadField $Task 'InstallerFileEvidence'
  if ($null -ne $FileEv) { $Options.InstallerFileEvidence = $FileEv }
  $InstVer = & $ReadField $Task 'InstallerVerifications'
  if ($null -ne $InstVer) { $Options.InstallerVerifications = $InstVer }
  if ((& $HasKey $TaskCfg 'InstallerVerification') -and $null -ne $TaskCfg['InstallerVerification']) { $Options.InstallerVerificationConfig = $TaskCfg['InstallerVerification'] }
  $TaskPathVal = [string](& $ReadField $Task 'Path')
  if (-not [string]::IsNullOrWhiteSpace($TaskPathVal)) { $Options.TaskRootPath = $TaskPathVal }
  if (($Task -is [Collections.IDictionary] -and ([Collections.IDictionary]$Task).Contains('InstallerSignatureRecords')) -or $Task.PSObject.Properties['InstallerSignatureRecords']) { $Options.SignatureTask = $Task }
  if (& $HasKey $TaskCfg 'WinGetInstallerAcquisitionPolicy') { $Options.InstallerAcquisitionPolicy = Resolve-InstallerAcquisitionPolicy -Policy $TaskCfg['WinGetInstallerAcquisitionPolicy'] }
  if ($PSBoundParameters.ContainsKey('ManifestVersion')) {
    $Options.ManifestVersion = Get-WinGetAuthoringManifestVersion -ManifestVersion $ManifestVersion
  } elseif (& $HasKey $TaskCfg 'WinGetManifestVersion') {
    $Options.ManifestVersion = Get-WinGetAuthoringManifestVersion -ManifestVersion $TaskCfg['WinGetManifestVersion']
  }
  $EffectiveServices = @{}
  $TaskServices = & $ReadField $Task 'Services'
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
  $ReplaceMode = [bool](& $ReadField $TaskCfg 'WinGetReplaceMode')
  $PruneUnmatched = $false
  if (& $HasKey $TaskCfg 'WinGetPruneUnmatchedInstallers') {
    if ($TaskCfg['WinGetPruneUnmatchedInstallers'] -isnot [bool]) {
      throw 'Task WinGetPruneUnmatchedInstallers must be a boolean.'
    }
    $PruneUnmatched = [bool]$TaskCfg['WinGetPruneUnmatchedInstallers']
  }
  if ($ReplaceMode -and $PruneUnmatched) {
    throw 'WinGetReplaceMode and WinGetPruneUnmatchedInstallers cannot both be enabled.'
  }
  $TaskFiles = (& $ReadField $Task 'InstallerFiles') ?? @{}
  Update-WinGetManifest -Manifest $Manifest -NewPackageIdentifier $Identifier -PackageVersion $Version -InstallerEntries $Installers -LocaleEntries (& $ReadField $TaskState 'Locale') -InstallerFiles $TaskFiles @Options -ReplaceInstallers:$ReplaceMode -PruneUnmatchedInstallers:$PruneUnmatched -SkipInstallerAnalysis:$SkipInstallerAnalysis -PreserveReleaseNotes:$PreserveReleaseNotes -Logger $Logger
}

Export-ModuleMember -Function ConvertTo-WinGetPublicationReleaseDate, New-WinGetPublicationManifest
