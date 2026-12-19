# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

$Script:SignatureChainDiagnostics = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)

function Format-InstallerSignatureDisplayText {
  param ([AllowNull()][string]$Value, [int]$MaxLength = 160)
  if ([string]::IsNullOrWhiteSpace($Value)) { return '' }
  $Clean = [regex]::Replace($Value, '[\x00-\x1F\x7F\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]+', ' ')
  $Clean = [regex]::Replace($Clean, '\s+', ' ').Trim()
  if ($Clean.Length -gt $MaxLength) {
    return $Clean.Substring(0, $MaxLength - 3) + '...'
  }
  return $Clean
}

function Get-InstallerSignatureChainDiagnostic {
  param ($Certificate)
  if ($Certificate -isnot [Security.Cryptography.X509Certificates.X509Certificate2]) { return $null }
  $Chain = [Security.Cryptography.X509Certificates.X509Chain]::new()
  try {
    $Chain.ChainPolicy.RevocationMode = [Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    $Chain.ChainPolicy.VerificationFlags = [Security.Cryptography.X509Certificates.X509VerificationFlags]::NoFlag
    $null = $Chain.ChainPolicy.ApplicationPolicy.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.3'))
    $null = $Chain.Build($Certificate)
    $Flags = [Collections.Generic.List[string]]::new()
    $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($StatusItem in $Chain.ChainStatus) {
      $Name = [string]$StatusItem.Status
      if (-not [string]::IsNullOrWhiteSpace($Name) -and $Name -ine 'NoError' -and $Seen.Add($Name)) {
        $Flags.Add($Name)
      }
    }
    if ($Flags.Count -gt 0) { return ($Flags -join ', ') }
    return $null
  } catch {
    return $null
  } finally {
    $Chain.Dispose()
  }
}

function Test-InstallerSignatureNestedFileEligible {
  <#
  .SYNOPSIS
    Determine whether a declared nested archive member is eligible for Authenticode observation.
  #>
  [OutputType([bool])]
  param ([Parameter(Mandatory)][AllowEmptyString()][string]$RelativeFilePath)
  if ([string]::IsNullOrWhiteSpace($RelativeFilePath)) { return $false }
  $Extension = [IO.Path]::GetExtension($RelativeFilePath.Replace('\', '/')).ToLowerInvariant()
  if ([string]::IsNullOrEmpty($Extension)) { return $true }
  return $Extension -cin @(
    '.exe', '.dll', '.msi', '.msp', '.mst', '.cab', '.cat', '.ocx', '.sys', '.scr', '.cpl', '.drv', '.ax', '.efi',
    '.ps1', '.psm1', '.psd1', '.ps1xml',
    '.appx', '.msix', '.appxbundle', '.msixbundle'
  )
}

function Resolve-InstallerSignatureNestedIdentity {
  <#
  .SYNOPSIS
    Compute a stable, OS-independent nested payload identity for variant keying.
  .DESCRIPTION
    Prefers a unique PortableCommandAlias when present, otherwise falls back to the
    normalized exact archive-relative path with an explicit alias-vs-path discriminator.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$NestedFile,
    [Collections.Generic.HashSet[string]]$DuplicateAliases
  )

  $Alias = if (Test-InstallerSigKey $NestedFile 'PortableCommandAlias') { [string]$NestedFile['PortableCommandAlias'] } else { '' }
  if (-not [string]::IsNullOrWhiteSpace($Alias)) {
    $NormalizedAlias = $Alias.Trim().ToLowerInvariant()
    if ($null -eq $DuplicateAliases -or -not $DuplicateAliases.Contains($NormalizedAlias)) {
      return "alias:$NormalizedAlias"
    }
  }
  $RawPath = if (Test-InstallerSigKey $NestedFile 'RelativeFilePath') { [string]$NestedFile['RelativeFilePath'] } else { '' }
  $NormalizedPath = try {
    ConvertTo-NormalizedArchiveRelativePath -RelativePath $RawPath
  } catch {
    $RawPath.Trim().Replace('\', '/').TrimStart('/')
  }
  return "path:$($NormalizedPath.ToLowerInvariant())"
}

function Test-InstallerSignatureContainerSkipped {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [Parameter(Mandatory)][string]$Path,
    [ValidateSet('Download', 'Nested')][string]$Role = 'Download'
  )

  if ($Role -cne 'Download') { return $false }
  $DeclaredType = if (Test-InstallerSigKey $Installer 'InstallerType') { [string]$Installer['InstallerType'] } else { '' }
  if ($DeclaredType -ieq 'zip') { return $true }
  if ($DeclaredType -iin @('appx', 'msix')) { return $false }
  if ([string]::IsNullOrWhiteSpace($DeclaredType)) {
    $Container = Get-InstallerArchiveContainerKind -Path $Path
    if ($Container -and $Container.Kind -ceq 'PlainZip') { return $true }
  }
  return $false
}

function Resolve-WindowsAppxVerificationExtension {
  param (
    [Parameter(Mandatory)][IO.FileInfo]$File,
    [string]$InstallerType,
    [string]$SourceUri
  )

  $ExistingExt = $File.Extension.ToLowerInvariant()
  if ($ExistingExt -cin @('.appx', '.msix', '.appxbundle', '.msixbundle')) { return $null }
  if ($ExistingExt -cin @('.exe', '.dll', '.msi', '.msp', '.mst', '.cab', '.cat', '.ocx', '.sys', '.ps1', '.psm1', '.psd1', '.ps1xml')) { return $null }

  $Container = Get-InstallerArchiveContainerKind -Path $File.FullName
  if ($null -eq $Container) { return $null }
  $UriExt = ''
  if (-not [string]::IsNullOrWhiteSpace($SourceUri)) {
    $ParsedUri = $null
    if ([uri]::TryCreate($SourceUri, [UriKind]::Absolute, [ref]$ParsedUri)) {
      $UriExt = [IO.Path]::GetExtension($ParsedUri.AbsolutePath).ToLowerInvariant()
    }
  }
  if ($Container.Kind -ceq 'AppxBundle') {
    if ($UriExt -ceq '.appxbundle') { return '.appxbundle' }
    if ($UriExt -ceq '.msixbundle') { return '.msixbundle' }
    return ($InstallerType -ieq 'appx') ? '.appxbundle' : '.msixbundle'
  }
  if ($Container.Kind -ceq 'AppxPackage') {
    if ($UriExt -ceq '.appx') { return '.appx' }
    if ($UriExt -ceq '.msix') { return '.msix' }
    return ($InstallerType -ieq 'appx') ? '.appx' : '.msix'
  }
  return $null
}

function New-InstallerSignatureVerificationAlias {
  param (
    [Parameter(Mandatory)][string]$SourcePath,
    [Parameter(Mandatory)][string]$Extension,
    [long]$MaximumCopyBytes = 2147483648
  )

  $AliasDir = New-TempFolder
  $AliasPath = Join-Path $AliasDir ("verify$Extension")
  try {
    try {
      $null = New-Item -ItemType HardLink -Path $AliasPath -Target $SourcePath -ErrorAction Stop
    } catch {
      Import-InstallerInfrastructure
      $Source = [IO.File]::Open($SourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
      $Dest = $null
      try {
        if ($Source.Length -gt $MaximumCopyBytes) {
          throw "Verification alias exceeds the $MaximumCopyBytes-byte copy limit."
        }
        $Dest = [IO.File]::Open($AliasPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $null = [Dumplings.InstallerInfrastructure.BinaryIO]::CopyBounded($Source, $Dest, $MaximumCopyBytes, $Source.Length)
      } finally {
        if ($Dest) { $Dest.Dispose() }
        if ($Source) { $Source.Dispose() }
      }
    }
    return [pscustomobject]@{ Directory = $AliasDir; Path = $AliasPath }
  } catch {
    Remove-Item -LiteralPath $AliasDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
  }
}

function Get-InstallerSignatureObservation {
  <#
  .SYNOPSIS
    Read the Authenticode signer and verification status without executing a file.
  .DESCRIPTION
    Uses Windows Authenticode (including its catalog preference) on Windows, creating a
    short-lived extension-bearing alias when verifying extensionless AppX/MSIX packages
    or bundles. On non-Windows hosts (or with -PortableOnly), extracts embedded PE or
    AppX/MSIX CMS signer metadata as UnverifiedPortable without fabricating Valid or
    Unsigned baselines. Extraction errors and unsupported formats are Unknown, never Unsigned.
  .PARAMETER Path
    Caller-owned file, resolved against the PowerShell filesystem location.
    The function neither changes nor removes it and does not buffer its contents.
  .PARAMETER InstallerType
    Optional effective installer type hint (used only to select .appx vs .msix alias extension).
  .PARAMETER SourceUri
    Optional source URI hint (used only to select .appx/.msix/.appxbundle/.msixbundle extension).
  .PARAMETER PortableOnly
    Force cross-platform portable CMS metadata extraction even on Windows.
  .OUTPUTS
    Ordered dictionary: ObservedAt (UTC ISO 8601), Presence (Signed, Unsigned,
    Unknown), VerificationStatus,
    SignatureType, and optional certificate SHA256, Subject and Issuer. Certificate
    identity excludes timestamps and signature bytes. Verification is host-dependent.
  #>
  [OutputType([Collections.IDictionary])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [string]$InstallerType,
    [string]$SourceUri,
    [switch]$PortableOnly
  )

  $ObservedAt = [DateTimeOffset]::UtcNow.ToString('o')
  $Observation = [ordered]@{ ObservedAt = $ObservedAt; Presence = 'Unknown'; VerificationStatus = 'ExtractionError'; SignatureType = 'None' }
  $Signature = $null
  $Alias = $null
  try {
    $File = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($File -isnot [IO.FileInfo]) { throw 'Signature observation requires a filesystem file.' }

    if ($IsWindows -and -not $PortableOnly -and (Get-Command -Name 'Get-AuthenticodeSignature' -ErrorAction Ignore)) {
      $TargetPath = $File.FullName
      $AliasExt = Resolve-WindowsAppxVerificationExtension -File $File -InstallerType $InstallerType -SourceUri $SourceUri
      if ($AliasExt) {
        $Alias = New-InstallerSignatureVerificationAlias -SourcePath $File.FullName -Extension $AliasExt
        $TargetPath = $Alias.Path
      }
      $Signature = Get-AuthenticodeSignature -LiteralPath $TargetPath -ErrorAction Stop
      if ($null -eq $Signature) { return $Observation }
      $Observation.VerificationStatus = [string]$Signature.Status
      $Observation.SignatureType = [string]$Signature.SignatureType
      if ($Signature.SignerCertificate) {
        $Observation.Presence = 'Signed'
        $Observation.CertificateSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Signature.SignerCertificate.RawData))
        $Observation.Subject = [string]$Signature.SignerCertificate.Subject
        $Observation.Issuer = [string]$Signature.SignerCertificate.Issuer
        if ($Observation.VerificationStatus -cne 'Valid') {
          $ChainDiag = Get-InstallerSignatureChainDiagnostic -Certificate $Signature.SignerCertificate
          if ($ChainDiag) {
            if ($Script:SignatureChainDiagnostics.Count -ge 64) { $Script:SignatureChainDiagnostics.Clear() }
            $Script:SignatureChainDiagnostics[$Observation.CertificateSha256] = $ChainDiag
          }
        }
      } elseif ($Signature.Status -eq 'NotSigned') {
        $Observation.Presence = 'Unsigned'
      }
      return $Observation
    }

    # Portable non-Windows (or -PortableOnly) CMS metadata observation.
    # Never fabricates Valid or Unsigned baselines; preserves Windows baselines.
    $Portable = Get-InstallerPortableAuthenticodeMetadata -Path $File.FullName
    if ($Portable -is [Collections.IDictionary]) {
      if ($Portable['Status'] -ceq 'SignedUnverified' -and $Portable['CertificateSha256']) {
        $Observation.Presence = 'Signed'
        $Observation.VerificationStatus = 'UnverifiedPortable'
        $Observation.SignatureType = 'Authenticode'
        $Observation.CertificateSha256 = [string]$Portable['CertificateSha256']
        $Observation.Subject = [string]$Portable['Subject']
        $Observation.Issuer = [string]$Portable['Issuer']
      } elseif ($Portable['Status'] -ceq 'NoEmbeddedSignature') {
        $Observation.Presence = 'Unknown'
        $Observation.VerificationStatus = 'UnverifiedPortable'
        $Observation.SignatureType = 'None'
      } elseif ($Portable['Status'] -ceq 'UnsupportedFormat') {
        $Observation.Presence = 'Unknown'
        $Observation.VerificationStatus = 'UnsupportedFormat'
        $Observation.SignatureType = 'None'
      }
    }
  } catch {
    # Error text can contain local paths. Persist only the stable failure status.
    $Observation = [ordered]@{ ObservedAt = $ObservedAt; Presence = 'Unknown'; VerificationStatus = 'ExtractionError'; SignatureType = 'None' }
  } finally {
    foreach ($Name in 'SignerCertificate', 'TimeStamperCertificate') {
      if ($Signature -and $Signature.PSObject.Properties[$Name] -and $Signature.$Name -is [IDisposable]) { $Signature.$Name.Dispose() }
    }
    if ($Alias -and $Alias.Directory) {
      Remove-Item -LiteralPath $Alias.Directory -Recurse -Force -ErrorAction SilentlyContinue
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
    Download for the container, or Nested for a payload selected from an archive.
  .PARAMETER NestedIdentity
    Optional stable identity (e.g. 'alias:uv' or 'path:bin/okular.exe') used for
    portable or multi-executable nested payloads. Omitted for single non-portable
    nested installers so existing baselines remain byte-for-byte compatible.
  .OUTPUTS
    SHA256 hex digest of the ordered locale, architecture, type, nested type,
    scope, role, and optional nested-identity selectors. URLs, versions and
    temporary paths are excluded.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [ValidateSet('Download', 'Nested')][string]$Role = 'Download',
    [string]$NestedIdentity
  )
  $Selectors = [ordered]@{ Role = $Role }
  foreach ($Name in 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope') {
    $Selectors[$Name] = [string]$Installer[$Name]
  }
  if ($Role -ceq 'Nested' -and -not [string]::IsNullOrWhiteSpace($NestedIdentity)) {
    $Selectors['NestedIdentity'] = $NestedIdentity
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

function Test-InstallerSigKey {
  param ($Target, [string]$Name)
  return $Target -is [Collections.IDictionary] -and ([Collections.IDictionary]$Target).Contains($Name)
}

function Test-InstallerSigFieldPresent {
  param ($Target, [string]$Name)
  if ($null -eq $Target) { return $false }
  if ($Target -is [Collections.IDictionary]) { return ([Collections.IDictionary]$Target).Contains($Name) }
  return $null -ne $Target.PSObject.Properties[$Name]
}

function Get-InstallerSigField {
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

function Expand-InstallerSignatureEntry {
  param ([AllowNull()]$Entry)
  if ($Entry -isnot [Collections.IDictionary]) { return $Entry }
  $Expanded = Copy-Object $Entry
  $Presence = [string](Get-InstallerSigField $Expanded 'Presence')
  if ($Presence -ceq 'Unsigned') {
    if (-not (Test-InstallerSigKey $Expanded 'VerificationStatus')) {
      $Expanded['VerificationStatus'] = 'NotSigned'
    }
    if (-not (Test-InstallerSigKey $Expanded 'SignatureType')) {
      $Expanded['SignatureType'] = 'None'
    }
  }
  return $Expanded
}

function ConvertTo-CompactInstallerSignatureEntry {
  param ([AllowNull()]$Entry)
  if ($Entry -isnot [Collections.IDictionary]) { return $Entry }
  $Expanded = Expand-InstallerSignatureEntry -Entry $Entry
  $Compact = [ordered]@{}
  $Presence = [string](Get-InstallerSigField $Expanded 'Presence')
  $VerStatus = [string](Get-InstallerSigField $Expanded 'VerificationStatus')
  $SigType = [string](Get-InstallerSigField $Expanded 'SignatureType')
  $IsStandardUnsigned = (
    $Presence -ceq 'Unsigned' -and
    $VerStatus -ceq 'NotSigned' -and
    $SigType -ceq 'None' -and
    [string]::IsNullOrWhiteSpace([string](Get-InstallerSigField $Expanded 'CertificateSha256')) -and
    [string]::IsNullOrWhiteSpace([string](Get-InstallerSigField $Expanded 'Subject')) -and
    [string]::IsNullOrWhiteSpace([string](Get-InstallerSigField $Expanded 'Issuer'))
  )
  foreach ($Pair in ([Collections.IDictionary]$Expanded).GetEnumerator()) {
    $KeyName = [string]$Pair.Key
    if ($IsStandardUnsigned -and ($KeyName -ceq 'VerificationStatus' -or $KeyName -ceq 'SignatureType')) {
      continue
    }
    $Compact[$KeyName] = Copy-Object $Pair.Value
  }
  return $Compact
}

function ConvertTo-CompactInstallerSignatureVariant {
  param ([AllowNull()]$Variant)
  if ($Variant -isnot [Collections.IDictionary]) { return $Variant }
  $HasObs = Test-InstallerSigKey $Variant 'Observation'
  $HasBase = Test-InstallerSigKey $Variant 'Baseline'
  $RawObs = if ($HasObs) { Get-InstallerSigField $Variant 'Observation' } else { $null }
  $RawBase = if ($HasBase) { Get-InstallerSigField $Variant 'Baseline' } else { $null }
  $NormObs = Expand-InstallerSignatureEntry -Entry $RawObs
  $NormBase = Expand-InstallerSignatureEntry -Entry $RawBase
  $Out = [ordered]@{}
  if ($null -ne $NormBase) {
    $CompactBase = ConvertTo-CompactInstallerSignatureEntry -Entry $NormBase
    if ($null -eq $NormObs -or (Test-ObjectValueEqual $NormObs $NormBase)) {
      $Out['Baseline'] = $CompactBase
    } else {
      $Out['Observation'] = ConvertTo-CompactInstallerSignatureEntry -Entry $NormObs
      $Out['Baseline'] = $CompactBase
    }
  } else {
    if ($HasObs) { $Out['Observation'] = ConvertTo-CompactInstallerSignatureEntry -Entry $NormObs }
    $Out['Baseline'] = $null
  }
  return $Out
}

function Get-PackageTaskSignatureHistory {
  param ($Task)

  return (Get-InstallerSigField $Task 'InstallerSignatureBaseline')
}

function Sync-PackageTaskInstallerSignature {
  <#
  .SYNOPSIS
    Persist signer observations into task data (Data.yaml).
  .DESCRIPTION
    Release logs remain immutable. Evidence never enters manifest fields or
    requires downloading a file solely for signatures.
  .PARAMETER Task
    PackageTask owning runtime signature records and task data. No file ownership transfers.
  .PARAMETER Logger
    Optional callback accepting message and level.
  .OUTPUTS
    None. Persistence failures log a warning and do not stop package updates.
  #>
  param ([Parameter(Mandatory)]$Task, $Logger)
  $TaskRecords = Get-InstallerSigField $Task 'InstallerSignatureRecords'
  if ($TaskRecords -isnot [Collections.IDictionary]) { return }
  try {
    $Records = [ordered]@{}
    $Previous = Get-PackageTaskSignatureHistory $Task
    if ($Previous -is [Collections.IDictionary] -and (Test-InstallerSigKey $Previous 'SchemaVersion') -and $Previous['SchemaVersion'] -eq 1 -and (Test-InstallerSigKey $Previous 'Variants') -and $Previous['Variants'] -is [Collections.IDictionary]) {
      $PrevVariants = $Previous['Variants']
      foreach ($Key in $PrevVariants.Keys) { $Records[$Key] = ConvertTo-CompactInstallerSignatureVariant -Variant $PrevVariants[$Key] }
    }
    foreach ($Key in $TaskRecords.Keys) { $Records[$Key] = ConvertTo-CompactInstallerSignatureVariant -Variant $TaskRecords[$Key] }
    # A detached effect view, script-text task, or pathless child must not persist signer history on disk.
    if (Test-InstallerSigFieldPresent $Task 'StateOwner') {
      if ($null -eq (Get-InstallerSigField $Task 'StateOwner')) { return }
    }
    if ([bool](Get-InstallerSigField $Task 'IsDynamic')) { return }
    if (-not (Test-InstallerSigFieldPresent $Task 'TaskData')) { return }
    if (-not [string]::IsNullOrWhiteSpace([string](Get-InstallerSigField $Task 'ScriptText'))) { return }
    $HasScriptPath = -not [string]::IsNullOrWhiteSpace([string](Get-InstallerSigField $Task 'ScriptPath'))
    $HasTaskPath = -not [string]::IsNullOrWhiteSpace([string](Get-InstallerSigField $Task 'Path'))
    if (-not $HasScriptPath -and -not $HasTaskPath) { return }
    if (-not $Global:DumplingsPreference -or -not (Get-InstallerSigField $Global:DumplingsPreference 'EnableWrite') -or (Get-InstallerSigField $Global:DumplingsPreference 'Dry')) { return }
    $Adapter = $Script:InstallerSignatureHostAdapter
    if (-not $Adapter -or -not $Adapter.GetTaskData -or -not $Adapter.SaveTaskData) { return }
    $Data = & $Adapter.GetTaskData $Task
    if ($Records.Count -eq 0) {
      if (-not (Test-InstallerSigKey $Data 'InstallerSignatures')) { return }
      $null = $Data.Remove('InstallerSignatures')
    } else { $Data['InstallerSignatures'] = [ordered]@{ SchemaVersion = 1; Variants = $Records } }
    & $Adapter.SaveTaskData $Task
  } catch {
    $Logger ??= Get-InstallerSignatureLogger $Task
    $null = $Logger.Invoke("Could not save installer signature observations ($($_.Exception.GetType().Name)).", 'Warning')
  }
}

function Register-PackageTaskInstallerSignature {
  <#
  .SYNOPSIS
    Compare one installer signer with its previous observation and warn on changes.
  .DESCRIPTION
    Warning only. Inconclusive observations preserve the last comparable baseline.
    Ordinary ZIP archive containers are skipped so non-Authenticode containers do not
    emit spurious UnknownError warnings; nested payloads inside ZIPs are observed under
    Role = Nested. Multiple URLs with identical selectors in one run are ambiguous and
    retain the previous baseline instead of comparing unrelated artifacts. Observations
    are cached by file identity within the task; no process-wide ordering is assumed.
  .PARAMETER Task
    PackageTask owning runtime evidence and normal state persistence. Optional for
    standalone manifest updates, which report verification warnings without history.
  .PARAMETER Installer
    Installer selectors, including InstallerUrl for detecting ambiguous variants.
  .PARAMETER Path
    Complete caller-owned file. Task file evidence is keyed by absolute path.
    No execution, downloads, extraction or cleanup.
  .PARAMETER Role
    Download container or a Nested payload selected from an archive.
  .PARAMETER NestedIdentity
    Optional stable identity for portable or multi-executable nested payloads.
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
    [string]$NestedIdentity,
    $Logger
  )
  $Logger ??= Get-InstallerSignatureLogger $Task
  try {
    $File = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($File -isnot [IO.FileInfo]) { return }
    $FileEvidenceMap = Get-InstallerSigField $Task 'InstallerFileEvidence'
    $Evidence = if ($FileEvidenceMap -is [Collections.IDictionary] -and (Test-InstallerSigKey $FileEvidenceMap $File.FullName)) {
      $FileEvidenceMap[$File.FullName]
    }
    if (!(Test-InstallerTrackingCompleteArtifact -File $File -Observation $Evidence)) {
      $null = $Logger.Invoke('Installer signature observation skipped: the local installer file is incomplete.', 'Verbose')
      return
    }
    if (Test-InstallerSignatureContainerSkipped -Installer $Installer -Path $File.FullName -Role $Role) {
      $null = $Logger.Invoke('Installer signature observation skipped for non-Authenticode ZIP archive container.', 'Verbose')
      return
    }
    if ($Role -ceq 'Nested' -and -not (Test-InstallerSignatureNestedFileEligible -RelativeFilePath $File.Name)) {
      $null = $Logger.Invoke('Installer signature observation skipped for unsupported nested payload format.', 'Verbose')
      return
    }
    $Key = Get-InstallerSignatureVariantKey -Installer $Installer -Role $Role -NestedIdentity $NestedIdentity
    $LabelParts = @($Role, [string](Get-InstallerSigField $Installer 'Architecture'), [string](Get-InstallerSigField $Installer 'Scope'))
    if ($Role -ceq 'Nested' -and -not [string]::IsNullOrWhiteSpace($NestedIdentity)) {
      $LabelParts += (Format-InstallerSignatureDisplayText -Value $NestedIdentity -MaxLength 80)
    }
    $LabelParts += $Key.Substring(0, 12)
    $Label = "Installer signature [$($LabelParts -join '/')]"
    $SigRecords = Get-InstallerSigField $Task 'InstallerSignatureRecords'
    $HasTask = $SigRecords -is [Collections.IDictionary]
    $SigSources = if ($HasTask) { Get-InstallerSigField $Task 'InstallerSignatureSources' } else { $null }
    $SigFiles = if ($HasTask) { Get-InstallerSigField $Task 'InstallerSignatureFiles' } else { $null }
    $Identity = Get-InstallerTrackingFileIdentity -Path $Path
    $ObsArgs = @{ Path = $Path }
    $InstTypeVal = [string](Get-InstallerSigField $Installer 'InstallerType')
    if (-not [string]::IsNullOrWhiteSpace($InstTypeVal)) {
      $ObsArgs['InstallerType'] = $InstTypeVal
    }
    $InstUrlVal = [string](Get-InstallerSigField $Installer 'InstallerUrl')
    if (-not [string]::IsNullOrWhiteSpace($InstUrlVal)) {
      $ObsArgs['SourceUri'] = $InstUrlVal
    }
    if ($HasTask) {
      if ($SigSources -isnot [Collections.IDictionary]) { $SigSources = @{} }
      if ($SigFiles -isnot [Collections.IDictionary]) { $SigFiles = @{} }
      $Url = ([uri]$InstUrlVal).AbsoluteUri
      $Ambiguous = (Test-InstallerSigKey $SigSources $Key) -and $SigSources[$Key] -cne $Url
      $CacheKey = "$Key|$Identity"
      if (-not $Ambiguous -and (Test-InstallerSigKey $SigFiles $CacheKey)) { return }
      $SigFiles[$CacheKey] = $true
      $ObsIdentityKey = $Identity
      $Observation = if (Test-InstallerSigKey $SigFiles $ObsIdentityKey) { $SigFiles[$ObsIdentityKey] } else {
        $Value = Get-InstallerSignatureObservation @ObsArgs
        $SigFiles[$ObsIdentityKey] = $Value
        $Value
      }
      if ($Ambiguous) {
        if (-not (Test-InstallerSigKey $SigFiles "ambiguous:$CacheKey")) {
          $Logger.Invoke("${Label}: ambiguous variant selectors; observed $($Observation.Presence)/$($Observation.VerificationStatus), signer comparison skipped.", 'Warning')
          $SigFiles["ambiguous:$CacheKey"] = $true
        }
        # Discard this run's record so the persisted previous baseline survives.
        $null = $SigRecords.Remove($Key)
        $SigSources[$Key] = $null
        Sync-PackageTaskInstallerSignature -Task $Task -Logger $Logger
        return
      }
      $SigSources[$Key] = $Url
    } else { $Observation = Get-InstallerSignatureObservation @ObsArgs }

    $Previous = $null
    if ($HasTask) {
      $History = Get-PackageTaskSignatureHistory $Task
      if ($History -is [Collections.IDictionary] -and (Test-InstallerSigKey $History 'SchemaVersion') -and $History['SchemaVersion'] -eq 1 -and (Test-InstallerSigKey $History 'Variants') -and $History['Variants'] -is [Collections.IDictionary] -and (Test-InstallerSigKey $History['Variants'] $Key)) {
        $Previous = $History['Variants'][$Key]
      }
      if (Test-InstallerSigKey $SigRecords $Key) { $Previous = $SigRecords[$Key] }
    }
    $RawBaseline = if ($Previous -is [Collections.IDictionary]) { Get-InstallerSigField $Previous 'Baseline' } else { $null }
    $Baseline = Expand-InstallerSignatureEntry -Entry $RawBaseline
    $ObsPresence = [string](Get-InstallerSigField $Observation 'Presence')
    $ObsVerStatus = [string](Get-InstallerSigField $Observation 'VerificationStatus')
    $ObsSigType = [string](Get-InstallerSigField $Observation 'SignatureType')
    $ObsSha = [string](Get-InstallerSigField $Observation 'CertificateSha256')
    $Comparable = ($ObsPresence -ceq 'Signed' -and $ObsVerStatus -ceq 'Valid') -or
    ($ObsPresence -ceq 'Unsigned' -and $ObsVerStatus -ceq 'NotSigned')
    if (!$Comparable) {
      if ($ObsPresence -ceq 'Signed') {
        $SafeSubject = Format-InstallerSignatureDisplayText (Get-InstallerSigField $Observation 'Subject')
        $SafeIssuer = Format-InstallerSignatureDisplayText (Get-InstallerSigField $Observation 'Issuer')
        $RawSha = $ObsSha
        $ShortSha = if ($RawSha.Length -gt 12) { $RawSha.Substring(0, 12) } else { $RawSha }
        $SignerDetail = "signer '${SafeSubject}', issuer '${SafeIssuer}' [${ShortSha}]"
        if ($ObsVerStatus -ceq 'UnverifiedPortable') {
          $Logger.Invoke("${Label}: observed embedded ${SignerDetail} (UnverifiedPortable; OS trust verification unavailable on this host); baseline unchanged.", 'Info')
        } else {
          $ChainSuffix = ''
          $ChainValue = $null
          if ($RawSha -and $Script:SignatureChainDiagnostics.TryGetValue($RawSha, [ref]$ChainValue) -and $ChainValue) {
            $ChainSuffix = "; chain: $ChainValue"
          }
          $Logger.Invoke("${Label}: signature verification ${ObsVerStatus} (presence Signed); ${SignerDetail}${ChainSuffix}; baseline unchanged, update continues.", 'Warning')
        }
      } elseif ($ObsVerStatus -ceq 'UnverifiedPortable') {
        $Logger.Invoke("${Label}: OS trust verification unavailable on this host (UnverifiedPortable); baseline unchanged.", 'Verbose')
      } elseif ($ObsVerStatus -ceq 'UnsupportedFormat') {
        $Logger.Invoke("${Label}: portable signature verification is not supported for this file format on this host (UnsupportedFormat); baseline unchanged.", 'Verbose')
      } else {
        $Logger.Invoke("${Label}: signature verification ${ObsVerStatus} (presence ${ObsPresence}); update continues.", 'Warning')
      }
    } elseif ($Baseline) {
      $BasePresence = [string](Get-InstallerSigField $Baseline 'Presence')
      $BaseSha = [string](Get-InstallerSigField $Baseline 'CertificateSha256')
      $BaseSigType = [string](Get-InstallerSigField $Baseline 'SignatureType')
      $BaseSubject = Format-InstallerSignatureDisplayText (Get-InstallerSigField $Baseline 'Subject')
      $ObsSubject = Format-InstallerSignatureDisplayText (Get-InstallerSigField $Observation 'Subject')
      if ($BasePresence -eq 'Signed' -and $ObsPresence -eq 'Unsigned') {
        $Logger.Invoke("${Label}: signature lost (signed -> unsigned); previous signer '${BaseSubject}' [${BaseSha}]. Update continues.", 'Warning')
      } elseif ($BasePresence -ne $ObsPresence -or $BaseSha -cne $ObsSha -or $BaseSigType -cne $ObsSigType) {
        $Logger.Invoke("${Label}: signer changed from ${BasePresence} '${BaseSubject}' [${BaseSha}] to ${ObsPresence} '${ObsSubject}' [${ObsSha}]. Certificate renewal can cause this; update continues.", 'Warning')
      }
    } else {
      $IsBroadSelector = $Role -ceq 'Download' -and
      [string]::IsNullOrWhiteSpace($InstTypeVal) -and
      [string]::IsNullOrWhiteSpace([string](Get-InstallerSigField $Installer 'Scope')) -and
      [string]::IsNullOrWhiteSpace([string](Get-InstallerSigField $Installer 'NestedInstallerType'))
      $InitLevel = $IsBroadSelector ? 'Verbose' : 'Info'
      $Logger.Invoke("${Label}: initializing signer baseline (${ObsPresence}); no previous comparable observation.", $InitLevel)
    }
    if ($HasTask) {
      if ($Comparable) { $Baseline = $Observation }
      $SigRecords[$Key] = [ordered]@{ Observation = $Observation; Baseline = $Baseline }
      Sync-PackageTaskInstallerSignature -Task $Task -Logger $Logger
    }
  } catch { $Logger.Invoke("Installer signature observation unavailable ($($_.Exception.GetType().Name)). Update continues.", 'Warning') }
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
  if (-not ((Get-InstallerSigField $Task 'InstallerSignatureRecords') -is [Collections.IDictionary])) { return }
  $Logger ??= Get-InstallerSignatureLogger $Task
  $CurrentState = Get-InstallerSigField $Task 'CurrentState'
  $Installers = if ($null -ne $CurrentState) { Get-InstallerSigField $CurrentState 'Installer' } else { @() }
  $InstallerFiles = Get-InstallerSigField $Task 'InstallerFiles'
  foreach ($Installer in @($Installers)) {
    if ($null -eq $Installer -or (Test-InstallerSigKey $Installer 'Query')) { continue }
    $Url = [string](Get-InstallerSigField $Installer 'InstallerUrl')
    if ($InstallerFiles -is [Collections.IDictionary] -and (Test-InstallerSigKey $InstallerFiles $Url) -and (Test-Path -LiteralPath $InstallerFiles[$Url])) {
      Register-PackageTaskInstallerSignature -Task $Task -Installer $Installer -Path $InstallerFiles[$Url] -Logger $Logger
    }
  }
  Sync-PackageTaskInstallerSignature -Task $Task -Logger $Logger
}

Export-ModuleMember -Function Register-InstallerSignatureHostAdapter, Format-InstallerSignatureDisplayText, Get-InstallerSignatureObservation, Get-InstallerSignatureVariantKey, Test-InstallerSignatureNestedFileEligible, Resolve-InstallerSignatureNestedIdentity, Register-PackageTaskInstallerSignature, Register-PackageTaskCachedInstallerSignature, Sync-PackageTaskInstallerSignature
