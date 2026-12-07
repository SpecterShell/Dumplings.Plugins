# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

function Get-InstallerSignatureObservation {
  <#
  .SYNOPSIS
    Read the Authenticode signer and verification status without executing a file.
  .DESCRIPTION
    Uses Windows Authenticode, including its catalog preference. Records the one
    signer selected by that API, not every embedded or timestamp signature.
    Extraction errors and unsupported formats are Unknown, never Unsigned.
  .PARAMETER Path
    Caller-owned file, resolved against the PowerShell filesystem location.
    The function neither changes nor removes it and does not buffer its contents.
  .OUTPUTS
    Ordered dictionary: ObservedAt (UTC ISO 8601), Presence (Signed, Unsigned,
    Unknown), VerificationStatus,
    SignatureType, and optional certificate SHA256, Subject and Issuer. Certificate
    identity excludes timestamps and signature bytes. Verification is host-dependent.
  #>
  [OutputType([Collections.IDictionary])]
  param ([Parameter(Mandatory)][string]$Path)

  $ObservedAt = [DateTimeOffset]::UtcNow.ToString('o')
  $Observation = [ordered]@{ ObservedAt = $ObservedAt; Presence = 'Unknown'; VerificationStatus = 'ExtractionError'; SignatureType = 'None' }
  $Signature = $null
  try {
    $File = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($File -isnot [IO.FileInfo]) { throw 'Signature observation requires a filesystem file.' }
    $Signature = Get-AuthenticodeSignature -LiteralPath $File.FullName -ErrorAction Stop
    if ($null -eq $Signature) { return $Observation }
    $Observation.VerificationStatus = [string]$Signature.Status
    $Observation.SignatureType = [string]$Signature.SignatureType
    if ($Signature.SignerCertificate) {
      $Observation.Presence = 'Signed'
      $Observation.CertificateSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Signature.SignerCertificate.RawData))
      $Observation.Subject = [string]$Signature.SignerCertificate.Subject
      $Observation.Issuer = [string]$Signature.SignerCertificate.Issuer
    } elseif ($Signature.Status -eq 'NotSigned') {
      $Observation.Presence = 'Unsigned'
    }
  } catch {
    # Error text can contain local paths. Persist only the stable failure status.
    $Observation = [ordered]@{ ObservedAt = $ObservedAt; Presence = 'Unknown'; VerificationStatus = 'ExtractionError'; SignatureType = 'None' }
  } finally {
    foreach ($Name in 'SignerCertificate', 'TimeStamperCertificate') {
      if ($Signature -and $Signature.PSObject.Properties[$Name] -and $Signature.$Name -is [IDisposable]) { $Signature.$Name.Dispose() }
    }
  }
  return $Observation
}

function Get-InstallerSignatureVariantKey {
  <#
  .SYNOPSIS
    Identify an installer variant independently of its release URL and position.
  .PARAMETER Installer
    Effective manifest installer or task installer dictionary. Missing selectors
    remain empty, so a broad task selector and a concrete manifest have distinct keys.
  .PARAMETER Role
    Download for the container, or Nested for the first payload already selected
    by manifest analysis. Nested filenames may change between versions.
  .OUTPUTS
    SHA256 hex digest of the ordered locale, architecture, type, nested type,
    scope and role selectors. URLs, versions and temporary paths are excluded.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][Collections.IDictionary]$Installer, [ValidateSet('Download', 'Nested')][string]$Role = 'Download')
  $Selectors = [ordered]@{ Role = $Role }
  foreach ($Name in 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope') {
    $Selectors[$Name] = [string]$Installer[$Name]
  }
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($Selectors | ConvertTo-Json -Compress))))
}

$Script:InstallerSignatureHostAdapter = $null

function Register-InstallerSignatureHostAdapter {
  <#
  .SYNOPSIS
    Register task-host logging and state-data persistence callbacks for installer signature observation.
  #>
  [CmdletBinding()]
  param (
    [scriptblock]$LoggerFactory,
    [scriptblock]$GetTaskData,
    [scriptblock]$SaveTaskData
  )

  $Script:InstallerSignatureHostAdapter = @{
    LoggerFactory = $LoggerFactory
    GetTaskData   = $GetTaskData
    SaveTaskData  = $SaveTaskData
  }
}

function Get-InstallerSignatureLogger {
  param ($Task)

  # The standalone installer stage can observe signatures without task commands.
  $Adapter = $Script:InstallerSignatureHostAdapter
  if ($Task -and $Adapter -and $Adapter.LoggerFactory) {
    return & $Adapter.LoggerFactory $Task
  }
  { param($Message, $Level) if ($Level -eq 'Warning') { Write-Warning $Message } else { Write-Verbose $Message } }
}

function Get-PackageTaskSignatureHistory {
  param ($Task)

  if ($Task.Config.StateFormat -eq 2 -and $Task.PSObject.Properties['InstallerSignatureBaseline']) {
    return $Task.InstallerSignatureBaseline
  }
  return $Task.LastState['InstallerSignatures']
}

function Sync-PackageTaskInstallerSignature {
  <#
  .SYNOPSIS
    Carry signer observations into task data (v2) or current state and its saved log (v1).
  .DESCRIPTION
    V2 logs remain immutable. V1 only updates the signature section of a log
    written by this task instance. Evidence never enters manifest fields or
    requires downloading a file solely for signatures.
  .PARAMETER Task
    PackageTask owns the dictionaries and saved log. No file ownership transfers.
  .PARAMETER Logger
    Optional callback accepting message and level.
  .OUTPUTS
    None. Persistence failures log a warning and do not stop package updates.
  #>
  param ([Parameter(Mandatory)]$Task, $Logger)
  if (-not $Task.PSObject.Properties['InstallerSignatureRecords']) { return }
  try {
    $Records = [ordered]@{}
    $Previous = Get-PackageTaskSignatureHistory $Task
    if ($Previous -is [Collections.IDictionary] -and $Previous['SchemaVersion'] -eq 1 -and $Previous['Variants'] -is [Collections.IDictionary]) {
      foreach ($Key in $Previous.Variants.Keys) { $Records[$Key] = Copy-Object $Previous.Variants[$Key] }
    }
    foreach ($Key in $Task.InstallerSignatureRecords.Keys) { $Records[$Key] = Copy-Object $Task.InstallerSignatureRecords[$Key] }
    if ($Task.Config.StateFormat -eq 2) {
      # A detached effect view must not persist signer history on the owning task.
      if (-not $Task.PSObject.Properties['TaskData']) { return }
      if (-not $Global:DumplingsPreference.EnableWrite -or $Global:DumplingsPreference['Dry']) { return }
      $Adapter = $Script:InstallerSignatureHostAdapter
      if (-not $Adapter -or -not $Adapter.GetTaskData -or -not $Adapter.SaveTaskData) { return }
      $Data = & $Adapter.GetTaskData $Task
      if ($Records.Count -eq 0) {
        if (-not $Data.Contains('InstallerSignatures')) { return }
        $Data.Remove('InstallerSignatures')
      } else { $Data.InstallerSignatures = [ordered]@{ SchemaVersion = 1; Variants = $Records } }
      & $Adapter.SaveTaskData $Task
      return
    }
    if ($Records.Count -eq 0) {
      $Task.CurrentState.Remove('InstallerSignatures')
    } else { $Task.CurrentState['InstallerSignatures'] = [ordered]@{ SchemaVersion = 1; Variants = $Records } }
    if ($Global:DumplingsPreference['EnableWrite'] -and $Task.WrittenStatePath) {
      $Saved = Get-Content -LiteralPath $Task.WrittenStatePath -Raw -ErrorAction Stop | ConvertFrom-Yaml -Ordered
      if (Test-ObjectValueEqual $Saved['InstallerSignatures'] $Task.CurrentState['InstallerSignatures']) { return }
      if ($Records.Count -eq 0) { $Saved.Remove('InstallerSignatures') }
      else { $Saved['InstallerSignatures'] = $Task.CurrentState.InstallerSignatures }
      # Replacing an existing release log must not leave State.yaml pointing at
      # truncated YAML if serialization or the write fails.
      $TemporaryPath = Join-Path ([IO.Path]::GetDirectoryName($Task.WrittenStatePath)) ([IO.Path]::GetRandomFileName())
      try {
        $Saved | ConvertTo-Yaml -OutFile $TemporaryPath -Force -ErrorAction Stop
        [IO.File]::Move($TemporaryPath, $Task.WrittenStatePath, $true)
      } finally {
        if (Test-Path -LiteralPath $TemporaryPath) { Remove-Item -LiteralPath $TemporaryPath -Force -ErrorAction Continue }
      }
    }
  } catch {
    $Logger ??= Get-InstallerSignatureLogger $Task
    $null = $Logger.Invoke("Could not save installer signature observations: $($_.Exception.Message)", 'Warning')
  }
}

function Register-PackageTaskInstallerSignature {
  <#
  .SYNOPSIS
    Compare one installer signer with its previous observation and warn on changes.
  .DESCRIPTION
    Warning only. Inconclusive observations preserve the last comparable baseline.
    Multiple URLs with identical selectors in one run are ambiguous and retain the
    previous baseline instead of comparing unrelated artifacts. Observations are
    cached by file identity within the task; no process-wide ordering is assumed.
  .PARAMETER Task
    PackageTask owning runtime evidence and normal state persistence. Optional for
    standalone manifest updates, which report verification warnings without history.
  .PARAMETER Installer
    Installer selectors, including InstallerUrl for detecting ambiguous variants.
  .PARAMETER Path
    Complete caller-owned file. Task file evidence is keyed by absolute path.
    No execution, downloads, extraction or cleanup.
  .PARAMETER Role
    Download container or the Nested payload already selected by the updater.
  .PARAMETER Logger
    Callback accepting message and level. Defaults to task logging when available, otherwise Write-Warning/Write-Verbose.
  .OUTPUTS
    None. Extraction and persistence failures remain warnings.
  #>
  param (
    $Task,
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [Parameter(Mandatory)][string]$Path,
    [ValidateSet('Download', 'Nested')][string]$Role = 'Download',
    $Logger
  )
  $Logger ??= Get-InstallerSignatureLogger $Task
  try {
    $File = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($File -isnot [IO.FileInfo]) { return }
    $Evidence = if ($Task -and $Task.PSObject.Properties['InstallerFileEvidence'] -and $Task.InstallerFileEvidence -is [Collections.IDictionary]) {
      $Task.InstallerFileEvidence[$File.FullName]
    }
    if (!(Test-InstallerTrackingCompleteArtifact -File $File -Observation $Evidence)) {
      $null = $Logger.Invoke('Installer signature observation skipped: the local installer file is incomplete.', 'Verbose')
      return
    }
    $Key = Get-InstallerSignatureVariantKey -Installer $Installer -Role $Role
    $Label = "Installer signature [$Role/$($Installer['Architecture'])/$($Installer['Scope'])/$($Key.Substring(0, 12))]"
    $HasTask = $Task -and $Task.PSObject.Properties['InstallerSignatureRecords']
    $Identity = Get-InstallerTrackingFileIdentity -Path $Path
    if ($HasTask) {
      $Url = ([uri][string]$Installer['InstallerUrl']).AbsoluteUri
      $Ambiguous = $Task.InstallerSignatureSources.Contains($Key) -and $Task.InstallerSignatureSources[$Key] -cne $Url
      $CacheKey = "$Key|$Identity"
      if (-not $Ambiguous -and $Task.InstallerSignatureFiles.Contains($CacheKey)) { return }
      $Task.InstallerSignatureFiles[$CacheKey] = $true
      $Observation = if ($Task.InstallerSignatureFiles.Contains($Identity)) { $Task.InstallerSignatureFiles[$Identity] } else {
        $Value = Get-InstallerSignatureObservation -Path $Path
        $Task.InstallerSignatureFiles[$Identity] = $Value
        $Value
      }
      if ($Ambiguous) {
        if (-not $Task.InstallerSignatureFiles.Contains("ambiguous:$CacheKey")) {
          $Logger.Invoke("${Label}: ambiguous variant selectors; observed $($Observation.Presence)/$($Observation.VerificationStatus), signer comparison skipped.", 'Warning')
          $Task.InstallerSignatureFiles["ambiguous:$CacheKey"] = $true
        }
        # Discard this run's record so the persisted previous baseline survives.
        $Task.InstallerSignatureRecords.Remove($Key)
        $Task.InstallerSignatureSources[$Key] = $null
        Sync-PackageTaskInstallerSignature -Task $Task -Logger $Logger
        return
      }
      $Task.InstallerSignatureSources[$Key] = $Url
    } else { $Observation = Get-InstallerSignatureObservation -Path $Path }

    $Previous = $null
    if ($HasTask) {
      $History = Get-PackageTaskSignatureHistory $Task
      if ($History -is [Collections.IDictionary] -and $History['SchemaVersion'] -eq 1 -and $History['Variants'] -is [Collections.IDictionary]) { $Previous = $History.Variants[$Key] }
      if ($Task.InstallerSignatureRecords.Contains($Key)) { $Previous = $Task.InstallerSignatureRecords[$Key] }
    }
    $Baseline = if ($Previous -is [Collections.IDictionary]) { $Previous['Baseline'] } else { $null }
    $Comparable = ($Observation.Presence -ceq 'Signed' -and $Observation.VerificationStatus -ceq 'Valid') -or
    ($Observation.Presence -ceq 'Unsigned' -and $Observation.VerificationStatus -ceq 'NotSigned')
    if (!$Comparable) {
      $Logger.Invoke("${Label}: signature verification $($Observation.VerificationStatus) (presence $($Observation.Presence)); update continues.", 'Warning')
    } elseif ($Baseline) {
      if ($Baseline.Presence -eq 'Signed' -and $Observation.Presence -eq 'Unsigned') {
        $Logger.Invoke("${Label}: signature lost (signed -> unsigned); previous signer '$($Baseline.Subject)' [$($Baseline.CertificateSha256)]. Update continues.", 'Warning')
      } elseif ($Baseline.Presence -ne $Observation.Presence -or $Baseline['CertificateSha256'] -cne $Observation['CertificateSha256'] -or $Baseline.SignatureType -cne $Observation.SignatureType) {
        $Logger.Invoke("${Label}: signer changed from $($Baseline.Presence) '$($Baseline['Subject'])' [$($Baseline['CertificateSha256'])] to $($Observation.Presence) '$($Observation['Subject'])' [$($Observation['CertificateSha256'])]. Certificate renewal can cause this; update continues.", 'Warning')
      }
    } else {
      $Logger.Invoke("${Label}: initializing signer baseline ($($Observation.Presence)); no previous comparable observation.", 'Info')
    }
    if ($HasTask) {
      if ($Comparable) { $Baseline = $Observation }
      $Task.InstallerSignatureRecords[$Key] = [ordered]@{ Observation = $Observation; Baseline = $Baseline }
      Sync-PackageTaskInstallerSignature -Task $Task -Logger $Logger
    }
  } catch { $Logger.Invoke("Installer signature observation unavailable: $($_.Exception.Message). Update continues.", 'Warning') }
}

function Register-PackageTaskCachedInstallerSignature {
  <#
  .SYNOPSIS
    Observe files registered by a task, including tasks that never submit manifests.
  .PARAMETER Task
    PackageTask retaining ownership of InstallerFiles. Missing or incomplete files are skipped.
    Query selectors require concrete manifest evidence and are skipped here.
    Ambiguous duplicate selector sets retain their previous baseline.
  .PARAMETER Logger
    Optional callback accepting message and level.
  .OUTPUTS
    None. Repeated calls are idempotent for unchanged files.
  #>
  param ([Parameter(Mandatory)]$Task, $Logger)
  if (-not $Task.PSObject.Properties['InstallerSignatureRecords']) { return }
  $Logger ??= Get-InstallerSignatureLogger $Task
  foreach ($Installer in $Task.CurrentState.Installer) {
    if ($Installer.Contains('Query')) { continue }
    $Url = [string]$Installer['InstallerUrl']
    if ($Task.InstallerFiles.Contains($Url) -and (Test-Path -LiteralPath $Task.InstallerFiles[$Url])) {
      Register-PackageTaskInstallerSignature -Task $Task -Installer $Installer -Path $Task.InstallerFiles[$Url] -Logger $Logger
    }
  }
  Sync-PackageTaskInstallerSignature -Task $Task -Logger $Logger
}

Export-ModuleMember -Function Register-InstallerSignatureHostAdapter, Get-InstallerSignatureObservation, Get-InstallerSignatureVariantKey, Register-PackageTaskInstallerSignature, Register-PackageTaskCachedInstallerSignature, Sync-PackageTaskInstallerSignature
