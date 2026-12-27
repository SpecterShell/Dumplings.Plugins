# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Import-Module (Join-Path $PSScriptRoot 'Libraries/WinGetPublicationBody.psm1') -Scope Local
Import-Module (Join-Path $PSScriptRoot 'Libraries/WinGetPublicationManifest.psm1') -Scope Local
Import-Module (Join-Path $PSScriptRoot 'Libraries/WinGetPublicationPolicy.psm1') -Scope Local
Import-Module (Join-Path $PSScriptRoot 'Libraries/WinGetPublicationReference.psm1') -Scope Local

$Script:PublicationSettledStatuses = @('Submitted', 'AlreadyPublished', 'UpdatedPullRequest', 'ExistingPullRequest', 'Committed', 'Unchanged')
$Script:PublicationSettledStatusSet = [Collections.Generic.HashSet[string]]::new([string[]]$Script:PublicationSettledStatuses, [StringComparer]::Ordinal)
$Script:BranchActionSettledStatusSet = [Collections.Generic.HashSet[string]]::new([string[]]@('Submitted', 'AlreadyPublished', 'ExistingPullRequest', 'Committed', 'Unchanged'), [StringComparer]::Ordinal)
$Script:BranchActionUnsettledStatusSet = [Collections.Generic.HashSet[string]]::new([string[]]@('Prepared', 'AwaitingPullRequest'), [StringComparer]::Ordinal)
$Script:InPlaceActionUnsettledStatusSet = [Collections.Generic.HashSet[string]]::new([string[]]@('Prepared', 'AwaitingTitle'), [StringComparer]::Ordinal)
$Script:BranchActionShapeSet = [Collections.Generic.HashSet[string]]::new([string[]]@('Add', 'Update', 'AddAndRemove', 'Remove'), [StringComparer]::Ordinal)
$Script:InPlaceLiveHeadRetryDelaysMs = @(1000, 2000, 3000, 4000)

function Test-WinGetPublicationSettledStatus {
  param ([AllowNull()]$Status)
  if ($Status -isnot [string] -or [string]::IsNullOrWhiteSpace($Status)) { return $false }
  return $Script:PublicationSettledStatusSet.Contains($Status)
}

function Test-WinGetBranchActionSettledStatus {
  param ([AllowNull()]$Status)
  if ($Status -isnot [string] -or [string]::IsNullOrWhiteSpace($Status)) { return $false }
  return $Script:BranchActionSettledStatusSet.Contains($Status)
}

function ConvertTo-WinGetPositivePullRequestNumber {
  param ([AllowNull()]$Value)
  if ($null -eq $Value) { return 0 }
  if ($Value -is [int] -or $Value -is [long] -or $Value -is [short] -or $Value -is [byte]) {
    $Num = [long]$Value
    if ($Num -gt 0 -and $Num -le [int]::MaxValue) { return [int]$Num }
    return 0
  }
  if ($Value -is [string]) {
    [int]$Parsed = 0
    if ([int]::TryParse($Value, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$Parsed) -and $Parsed -gt 0) {
      return $Parsed
    }
  }
  return 0
}

function Test-WinGetPublicationUnsetPullRequestNumber {
  param ([AllowNull()]$Value)
  if ($null -eq $Value) { return $true }
  if ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value)) { return $true }
  return $false
}

function Test-WinGetPublicationBranchNameValid {
  param ([AllowNull()][string]$Branch)
  if ([string]::IsNullOrWhiteSpace($Branch)) { return $false }
  return ($Branch -notmatch '[\s\p{Cc}~^:?*\[\\]|\.\.|@\{|\A[-/.@]|//|[./]\z|(?:\A|/)\.|\.lock(?:/|\z)')
}

function Format-WinGetPublicationBranchSegment {
  param (
    [AllowNull()][string]$Value,
    [Parameter(Mandatory)][string]$Fallback,
    [ValidateRange(1, 256)][int]$MaxLength = 96
  )
  $Text = if ($null -eq $Value) { '' } else { [string]$Value }
  if ($Text.Length -gt 0 -and $Text.Length -le $MaxLength -and
    $Text -cmatch '\A[A-Za-z0-9._-]+\z' -and
    $Text -notmatch '\.\.' -and
    $Text -notmatch '\A[.-]|[.-]\z') {
    return $Text
  }
  # Case-sensitive ASCII filter (-creplace) avoids Unicode case-folding leaks such as U+212A.
  $Sanitized = $Text -creplace '[^A-Za-z0-9._-]+', '-'
  $Sanitized = $Sanitized -creplace '\.{2,}', '.'
  $Sanitized = $Sanitized -creplace '-{2,}', '-'
  $Sanitized = $Sanitized.Trim('-', '.')
  if ($Sanitized.Length -gt $MaxLength) {
    $Sanitized = $Sanitized.Substring(0, $MaxLength).Trim('-', '.')
  }
  if ([string]::IsNullOrWhiteSpace($Sanitized)) { return $Fallback }
  return $Sanitized
}

function New-WinGetPublicationBranchName {
  param (
    [Parameter(Mandatory)][string]$Identifier,
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$PlanHash,
    [switch]$Remove
  )
  $HashText = [string]$PlanHash
  if ($HashText -cnotmatch '\A[0-9a-f]{16,}\z') {
    throw 'Publication branch naming requires a lowercase hexadecimal PlanHash of at least 16 characters.'
  }
  $SafeId = Format-WinGetPublicationBranchSegment -Value $Identifier -Fallback 'package' -MaxLength 128
  $SafeVer = Format-WinGetPublicationBranchSegment -Value $Version -Fallback 'version' -MaxLength 64
  $ShortHash = $HashText.Substring(0, 16)
  $Prefix = if ($Remove) { 'dumplings/remove-' } else { 'dumplings/' }
  $Branch = "${Prefix}${SafeId}-${SafeVer}-${ShortHash}"
  if (-not (Test-WinGetPublicationBranchNameValid -Branch $Branch)) {
    throw "Normalized publication branch name '$Branch' failed Git ref syntax validation."
  }
  return $Branch
}

function Test-WinGetActionAdditionsValid {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Action,
    [Parameter(Mandatory)][int]$ActionIndex,
    [Parameter(Mandatory)][string]$KindLabel
  )
  $RawAddB64 = Get-WinGetPubField $Action 'AdditionsBase64'
  $RawAdd = Get-WinGetPubField $Action 'Additions'
  if ($RawAddB64 -is [Collections.IDictionary]) {
    if ($RawAddB64.Count -eq 0) {
      return [ordered]@{ IsValid = $false; Reason = "action #$ActionIndex Prepared $KindLabel has empty AdditionsBase64" }
    }
    foreach ($Pair in ([Collections.IDictionary]$RawAddB64).GetEnumerator()) {
      if ($Pair.Key -isnot [string] -or [string]::IsNullOrWhiteSpace($Pair.Key) -or
        $Pair.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Pair.Value)) {
        return [ordered]@{ IsValid = $false; Reason = "action #$ActionIndex Prepared $KindLabel has invalid AdditionsBase64 entry" }
      }
      try {
        $DecodedText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Pair.Value))
      } catch {
        return [ordered]@{ IsValid = $false; Reason = "action #$ActionIndex Prepared $KindLabel has malformed Base64 payload" }
      }
      if ([string]::IsNullOrWhiteSpace($DecodedText)) {
        return [ordered]@{ IsValid = $false; Reason = "action #$ActionIndex Prepared $KindLabel has empty decoded manifest payload" }
      }
    }
    return [ordered]@{ IsValid = $true; Reason = $null }
  } elseif ($RawAdd -is [Collections.IDictionary]) {
    if ($RawAdd.Count -eq 0) {
      return [ordered]@{ IsValid = $false; Reason = "action #$ActionIndex Prepared $KindLabel has empty Additions" }
    }
    foreach ($Pair in ([Collections.IDictionary]$RawAdd).GetEnumerator()) {
      if ($Pair.Key -isnot [string] -or [string]::IsNullOrWhiteSpace($Pair.Key) -or
        $Pair.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Pair.Value)) {
        return [ordered]@{ IsValid = $false; Reason = "action #$ActionIndex Prepared $KindLabel has invalid or empty Additions entry" }
      }
    }
    return [ordered]@{ IsValid = $true; Reason = $null }
  }
  return [ordered]@{ IsValid = $false; Reason = "action #$ActionIndex Prepared $KindLabel is missing manifest additions" }
}

function Test-WinGetPendingPlanValid {
  param ([AllowNull()]$Plan)
  if ($Plan -isnot [Collections.IDictionary]) {
    return [ordered]@{ IsValid = $false; Reason = 'plan is not a dictionary' }
  }
  $PlanBinding = Get-WinGetPubField $Plan 'TargetBinding'
  $PlanMode = if ($PlanBinding -is [Collections.IDictionary]) { Get-WinGetPubField $PlanBinding 'Mode' } else { $null }
  $RawActions = Get-WinGetPubField $Plan 'Actions'
  $ActionList = @($RawActions)
  if ($ActionList.Count -eq 0) {
    return [ordered]@{ IsValid = $false; Reason = 'plan has no actions' }
  }
  $SawInPlace = $false
  $SawBranch = $false
  for ($i = 0; $i -lt $ActionList.Count; $i++) {
    $A = $ActionList[$i]
    if ($A -isnot [Collections.IDictionary]) {
      return [ordered]@{ IsValid = $false; Reason = "action #$i is not a dictionary" }
    }
    $RawKind = Get-WinGetPubField $A 'Kind'
    $RawStatus = Get-WinGetPubField $A 'Status'
    if ($RawKind -isnot [string] -or [string]::IsNullOrWhiteSpace($RawKind)) {
      return [ordered]@{ IsValid = $false; Reason = "action #$i has non-string or missing kind" }
    }
    if ($RawStatus -isnot [string] -or [string]::IsNullOrWhiteSpace($RawStatus)) {
      return [ordered]@{ IsValid = $false; Reason = "action #$i has non-string or missing status" }
    }
    if ([string]::Equals($RawKind, 'InPlaceUpdate', [StringComparison]::Ordinal)) {
      $SawInPlace = $true
      if (-not $Script:InPlaceActionUnsettledStatusSet.Contains($RawStatus)) {
        return [ordered]@{ IsValid = $false; Reason = "action #$i has unsupported InPlaceUpdate status '$(Format-WinGetDiagnosticToken -Value $RawStatus -MaxLength 64)'" }
      }
      $InPlacePr = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $A 'PullRequestNumber')
      if ($InPlacePr -le 0) {
        return [ordered]@{ IsValid = $false; Reason = "action #$i InPlaceUpdate has invalid PullRequestNumber" }
      }
      if ([string]::Equals($RawStatus, 'Prepared', [StringComparison]::Ordinal)) {
        $AddCheck = Test-WinGetActionAdditionsValid -Action $A -ActionIndex $i -KindLabel 'InPlaceUpdate'
        if (-not [bool]$AddCheck.IsValid) { return $AddCheck }
      }
    } elseif ([string]::Equals($RawKind, 'BranchAction', [StringComparison]::Ordinal)) {
      $SawBranch = $true
      if (-not ($Script:BranchActionSettledStatusSet.Contains($RawStatus) -or $Script:BranchActionUnsettledStatusSet.Contains($RawStatus))) {
        return [ordered]@{ IsValid = $false; Reason = "action #$i has unsupported BranchAction status '$(Format-WinGetDiagnosticToken -Value $RawStatus -MaxLength 64)'" }
      }
      $RawShape = Get-WinGetPubField $A 'Shape'
      if ($RawShape -isnot [string] -or -not $Script:BranchActionShapeSet.Contains($RawShape)) {
        return [ordered]@{ IsValid = $false; Reason = "action #$i has unsupported BranchAction shape '$(Format-WinGetDiagnosticToken -Value $RawShape -MaxLength 64)'" }
      }
      $RawCommit = Get-WinGetPubField $A 'Commit'
      $HasValidCommitSha = ($RawCommit -is [string] -and $RawCommit -cmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z')
      if ([string]::Equals($RawShape, 'Remove', [StringComparison]::Ordinal)) {
        $RawRemAddB64 = Get-WinGetPubField $A 'AdditionsBase64'
        $RawRemAdd = Get-WinGetPubField $A 'Additions'
        if (($null -ne $RawRemAddB64 -and ($RawRemAddB64 -isnot [Collections.IDictionary] -or $RawRemAddB64.Count -gt 0)) -or
          ($null -ne $RawRemAdd -and ($RawRemAdd -isnot [Collections.IDictionary] -or $RawRemAdd.Count -gt 0))) {
          return [ordered]@{ IsValid = $false; Reason = "action #$i Remove BranchAction must not contain manifest additions" }
        }
      }
      $RawBranchPr = Get-WinGetPubField $A 'PullRequestNumber'
      if ([string]::Equals($RawStatus, 'Submitted', [StringComparison]::Ordinal) -or
        [string]::Equals($RawStatus, 'ExistingPullRequest', [StringComparison]::Ordinal)) {
        if ((ConvertTo-WinGetPositivePullRequestNumber -Value $RawBranchPr) -le 0) {
          return [ordered]@{ IsValid = $false; Reason = "action #$i settled BranchAction ($RawStatus) has invalid PullRequestNumber" }
        }
      } elseif ($null -ne $RawBranchPr -and (ConvertTo-WinGetPositivePullRequestNumber -Value $RawBranchPr) -le 0) {
        return [ordered]@{ IsValid = $false; Reason = "action #$i BranchAction has invalid PullRequestNumber" }
      }
      if ([string]::Equals($RawStatus, 'AwaitingPullRequest', [StringComparison]::Ordinal)) {
        if ($PlanMode -is [string] -and [string]::Equals($PlanMode, 'Commit', [StringComparison]::Ordinal)) {
          return [ordered]@{ IsValid = $false; Reason = "action #$i BranchAction AwaitingPullRequest is invalid for Commit destination" }
        }
        if (-not $HasValidCommitSha) {
          return [ordered]@{ IsValid = $false; Reason = "action #$i BranchAction AwaitingPullRequest is missing a valid recorded Commit SHA" }
        }
      } elseif ([string]::Equals($RawStatus, 'Prepared', [StringComparison]::Ordinal)) {
        if (-not [string]::Equals($RawShape, 'Remove', [StringComparison]::Ordinal) -and -not $HasValidCommitSha) {
          $AddCheck = Test-WinGetActionAdditionsValid -Action $A -ActionIndex $i -KindLabel "BranchAction($RawShape)"
          if (-not [bool]$AddCheck.IsValid) { return $AddCheck }
        }
      }
    } else {
      return [ordered]@{ IsValid = $false; Reason = "action #$i has unsupported kind '$(Format-WinGetDiagnosticToken -Value $RawKind -MaxLength 64)'" }
    }
  }
  if ($SawInPlace -and ($SawBranch -or $ActionList.Count -ne 1)) {
    return [ordered]@{ IsValid = $false; Reason = 'InPlaceUpdate plans must contain exactly one InPlaceUpdate action' }
  }
  return [ordered]@{ IsValid = $true; Reason = $null }
}

function Get-WinGetPublicationContentHash {
  <#
  .SYNOPSIS
    Hash a raw manifest bundle deterministically without temporary files.
  .PARAMETER Content
    Version, Installer and Locale content returned by the manifest serializer.
  .OUTPUTS
    SHA-256 of sorted named UTF-8 documents, including their boundaries.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ([Parameter(Mandatory)][Collections.IDictionary]$Content)

  $Documents = [Collections.Generic.SortedDictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($Name in 'Version', 'Installer') {
    if ($Content[$Name]) { $Documents.Add($Name, [string]$Content[$Name]) }
  }
  foreach ($Locale in $Content.Locale.Keys) { $Documents.Add("Locale/$Locale", [string]$Content.Locale[$Locale]) }
  $Hash = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
  try {
    foreach ($Document in $Documents.GetEnumerator()) {
      foreach ($Part in $Document.Key, $Document.Value) {
        $Bytes = [Text.Encoding]::UTF8.GetBytes($Part)
        $Length = [BitConverter]::GetBytes([long]$Bytes.LongLength)
        if (![BitConverter]::IsLittleEndian) { [Array]::Reverse($Length) }
        $Hash.AppendData($Length)
        $Hash.AppendData($Bytes)
      }
    }
    return [Convert]::ToHexString($Hash.GetHashAndReset()).ToLowerInvariant()
  } finally { $Hash.Dispose() }
}

function New-WinGetManifestPublicationDefinition {
  <#
  .SYNOPSIS
    Define a publisher with explicitly injected repository services.
  .OUTPUTS
    A Core runtime definition. Activation borrows services and performs no writes or network requests.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs a service definition without activating it or writing files.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ()
  @{
    Provides = @('winget.manifest.publication')
    Requires = @{
      read        = @{ Capability = 'winget.repository.read' }
      write       = @{ Capability = 'winget.repository.write' }
      pullRequest = @{ Capability = 'winget.repository.pull-request'; Optional = $true }
    }
    Apply    = {
      param($Context, $Config)
      foreach ($Key in $Config.psbase.Keys) {
        if ($Key -cnotin 'Mode', 'Branch', 'BaseRef', 'ForkBaseRef', 'ManifestVersion', 'PendingPackage', 'ExistingPackage', 'BlockingAuthors', 'RemoveLastVersion', 'CloseOldPullRequests', 'MaxRollbackRemovalPullRequests', 'PullRequestBody') { throw "Unknown publication setting '$Key'." }
      }
      if ($Config['Mode'] -cnotin 'Commit', 'PullRequest') { throw 'Publication Mode must be Commit or PullRequest.' }
      if ($Config['Mode'] -ceq 'Commit' -and [string]::IsNullOrWhiteSpace($Config['Branch'])) { throw 'Commit publication requires Branch.' }
      if ($Config['Mode'] -ceq 'PullRequest' -and (!$Context.Services['pullRequest'] -or [string]::IsNullOrWhiteSpace($Config['BaseRef']))) { throw 'PullRequest publication requires a target and BaseRef.' }
      if (([Collections.IDictionary]$Config).Contains('ManifestVersion')) { $null = Get-WinGetAuthoringManifestVersion -ManifestVersion $Config['ManifestVersion'] }
      Assert-WinGetPublicationPolicy -Config $Config
      $WriterSvc = $Context.Services['write']
      $PrSvc = $Context.Services['pullRequest']
      $WriterDesc = if ($WriterSvc -and $WriterSvc.PSObject.Methods['GetDescriptor']) { $WriterSvc.GetDescriptor() } else { $null }
      $PrDesc = if ($PrSvc -and $PrSvc.PSObject.Methods['GetDescriptor']) { $PrSvc.GetDescriptor() } else { $null }
      $ManifestPath = if ($WriterDesc -is [Collections.IDictionary] -and ([Collections.IDictionary]$WriterDesc).Contains('ManifestPath')) { ([string]$WriterDesc['ManifestPath']).Replace('\', '/').Trim('/') } else { $null }
      if ($null -ne $ManifestPath -and $PrDesc -is [Collections.IDictionary] -and ([Collections.IDictionary]$PrDesc).Contains('ManifestPath')) {
        if (([string]$PrDesc['ManifestPath']).Replace('\', '/').Trim('/') -cne $ManifestPath) {
          throw 'The writer and PR target must use the same manifest root.'
        }
      }
      $PubInstance = [pscustomobject]@{
        Id = $Context.Id; Config = $Config; ManifestPath = $ManifestPath; Descriptor = $WriterDesc
        Reader = $Context.Services['read']; Writer = $WriterSvc; PullRequest = $PrSvc; Runtime = $Context
      }
      $PubInstance | Add-Member -MemberType ScriptMethod -Name 'UpdatePullRequestBody' -Value {
        param(
          [Parameter(Mandatory)][int]$PullRequestNumber,
          [Parameter(Mandatory)][string]$SectionId,
          [AllowNull()][AllowEmptyString()][string]$Content,
          [ValidateSet('BeforeTrailingMetadata', 'End', 'Start')][string]$Position = 'BeforeTrailingMetadata'
        )
        Update-WinGetPublicationPullRequestBody -Publication $this -PullRequestNumber $PullRequestNumber -SectionId $SectionId -Content $Content -Position $Position
      }
      $Context.Provide('winget.manifest.publication', $PubInstance)
    }
  }
}

function Get-WinGetPublicationPlanHash {
  param ([string]$ContentHash, [string[]]$Deletions)
  $Paths = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Path in $Deletions) { $null = $Paths.Add($Path) }
  $Json = ConvertTo-Json -InputObject @($ContentHash, [string[]]@($Paths)) -Compress
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Json))).ToLowerInvariant()
}

function Test-WinGetPubKey {
  param ($Target, [string]$Name)
  if ($Target -is [Collections.IDictionary]) { return ([Collections.IDictionary]$Target).Contains($Name) }
  return $false
}

function Get-WinGetPubField {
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

function Test-WinGetPubFieldPresent {
  param ($Target, [string]$Name)
  if ($null -eq $Target) { return $false }
  if ($Target -is [Collections.IDictionary]) { return ([Collections.IDictionary]$Target).Contains($Name) }
  return $null -ne $Target.PSObject.Properties[$Name]
}

function Format-WinGetSanitizedCredentialError {
  param (
    $ErrorRecord,
    [AllowNull()][securestring]$Token
  )

  $Message = if ($ErrorRecord -is [Management.Automation.ErrorRecord]) {
    if ($null -ne $ErrorRecord.Exception -and -not [string]::IsNullOrWhiteSpace($ErrorRecord.Exception.Message)) {
      [string]$ErrorRecord.Exception.Message
    } else {
      [string]$ErrorRecord
    }
  } elseif ($ErrorRecord -is [Exception]) {
    [string]$ErrorRecord.Message
  } else {
    [string]$ErrorRecord
  }
  if ($null -eq $Message) { $Message = '' }

  if ($null -ne $Token -and $Token.Length -gt 0) {
    $Bstr = [IntPtr]::Zero
    $Plain = $null
    try {
      $Bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Token)
      $Plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($Bstr)
      if (-not [string]::IsNullOrEmpty($Plain)) {
        $Message = $Message.Replace($Plain, '[REDACTED]', [StringComparison]::Ordinal)
        $UriEscaped = [Uri]::EscapeDataString($Plain)
        if ($UriEscaped -cne $Plain) {
          $Message = $Message.Replace($UriEscaped, '[REDACTED]', [StringComparison]::OrdinalIgnoreCase)
        }
        $FormEncoded = [Net.WebUtility]::UrlEncode($Plain)
        if ($FormEncoded -cne $Plain -and $FormEncoded -ine $UriEscaped) {
          $Message = $Message.Replace($FormEncoded, '[REDACTED]', [StringComparison]::OrdinalIgnoreCase)
        }
        $Base64Plain = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Plain))
        $Message = $Message.Replace($Base64Plain, '[REDACTED]', [StringComparison]::Ordinal)
        $Base64Access = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$Plain"))
        $Message = $Message.Replace($Base64Access, '[REDACTED]', [StringComparison]::Ordinal)
      }
    } finally {
      $Plain = $null
      if ($Bstr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($Bstr) }
    }
  }

  $Message = [regex]::Replace($Message, '(?i)\b(authorization\s*[:=]\s*(?:Bearer|Basic|Token)\s+)(?!<redacted>|\[REDACTED\])(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1[REDACTED]')
  $Message = [regex]::Replace($Message, '(?i)\b((?:password|passwd|pwd|secret|client_secret|token|access_token|refresh_token|id_token|auth_token|private_token|api_key|apikey|authorization)\s*[:=]\s*)(?!<redacted>|\[REDACTED\]|(?:Bearer|Basic|Token)\s+(?:<redacted>|\[REDACTED\]))(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1[REDACTED]')
  $Message = [regex]::Replace($Message, '(?<![A-Za-z0-9])(?:gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+|syt_[A-Za-z0-9_=-]{12,}|bot\d+:[A-Za-z0-9_-]{12,})(?![A-Za-z0-9_-])', '[REDACTED]')
  $Message = [regex]::Replace($Message, '(?i)\b((?:Bearer|Basic|Token)\s+)(?![:=]|<redacted>|\[REDACTED\])(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1[REDACTED]')
  return $Message
}

function Remove-WinGetErrorHistorySince {
  param (
    $PriorTopError,
    [int]$PriorErrorCount
  )

  if ($null -eq $global:Error) { return }
  while ($global:Error.Count -gt 0) {
    if ($null -ne $PriorTopError -and [object]::ReferenceEquals($global:Error[0], $PriorTopError)) { break }
    if ($null -eq $PriorTopError -and $PriorErrorCount -gt 0 -and $global:Error.Count -le $PriorErrorCount) { break }
    $global:Error.RemoveAt(0)
  }
}

function Split-WinGetOverloadParameters {
  param ([AllowEmptyString()][string]$ParameterList)

  $Trimmed = $ParameterList.Trim()
  if ([string]::IsNullOrEmpty($Trimmed)) { return @() }
  $Parts = [Collections.Generic.List[string]]::new()
  $Current = [Text.StringBuilder]::new()
  $Depth = 0
  foreach ($Ch in $Trimmed.ToCharArray()) {
    if ($Ch -eq '[' -or $Ch -eq '<') { $Depth++ }
    elseif (($Ch -eq ']' -or $Ch -eq '>') -and $Depth -gt 0) { $Depth-- }
    if ($Ch -eq ',' -and $Depth -eq 0) {
      $Parts.Add($Current.ToString().Trim())
      $null = $Current.Clear()
    } else {
      $null = $Current.Append($Ch)
    }
  }
  $Parts.Add($Current.ToString().Trim())
  return $Parts.ToArray()
}

function Test-WinGetSecureStringParameterType {
  param ([string]$ParameterDecl)

  if ([string]::IsNullOrWhiteSpace($ParameterDecl)) { return $false }
  $Normalized = $ParameterDecl.Trim()
  return ($Normalized -imatch '\A(?:\[)?(?:System\.Security\.)?SecureString(?:\])?(?:\s+[^\s]+)?\z')
}

function Test-WinGetStringParameterType {
  param ([string]$ParameterDecl)

  if ([string]::IsNullOrWhiteSpace($ParameterDecl)) { return $false }
  $Normalized = $ParameterDecl.Trim()
  return ($Normalized -imatch '\A(?:\[)?(?:System\.)?String(?:\])?(?:\s+[^\s]+)?\z')
}

function Test-WinGetPullRequestGuardedTitleMethod {
  param (
    $Target,
    [Parameter(Mandatory)][bool]$WithToken
  )

  if ($null -eq $Target) { return $false }
  $Method = $Target.PSObject.Methods['SetPullRequestTitle']
  if ($null -eq $Method -or $Method -is [Management.Automation.PSScriptMethod]) { return $false }
  $ExpectedArgs = if ($WithToken) { 4 } else { 3 }
  foreach ($Def in @($Method.OverloadDefinitions)) {
    if ($Def -match '\(([^)]*)\)') {
      $Params = @(Split-WinGetOverloadParameters -ParameterList $Matches[1])
      if ($Params.Count -ne $ExpectedArgs) { continue }
      if ($WithToken) {
        if ((Test-WinGetSecureStringParameterType -ParameterDecl $Params[2]) -and (Test-WinGetStringParameterType -ParameterDecl $Params[3])) {
          return $true
        }
      } else {
        if (Test-WinGetStringParameterType -ParameterDecl $Params[2]) {
          return $true
        }
      }
    }
  }
  return $false
}

function Invoke-WinGetPullRequestTitleUpdate {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)][int]$Number,
    [Parameter(Mandatory)][string]$Title,
    [Parameter(Mandatory)][string]$ExpectedAuthor,
    [AllowNull()][securestring]$Token
  )

  if ($null -ne $Token) {
    if (Test-WinGetPullRequestGuardedTitleMethod -Target $Publication.PullRequest -WithToken:$true) {
      return $Publication.PullRequest.SetPullRequestTitle($Number, $Title, $Token, $ExpectedAuthor)
    } else {
      return $Publication.PullRequest.SetPullRequestTitle($Number, $Title, $Token)
    }
  } else {
    if (Test-WinGetPullRequestGuardedTitleMethod -Target $Publication.PullRequest -WithToken:$false) {
      return $Publication.PullRequest.SetPullRequestTitle($Number, $Title, $ExpectedAuthor)
    } else {
      return $Publication.PullRequest.SetPullRequestTitle($Number, $Title)
    }
  }
}

function Test-WinGetPullRequestBodyMethodOverload {
  param (
    $Target,
    [Parameter(Mandatory)][string]$MethodName,
    [Parameter(Mandatory)][bool]$WithToken,
    [Parameter(Mandatory)][bool]$WithExpectedAuthor
  )

  if ($null -eq $Target) { return $false }
  $Method = $Target.PSObject.Methods[$MethodName]
  if ($null -eq $Method) { return $false }
  if ($Method -is [Management.Automation.PSScriptMethod]) {
    return (-not $WithToken -and -not $WithExpectedAuthor)
  }
  $ExpectedArgs = 2 + $(if ($WithToken) { 1 } else { 0 }) + $(if ($WithExpectedAuthor) { 1 } else { 0 })
  foreach ($Def in @($Method.OverloadDefinitions)) {
    if ($Def -match '\(([^)]*)\)') {
      $Params = @(Split-WinGetOverloadParameters -ParameterList $Matches[1])
      if ($Params.Count -ne $ExpectedArgs) { continue }
      if ($WithToken -and $WithExpectedAuthor) {
        if ((Test-WinGetSecureStringParameterType -ParameterDecl $Params[2]) -and (Test-WinGetStringParameterType -ParameterDecl $Params[3])) { return $true }
      } elseif ($WithToken) {
        if (Test-WinGetSecureStringParameterType -ParameterDecl $Params[2]) { return $true }
      } elseif ($WithExpectedAuthor) {
        if (Test-WinGetStringParameterType -ParameterDecl $Params[2]) { return $true }
      } else {
        return $true
      }
    }
  }
  return $false
}

function Update-WinGetPublicationPullRequestBody {
  <#
  .SYNOPSIS
    Add, update, or remove a managed text section in an existing pull request body while preserving trailing bot metadata.
  .DESCRIPTION
    Reads the live pull request immediately before updating (via a single fresh GET inside UpdatePullRequestBody when supported)
    and merges the managed section via Merge-WinGetPublicationPullRequestBodySection so trailing bot metadata such as
    winget-pkgs Microsoft Reviewers / CodeFlow links are preserved verbatim.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Publication API called directly by plugins and rollback cross-linking.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)][ValidateRange(1, [int]::MaxValue)][int]$PullRequestNumber,
    [Parameter(Mandatory)][string]$SectionId,
    [AllowNull()][AllowEmptyString()][string]$Content,
    [ValidateSet('BeforeTrailingMetadata', 'End', 'Start')][string]$Position = 'BeforeTrailingMetadata',
    [AllowNull()][string]$ExpectedAuthor,
    [AllowNull()][securestring]$Token,
    [scriptblock]$Logger = { param($Message, $Level) if ($Level -ceq 'Warning') { Write-Warning $Message } else { Write-Verbose "[$Level] $Message" } }
  )

  if ($null -eq $Publication -or $null -eq $Publication.Config -or [string]$Publication.Config['Mode'] -cne 'PullRequest') {
    throw 'Updating a pull request body requires a PullRequest-mode publication.'
  }
  $PrSvc = Get-WinGetPubField $Publication 'PullRequest'
  if ($null -eq $PrSvc) {
    throw 'Configured publication does not expose a pull request service.'
  }

  $HasExplicitToken = $PSBoundParameters.ContainsKey('Token')
  if ($HasExplicitToken) {
    if ($Token -isnot [securestring] -or $Token.Length -le 0) {
      throw 'An explicit GitHub credential must supply a nonempty SecureString token.'
    }
  }
  $HasExpectedAuthor = $PSBoundParameters.ContainsKey('ExpectedAuthor')
  if ($HasExpectedAuthor -and [string]::IsNullOrWhiteSpace($ExpectedAuthor)) {
    throw 'Expected a pull request author login.'
  }
  $Policy = Get-WinGetPublicationBodyPolicy -Publication $Publication
  $MaxLength = [int]$Policy.MaxLength
  $Separator = [string]$Policy.SectionSeparator

  $MergeState = @{ ObservedBody = $null; MergedBody = $null }
  $MergeCallback = {
    param([string]$LiveBody)
    $MergeState.ObservedBody = if ($null -eq $LiveBody) { '' } else { $LiveBody.Replace("`r`n", "`n").Replace("`r", "`n") }
    $MergeState.MergedBody = Merge-WinGetPublicationPullRequestBodySection `
      -CurrentBody $MergeState.ObservedBody `
      -SectionId $SectionId `
      -Content $Content `
      -Position $Position `
      -SectionSeparator $Separator `
      -MaxLength $MaxLength
    return $MergeState.MergedBody
  }

  $CanUseTransform = Test-WinGetPullRequestBodyMethodOverload -Target $PrSvc -MethodName 'UpdatePullRequestBody' -WithToken:$HasExplicitToken -WithExpectedAuthor:$HasExpectedAuthor
  if ($CanUseTransform) {
    $ResultPull = if ($HasExplicitToken -and $HasExpectedAuthor) {
      $PrSvc.UpdatePullRequestBody($PullRequestNumber, $MergeCallback, $Token, $ExpectedAuthor)
    } elseif ($HasExplicitToken) {
      $PrSvc.UpdatePullRequestBody($PullRequestNumber, $MergeCallback, $Token)
    } elseif ($HasExpectedAuthor) {
      $PrSvc.UpdatePullRequestBody($PullRequestNumber, $MergeCallback, $ExpectedAuthor)
    } else {
      $PrSvc.UpdatePullRequestBody($PullRequestNumber, $MergeCallback)
    }
    $WasUpdated = ($null -ne $MergeState.MergedBody) -and ($MergeState.MergedBody -cne $MergeState.ObservedBody)
    return [pscustomobject]@{
      Updated           = $WasUpdated
      PullRequestNumber = $PullRequestNumber
      PullRequest       = $ResultPull
      Body              = $MergeState.MergedBody
    }
  }

  if (-not (Test-WinGetPullRequestBodyMethodOverload -Target $PrSvc -MethodName 'SetPullRequestBody' -WithToken:$HasExplicitToken -WithExpectedAuthor:$HasExpectedAuthor)) {
    if ($HasExplicitToken) {
      throw 'Configured pull request service does not support updating a pull request body with an explicit token.'
    }
    if ($HasExpectedAuthor) {
      throw 'Configured pull request service does not support author-guarded pull request body updates.'
    }
    throw 'Configured pull request service does not support SetPullRequestBody or UpdatePullRequestBody.'
  }
  if (-not $PrSvc.PSObject.Methods['GetPullRequest']) {
    throw 'Configured pull request service does not support GetPullRequest.'
  }

  $LivePull = $PrSvc.GetPullRequest($PullRequestNumber)
  $RawLiveBody = Get-WinGetPubField $LivePull 'body'
  $NextBody = & $MergeCallback ([string]($RawLiveBody ?? ''))
  if ($NextBody -ceq $MergeState.ObservedBody) {
    return [pscustomobject]@{
      Updated           = $false
      PullRequestNumber = $PullRequestNumber
      PullRequest       = $LivePull
      Body              = $NextBody
    }
  }

  $UpdatedPull = if ($HasExplicitToken -and $HasExpectedAuthor) {
    $PrSvc.SetPullRequestBody($PullRequestNumber, $NextBody, $Token, $ExpectedAuthor)
  } elseif ($HasExplicitToken) {
    $PrSvc.SetPullRequestBody($PullRequestNumber, $NextBody, $Token)
  } elseif ($HasExpectedAuthor) {
    $PrSvc.SetPullRequestBody($PullRequestNumber, $NextBody, $ExpectedAuthor)
  } else {
    $PrSvc.SetPullRequestBody($PullRequestNumber, $NextBody)
  }
  return [pscustomobject]@{
    Updated           = $true
    PullRequestNumber = $PullRequestNumber
    PullRequest       = $UpdatedPull
    Body              = $NextBody
  }
}

function Test-WinGetPendingPlanNeedsRollbackCrossLink {
  param (
    [AllowNull()]$Publication,
    [AllowNull()][Collections.IDictionary]$PendingPlan
  )
  if ($null -eq $PendingPlan) { return $false }
  $PubMode = if ($null -ne $Publication -and $null -ne $Publication.Config) { [string]$Publication.Config['Mode'] } else { '' }
  if ($PubMode -cne 'PullRequest') { return $false }
  if ((Get-WinGetPubField $PendingPlan 'IsRollback') -ne $true) { return $false }
  $RawActions = Get-WinGetPubField $PendingPlan 'Actions'
  if ($null -eq $RawActions) { return $false }
  return (@($RawActions).Count -gt 1)
}

function Format-WinGetRollbackContextSection {
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$PendingPlan,
    [Parameter(Mandatory)][object[]]$PullRequestEntries,
    [Parameter(Mandatory)][int]$CurrentPullRequestNumber
  )

  $Identifier = [string](Get-WinGetPubField $PendingPlan 'PackageIdentifier')
  $TargetVersion = [string](Get-WinGetPubField $PendingPlan 'PackageVersion')
  $SourceVersion = [string](Get-WinGetPubField $PendingPlan 'SourceVersion')
  $RawHigher = Get-WinGetPubField $PendingPlan 'HigherPublishedVersions'
  $Higher = @(if ($null -ne $RawHigher) { @($RawHigher) | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } })
  $LatestPublished = [string](Get-WinGetPubField $PendingPlan 'LatestPublishedVersion')

  $VersionLabel = if (-not [string]::IsNullOrWhiteSpace($SourceVersion) -and $SourceVersion -cne $TargetVersion) {
    "`"$TargetVersion`" (upstream version `"$SourceVersion`")"
  } else {
    "`"$TargetVersion`""
  }
  $HigherSummary = if ($Higher.Count -gt 0) {
    ($Higher | ForEach-Object { "`"$_`"" }) -join ', '
  } elseif (-not [string]::IsNullOrWhiteSpace($LatestPublished)) {
    "`"$LatestPublished`""
  } else {
    'higher published version(s)'
  }

  $Lines = [Collections.Generic.List[string]]::new()
  $Lines.Add('### Rollback Context')
  $Lines.Add('')
  $Lines.Add("Upstream currently serves ``$Identifier`` version $VersionLabel, which is lower than previously published version(s) $HigherSummary. To keep the catalog aligned with the upstream rollback/withdrawal, higher version(s) are removed and the target version is restored.")
  $Lines.Add('')
  $Lines.Add('Because `winget-pkgs` limits each pull request to a single version addition/update and at most one version removal (and does not combine updating an existing version with removing another version in the same PR), this rollback is split across the following related pull requests:')
  $Lines.Add('')
  foreach ($Entry in $PullRequestEntries) {
    $PrNum = [int]$Entry.PullRequestNumber
    $Role = switch ([string]$Entry.Shape) {
      'AddAndRemove' { "adds ``$($Entry.TargetVersion)``, removes ``$($Entry.RemoveVersion)``" }
      'Update' { "updates ``$($Entry.TargetVersion)``" }
      'Remove' { "removes ``$($Entry.RemoveVersion)``" }
      default { "updates ``$($Entry.TargetVersion)``" }
    }
    $TitlePart = if (-not [string]::IsNullOrWhiteSpace([string]$Entry.Title)) { " — $($Entry.Title)" } else { '' }
    $SelfTag = if ($PrNum -eq $CurrentPullRequestNumber) { ' *(this PR)*' } else { '' }
    $Lines.Add("- #$PrNum$TitlePart ($Role)$SelfTag")
  }
  return ($Lines.ToArray() -join "`n")
}

function Update-WinGetRollbackPullRequestCrossLink {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)][Collections.IDictionary]$PendingPlan,
    [scriptblock]$Logger = { param($Message, $Level) if ($Level -ceq 'Warning') { Write-Warning $Message } else { Write-Verbose "[$Level] $Message" } }
  )

  if (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $PendingPlan)) { return $true }
  $PrSvc = Get-WinGetPubField $Publication 'PullRequest'
  if ($null -eq $PrSvc) { return $true }
  $HasBodyUpdater = (Test-WinGetPullRequestBodyMethodOverload -Target $PrSvc -MethodName 'UpdatePullRequestBody' -WithToken:$false -WithExpectedAuthor:$false) -or
    ($PrSvc.PSObject.Methods['GetPullRequest'] -and (Test-WinGetPullRequestBodyMethodOverload -Target $PrSvc -MethodName 'SetPullRequestBody' -WithToken:$false -WithExpectedAuthor:$false))
  if (-not $HasBodyUpdater) {
    $null = & $Logger "Skipping rollback PR cross-linking for '$(Get-WinGetPubField $PendingPlan 'PackageIdentifier')': pull request service does not support body updates." 'Warning'
    return $true
  }

  $Entries = [Collections.Generic.List[object]]::new()
  $SeenPrs = [Collections.Generic.HashSet[int]]::new()
  $RawPlanActions = Get-WinGetPubField $PendingPlan 'Actions'
  foreach ($Act in @(if ($null -ne $RawPlanActions) { $RawPlanActions })) {
    if ($Act -isnot [Collections.IDictionary]) { continue }
    $PrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Act 'PullRequestNumber')
    if ($PrNum -le 0 -or -not $SeenPrs.Add($PrNum)) { continue }
    $Entries.Add([pscustomobject]@{
        PullRequestNumber = $PrNum
        PullRequestUrl    = [string](Get-WinGetPubField $Act 'PullRequestUrl')
        Shape             = [string](Get-WinGetPubField $Act 'Shape')
        TargetVersion     = [string](Get-WinGetPubField $Act 'TargetVersion')
        RemoveVersion     = [string](Get-WinGetPubField $Act 'RemoveVersion')
        Title             = [string](Get-WinGetPubField $Act 'Message')
      })
  }
  if ($Entries.Count -lt 2) { return $true }

  $HadRetryableFailure = $false
  foreach ($Entry in $Entries) {
    try {
      $SectionText = Format-WinGetRollbackContextSection -PendingPlan $PendingPlan -PullRequestEntries $Entries.ToArray() -CurrentPullRequestNumber $Entry.PullRequestNumber
      $null = Update-WinGetPublicationPullRequestBody `
        -Publication $Publication `
        -PullRequestNumber $Entry.PullRequestNumber `
        -SectionId 'rollback-context' `
        -Content $SectionText `
        -Position 'BeforeTrailingMetadata' `
        -Logger $Logger
    } catch {
      $ErrRecord = $_
      $SafeErr = Format-WinGetDiagnosticToken -Value (Format-WinGetSanitizedCredentialError -ErrorRecord $ErrRecord -Token $null) -MaxLength 256
      $null = & $Logger "Failed to cross-link rollback PR #$($Entry.PullRequestNumber): $SafeErr" 'Warning'
      $IsTerminal = (Test-WinGetHttpNotFoundError -ErrorRecord $ErrRecord) -or
        ($SafeErr -cmatch 'is not open|is draft or merged|non-draft and unmerged|exceeds maximum allowed length|malformed Dumplings section|nested or overlapping|unmatched Dumplings section|unclosed Dumplings section|duplicate Dumplings section')
      if (-not $IsTerminal) { $HadRetryableFailure = $true }
    }
  }
  if ($HadRetryableFailure) {
    $Attempts = [int]((Get-WinGetPubField $PendingPlan 'CrossLinkAttempts') ?? 0) + 1
    $PendingPlan['CrossLinkAttempts'] = $Attempts
    if ($Attempts -lt 3) {
      return $false
    }
  }
  return $true
}

function Invoke-WinGetPullRequestPublishedHook {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)][Collections.IDictionary]$Receipt,
    [Parameter(Mandatory)][string]$Kind,
    [Parameter(Mandatory)][string]$ActionShape,
    [Parameter(Mandatory)][string]$Title,
    [scriptblock]$Logger = { param($Message, $Level) if ($Level -ceq 'Warning') { Write-Warning $Message } else { Write-Verbose "[$Level] $Message" } }
  )

  $Runtime = Get-WinGetPubField $Publication 'Runtime'
  if ($null -eq $Runtime -or -not $Runtime.PSObject.Methods['Emit']) { return }
  $PrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Receipt 'PullRequestNumber')
  if ($PrNum -le 0) { return }
  $Payload = [ordered]@{
    Publication       = $Publication
    PublicationId     = [string](Get-WinGetPubField $Publication 'Id')
    Kind              = $Kind
    ActionShape       = $ActionShape
    PackageIdentifier = [string](Get-WinGetPubField $Receipt 'PackageIdentifier')
    PackageVersion    = [string](Get-WinGetPubField $Receipt 'PackageVersion')
    SourceVersion     = [string](Get-WinGetPubField $Receipt 'SourceVersion')
    Title             = $Title
    PullRequestNumber = $PrNum
    PullRequestUrl    = [string](Get-WinGetPubField $Receipt 'PullRequestUrl')
    Task              = $Task
    Receipt           = $Receipt
  }
  try {
    $null = $Runtime.Emit('winget:pull-request-published', $Payload)
  } catch {
    $SafeErr = Format-WinGetDiagnosticToken -Value (Format-WinGetSanitizedCredentialError -ErrorRecord $_ -Token $null) -MaxLength 256
    $null = & $Logger "Post-publication hook 'winget:pull-request-published' failed for PR #${PrNum}: $SafeErr" 'Warning'
  }
}

function Test-WinGetHttpNotFoundError {
  param ([AllowNull()]$ErrorRecord)

  if ($null -eq $ErrorRecord) { return $false }
  $RootException = if ($ErrorRecord -is [Management.Automation.ErrorRecord]) {
    $ErrorRecord.Exception
  } elseif ($ErrorRecord -is [Exception]) {
    $ErrorRecord
  } else {
    $null
  }
  $StatusCode = 0
  for ($Cause = $RootException; $Cause; $Cause = $Cause.InnerException) {
    $Resp = ($Cause.PSObject.Properties['Response'])?.Value
    $Sc = if ($Resp) { ($Resp.PSObject.Properties['StatusCode'])?.Value }
    $Sc = $Sc ?? ($Cause.PSObject.Properties['StatusCode'])?.Value
    if ($null -ne $Sc) {
      $StatusCode = [int]$Sc
      break
    }
  }
  if ($StatusCode -gt 0) { return ($StatusCode -eq 404) }
  $ErrMsg = if ($null -ne $RootException) { [string]$RootException.Message } else { [string]$ErrorRecord }
  return ($ErrMsg -match '(?i)(?:git )?ref(?:erence)? not found|404 Not Found|StatusCode:\s*404|\bHTTP 404\b')
}

function Test-WinGetRawManifestDocumentEqual {
  param (
    [AllowNull()]$Left,
    [AllowNull()]$Right
  )

  if ($null -eq $Left -or $null -eq $Right) { return $false }
  if (-not [string]::Equals([string](Get-WinGetPubField $Left 'Version'), [string](Get-WinGetPubField $Right 'Version'), [StringComparison]::Ordinal)) {
    return $false
  }
  if (-not [string]::Equals([string](Get-WinGetPubField $Left 'Installer'), [string](Get-WinGetPubField $Right 'Installer'), [StringComparison]::Ordinal)) {
    return $false
  }
  $LeftLocale = Get-WinGetPubField $Left 'Locale'
  $RightLocale = Get-WinGetPubField $Right 'Locale'
  $LeftMap = if ($LeftLocale -is [Collections.IDictionary]) { [Collections.IDictionary]$LeftLocale } else { @{} }
  $RightMap = if ($RightLocale -is [Collections.IDictionary]) { [Collections.IDictionary]$RightLocale } else { @{} }
  if ($LeftMap.Count -ne $RightMap.Count) { return $false }
  $RightOrdinal = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($Entry in $RightMap.GetEnumerator()) {
    $RightOrdinal[[string]$Entry.Key] = [string]$Entry.Value
  }
  if ($RightOrdinal.Count -ne $LeftMap.Count) { return $false }
  foreach ($Entry in $LeftMap.GetEnumerator()) {
    $Key = [string]$Entry.Key
    if (-not $RightOrdinal.ContainsKey($Key)) { return $false }
    if (-not [string]::Equals([string]$Entry.Value, $RightOrdinal[$Key], [StringComparison]::Ordinal)) {
      return $false
    }
  }
  return $true
}

function Assert-WinGetForkBaseRebaseSafe {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)][Collections.IDictionary]$Writer,
    [Parameter(Mandatory)][string]$BaseRef,
    [Parameter(Mandatory)][string]$OldBaseSha,
    [Parameter(Mandatory)][string]$ForkHeadSha,
    [Parameter(Mandatory)][Collections.IDictionary]$ActionRecord,
    [Parameter(Mandatory)][Collections.IDictionary]$Receipt,
    [AllowEmptyCollection()][string[]]$Deletions = @()
  )

  $ActShape = [string]$ActionRecord['Shape']
  $PkgId = [string]$Receipt.PackageIdentifier
  $PkgVer = [string]$Receipt.PackageVersion

  if (-not $Publication.Writer.PSObject.Methods['ReadVersionFiles']) {
    throw "Cannot rebase unpublished $ActShape branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because writer does not support ReadVersionFiles verification."
  }

  if ($ActShape -cin 'Add', 'AddAndRemove') {
    $LiveTargetFiles = [string[]]@($Publication.Writer.ReadVersionFiles($PkgId, $PkgVer, $ForkHeadSha))
    if ($LiveTargetFiles.Count -gt 0) {
      throw "Cannot rebase unpublished $ActShape branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because target version already exists on the fork base."
    }
  }

  if ($ActShape -ceq 'Update') {
    if (-not $Publication.Writer.PSObject.Methods['ReadManifestsAt']) {
      throw "Cannot rebase unpublished Update branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because writer does not support ReadManifestsAt verification."
    }
    $OldRead = $Publication.Writer.ReadManifestsAt($PkgId, $PkgVer, $OldBaseSha)
    $NewRead = $Publication.Writer.ReadManifestsAt($PkgId, $PkgVer, $ForkHeadSha)
    $OldFound = ($null -ne $OldRead -and [string]::Equals([string](Get-WinGetPubField $OldRead 'Status'), 'Found', [StringComparison]::Ordinal))
    $NewFound = ($null -ne $NewRead -and [string]::Equals([string](Get-WinGetPubField $NewRead 'Status'), 'Found', [StringComparison]::Ordinal))
    if (-not $OldFound -or -not $NewFound -or
      -not (Test-WinGetRawManifestDocumentEqual -Left (Get-WinGetPubField $OldRead 'Documents') -Right (Get-WinGetPubField $NewRead 'Documents'))) {
      throw "Cannot rebase unpublished Update branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because published manifests changed since '$OldBaseSha'."
    }
    return
  }

  if ($Deletions.Count -eq 0) { return }
  $DelSet = [Collections.Generic.HashSet[string]]::new($Deletions, [StringComparer]::Ordinal)

  if ($ActShape -ceq 'Remove') {
    $RemVer = [string]$ActionRecord['RemoveVersion']
    $LiveRemFiles = [string[]]@($Publication.Writer.ReadVersionFiles($PkgId, $RemVer, $ForkHeadSha))
    $LiveRemSet = [Collections.Generic.HashSet[string]]::new($LiveRemFiles, [StringComparer]::Ordinal)
    if ($LiveRemFiles.Count -eq 0 -or -not $DelSet.SetEquals($LiveRemSet)) {
      throw "Cannot rebase unpublished Remove branch action for '$PkgId/$RemVer' onto fork base '$ForkHeadSha' because fork deletion set does not match saved deletions."
    }
    return
  }

  $WriterRootNorm = ([string](Get-WinGetPubField $Writer 'ManifestPath')).Replace('\', '/').Trim('/')
  $DeletionGroups = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  foreach ($DelPath in $Deletions) {
    $RelPath = $DelPath.Replace('\', '/').TrimStart('/')
    if (-not [string]::IsNullOrWhiteSpace($WriterRootNorm)) {
      if (-not $RelPath.StartsWith("$WriterRootNorm/", [StringComparison]::Ordinal)) {
        throw "Cannot rebase unpublished $ActShape branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because deletion path '$DelPath' is outside manifest root '$WriterRootNorm'."
      }
      $RelPath = $RelPath.Substring($WriterRootNorm.Length + 1)
    }
    $Segs = $RelPath.Split('/')
    $DerivedId = $null
    $DerivedVer = $null
    if ($Segs.Count -ge 5) {
      $CandId = ($Segs[1..($Segs.Count - 3)] -join '.')
      $CandVer = $Segs[$Segs.Count - 2]
      $CandFile = $Segs[$Segs.Count - 1]
      try {
        $ExpectedDir = Get-WinGetGitHubPackagePath -PackageIdentifier $CandId -PackageVersion $CandVer -RootPath $WriterRootNorm
        $ExpectedFileRe = '\A' + [regex]::Escape($CandId) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z'
        if ($DelPath -ceq "$ExpectedDir/$CandFile" -and $CandFile -cmatch $ExpectedFileRe) {
          $DerivedId = $CandId
          $DerivedVer = $CandVer
        }
      } catch { $DerivedId = $null }
    }
    if ([string]::IsNullOrWhiteSpace($DerivedId) -or [string]::IsNullOrWhiteSpace($DerivedVer)) {
      throw "Cannot rebase unpublished $ActShape branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because deletion path '$DelPath' cannot be verified."
    }
    $GroupKey = "$DerivedId/$DerivedVer"
    if (-not $DeletionGroups.Contains($GroupKey)) {
      $DeletionGroups[$GroupKey] = [ordered]@{
        PackageIdentifier = $DerivedId
        PackageVersion    = $DerivedVer
        Paths             = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      }
    }
    $null = $DeletionGroups[$GroupKey].Paths.Add($DelPath)
  }

  $UpstreamHeadSha = $null
  $PrSvc = Get-WinGetPubField $Publication 'PullRequest'
  foreach ($Group in $DeletionGroups.Values) {
    $LiveDelFiles = [string[]]@($Publication.Writer.ReadVersionFiles($Group.PackageIdentifier, $Group.PackageVersion, $ForkHeadSha))
    if ($LiveDelFiles.Count -gt 0) {
      $LiveDelSet = [Collections.Generic.HashSet[string]]::new($LiveDelFiles, [StringComparer]::Ordinal)
      if (-not $Group.Paths.SetEquals($LiveDelSet)) {
        throw "Cannot rebase unpublished $ActShape branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because removal target '$($Group.PackageIdentifier)/$($Group.PackageVersion)' no longer matches saved deletions."
      }
    }
    if ($null -eq $PrSvc -or -not $PrSvc.PSObject.Methods['GetHead'] -or -not $PrSvc.PSObject.Methods['ReadVersionFiles']) {
      throw "Cannot rebase unpublished $ActShape branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because removal target '$($Group.PackageIdentifier)/$($Group.PackageVersion)' cannot be verified upstream."
    }
    if ([string]::IsNullOrWhiteSpace($UpstreamHeadSha)) {
      $UpstreamHeadSha = [string](Get-WinGetPubField ($PrSvc.GetHead($BaseRef)) 'Sha')
    }
    $UpstreamDelFiles = [string[]]@($PrSvc.ReadVersionFiles($Group.PackageIdentifier, $Group.PackageVersion, $UpstreamHeadSha))
    if ($LiveDelFiles.Count -eq 0) {
      if ($UpstreamDelFiles.Count -gt 0) {
        throw "Cannot rebase unpublished $ActShape branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because removal target '$($Group.PackageIdentifier)/$($Group.PackageVersion)' still exists upstream."
      }
      continue
    }
    if ($UpstreamDelFiles.Count -gt 0) {
      $UpstreamDelSet = [Collections.Generic.HashSet[string]]::new($UpstreamDelFiles, [StringComparer]::Ordinal)
      if (-not $Group.Paths.SetEquals($UpstreamDelSet)) {
        throw "Cannot rebase unpublished $ActShape branch action for '$PkgId/$PkgVer' onto fork base '$ForkHeadSha' because upstream removal target '$($Group.PackageIdentifier)/$($Group.PackageVersion)' no longer matches saved deletions."
      }
    }
  }
}

function Assert-WinGetInPlacePostUpdateLiveHead {
  param (
    [Parameter(Mandatory)]$Publication,
    [AllowNull()]$UpdatedPull,
    [Parameter(Mandatory)][int]$PrNumber,
    [Parameter(Mandatory)][string]$ExpectedHeadSha,
    [Parameter(Mandatory)][string]$ExpectedBranch,
    [Parameter(Mandatory)][long]$ExpectedHeadRepoId,
    [Parameter(Mandatory)][long]$ExpectedBaseRepoId,
    [Parameter(Mandatory)][string]$ExpectedBaseRef,
    [Parameter(Mandatory)][string]$ExpectedTitle,
    [Parameter(Mandatory)][string]$Identifier,
    [Parameter(Mandatory)][string]$Version,
    [AllowNull()][string]$PreviousHeadSha = $null,
    [int[]]$RetryDelaysMs = $Script:InPlaceLiveHeadRetryDelaysMs
  )
  $ShaPattern = '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z'
  if ($ExpectedHeadSha -cnotmatch $ShaPattern) {
    throw "Cannot verify live PR #$PrNumber head against invalid expected commit SHA."
  }
  $TestCompletePull = {
    param($Candidate)
    if ($null -eq $Candidate) { return $false }
    $ParsedNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Candidate 'number')
    if ($ParsedNum -le 0) {
      return $false
    }
    $H = Get-WinGetPubField $Candidate 'head'
    $B = Get-WinGetPubField $Candidate 'base'
    $HR = Get-WinGetPubField $H 'repo'
    $BR = Get-WinGetPubField $B 'repo'
    $HSha = [string](Get-WinGetPubField $H 'sha')
    $HRef = [string](Get-WinGetPubField $H 'ref')
    $BRef = [string](Get-WinGetPubField $B 'ref')
    $HRId = [long]((Get-WinGetPubField $HR 'id') ?? 0L)
    $BRId = [long]((Get-WinGetPubField $BR 'id') ?? 0L)
    $St = [string](Get-WinGetPubField $Candidate 'state')
    $Ti = [string](Get-WinGetPubField $Candidate 'title')
    return ($HSha -cmatch $ShaPattern -and -not [string]::IsNullOrWhiteSpace($HRef) -and
      -not [string]::IsNullOrWhiteSpace($BRef) -and $HRId -gt 0 -and $BRId -gt 0 -and
      -not [string]::IsNullOrWhiteSpace($St) -and -not [string]::IsNullOrWhiteSpace($Ti))
  }
  $ReadPullObservation = {
    param($Candidate)
    if (-not (& $TestCompletePull $Candidate)) {
      throw "Live PR #$PrNumber response did not include complete coordinates, state, and title."
    }
    $LivePrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Candidate 'number')
    if ($LivePrNum -le 0 -or $LivePrNum -ne $PrNumber) {
      throw "Live PR response number #$LivePrNum does not match expected PR #$PrNumber before settlement."
    }
    $ChkHead = Get-WinGetPubField $Candidate 'head'
    $ChkBase = Get-WinGetPubField $Candidate 'base'
    $ChkHeadRepo = Get-WinGetPubField $ChkHead 'repo'
    $ChkBaseRepo = Get-WinGetPubField $ChkBase 'repo'
    $ObsHeadSha = [string](Get-WinGetPubField $ChkHead 'sha')
    $ObsHeadRef = [string](Get-WinGetPubField $ChkHead 'ref')
    $ObsBaseRef = [string](Get-WinGetPubField $ChkBase 'ref')
    $ObsHeadRepoId = [long]((Get-WinGetPubField $ChkHeadRepo 'id') ?? 0L)
    $ObsBaseRepoId = [long]((Get-WinGetPubField $ChkBaseRepo 'id') ?? 0L)
    $CoordsOk = (
      [string]::Equals($ObsHeadRef, $ExpectedBranch, [StringComparison]::Ordinal) -and
      $ObsHeadRepoId -eq $ExpectedHeadRepoId -and
      $ObsBaseRepoId -eq $ExpectedBaseRepoId -and
      [string]::Equals($ObsBaseRef, $ExpectedBaseRef, [StringComparison]::Ordinal)
    )
    return [ordered]@{
      HeadSha          = $ObsHeadSha
      HeadRef          = $ObsHeadRef
      CoordinatesMatch = $CoordsOk
    }
  }
  $PrService = Get-WinGetPubField $Publication 'PullRequest'
  $HasGetPullRequest = ($null -ne $PrService -and $PrService.PSObject.Methods['GetPullRequest'])
  $CheckPull = $UpdatedPull
  if (-not (& $TestCompletePull $CheckPull)) {
    if ($HasGetPullRequest) {
      $CheckPull = $PrService.GetPullRequest($PrNumber)
    } else {
      throw "Could not verify complete live PR #$PrNumber state after in-place update."
    }
  }
  $Obs = & $ReadPullObservation $CheckPull
  $LiveState = [string](Get-WinGetPubField $CheckPull 'state')
  $IsOpen = [string]::Equals($LiveState, 'open', [StringComparison]::Ordinal)
  $IsMerged = Test-WinGetPullRequestAffirmativeMerged -Pull $CheckPull
  if (-not $Obs.CoordinatesMatch) {
    throw "Live PR #$PrNumber head or coordinates changed before settlement (expected '$ExpectedHeadSha' on '$ExpectedBranch', observed '$($Obs.HeadSha)' on '$($Obs.HeadRef)')."
  }
  $CanRetryStaleHead = (
    $HasGetPullRequest -and
    $IsOpen -and
    -not [string]::Equals($Obs.HeadSha, $ExpectedHeadSha, [StringComparison]::Ordinal) -and
    -not [string]::IsNullOrWhiteSpace($PreviousHeadSha) -and
    -not [string]::Equals($PreviousHeadSha, $ExpectedHeadSha, [StringComparison]::Ordinal) -and
    [string]::Equals($Obs.HeadSha, $PreviousHeadSha, [StringComparison]::Ordinal)
  )
  if ($CanRetryStaleHead) {
    foreach ($DelayMs in @($RetryDelaysMs)) {
      if ($DelayMs -gt 0) { [Threading.Thread]::Sleep($DelayMs) }
      $CheckPull = $PrService.GetPullRequest($PrNumber)
      $Obs = & $ReadPullObservation $CheckPull
      $LiveState = [string](Get-WinGetPubField $CheckPull 'state')
      $IsOpen = [string]::Equals($LiveState, 'open', [StringComparison]::Ordinal)
      $IsMerged = Test-WinGetPullRequestAffirmativeMerged -Pull $CheckPull
      if (-not $Obs.CoordinatesMatch -or
        -not $IsOpen -or
        [string]::Equals($Obs.HeadSha, $ExpectedHeadSha, [StringComparison]::Ordinal) -or
        -not [string]::Equals($Obs.HeadSha, $PreviousHeadSha, [StringComparison]::Ordinal)) {
        break
      }
    }
  }
  if (-not $Obs.CoordinatesMatch) {
    throw "Live PR #$PrNumber head or coordinates changed before settlement (expected '$ExpectedHeadSha' on '$ExpectedBranch', observed '$($Obs.HeadSha)' on '$($Obs.HeadRef)')."
  }
  if (-not $IsOpen -and -not $IsMerged) {
    throw "Live PR #$PrNumber is closed without merge evidence before settlement."
  }
  $AuthoritativeHeadSha = $Obs.HeadSha
  if ($IsOpen) {
    # For an open owned PR, the writer branch head is authoritative in BOTH directions
    # (prevents false settlement when PR view lags on an older SHA AND allows settlement when PR view freezes behind the writer branch).
    $ResolvedOpen = Resolve-WinGetOwnedOpenPullRequestHead -Publication $Publication -Pull $CheckPull -Branch $ExpectedBranch -PrNumber $PrNumber
    $AuthoritativeHeadSha = [string]$ResolvedOpen.HeadSha
    if (-not [string]::Equals($AuthoritativeHeadSha, $ExpectedHeadSha, [StringComparison]::Ordinal)) {
      throw "Live PR #$PrNumber head or coordinates changed before settlement (expected '$ExpectedHeadSha' on '$ExpectedBranch', observed '$AuthoritativeHeadSha' on '$($Obs.HeadRef)')."
    }
    if ($ResolvedOpen.FromWriterBranch -and -not [string]::Equals($Obs.HeadSha, $ExpectedHeadSha, [StringComparison]::Ordinal)) {
      Write-Warning "PR #$PrNumber view head '$($Obs.HeadSha)' lags behind verified writer branch '$ExpectedBranch' head '$ExpectedHeadSha'; settling based on verified writer branch commit."
    }
  } else {
    # Merged PR: writer branch cannot prove what actually merged into destination.
    if (-not [string]::Equals($Obs.HeadSha, $ExpectedHeadSha, [StringComparison]::Ordinal)) {
      throw "Live PR #$PrNumber head or coordinates changed before settlement (expected '$ExpectedHeadSha' on '$ExpectedBranch', observed '$($Obs.HeadSha)' on '$($Obs.HeadRef)')."
    }
  }
  $LiveTitle = [string](Get-WinGetPubField $CheckPull 'title')
  if ($IsOpen -and -not (Test-WinGetPullRequestTitleSatisfied -LiveTitle $LiveTitle -ExpectedTitle $ExpectedTitle -Identifier $Identifier -Version $Version)) {
    throw "Live PR #$PrNumber title does not satisfy expected title before settlement."
  }
  return [ordered]@{ LiveHeadSha = $AuthoritativeHeadSha; IsMerged = $IsMerged; LiveTitle = $LiveTitle }
}

function Test-WinGetPullRequestOverlapsPaths {
  param (
    [AllowNull()]$PullRequest,
    [Parameter(Mandatory)][string]$VersionPrefix,
    [AllowNull()][AllowEmptyCollection()][Collections.Generic.HashSet[string]]$DeletionSet
  )
  $PrFiles = Get-WinGetPubField $PullRequest 'Files'
  foreach ($F in @($PrFiles)) {
    if ($null -eq $F) { continue }
    $FileName = [string](Get-WinGetPubField $F 'filename')
    if (-not [string]::IsNullOrWhiteSpace($FileName) -and
      ($FileName.StartsWith($VersionPrefix, [StringComparison]::Ordinal) -or ($null -ne $DeletionSet -and $DeletionSet.Contains($FileName)))) {
      return $true
    }
    $PrevName = [string](Get-WinGetPubField $F 'previous_filename')
    if (-not [string]::IsNullOrWhiteSpace($PrevName) -and
      ($PrevName.StartsWith($VersionPrefix, [StringComparison]::Ordinal) -or ($null -ne $DeletionSet -and $DeletionSet.Contains($PrevName)))) {
      return $true
    }
  }
  return $false
}

function Test-WinGetPullRequestExplicitTokenMethod {
  param (
    $Target,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][int]$ExpectedArgs
  )

  if ($null -eq $Target) { return $false }
  $Method = $Target.PSObject.Methods[$Name]
  if ($null -eq $Method) { return $false }
  if ($Method -is [Management.Automation.PSScriptMethod]) {
    $ParamBlock = if ($Method.Script -and $Method.Script.Ast) { $Method.Script.Ast.ParamBlock } else { $null }
    if ($null -eq $ParamBlock -or $null -eq $ParamBlock.Parameters -or $ParamBlock.Parameters.Count -ne $ExpectedArgs) {
      return $false
    }
    $TokenParam = $ParamBlock.Parameters[$ExpectedArgs - 1]
    foreach ($Attr in $TokenParam.Attributes) {
      if ($Attr -is [Management.Automation.Language.TypeConstraintAst]) {
        $Reflected = $Attr.TypeName.GetReflectionType()
        if ($Reflected -eq [securestring]) { return $true }
        if ($Attr.TypeName.FullName -iin @('securestring', 'System.Security.SecureString')) { return $true }
      }
    }
    return $false
  }
  foreach ($Def in @($Method.OverloadDefinitions)) {
    if ($Def -match '\(([^)]*)\)') {
      $Params = @(Split-WinGetOverloadParameters -ParameterList $Matches[1])
      if ($Params.Count -eq $ExpectedArgs -and (Test-WinGetSecureStringParameterType -ParameterDecl $Params[$ExpectedArgs - 1])) {
        return $true
      }
    }
  }
  return $false
}

function ConvertTo-WinGetValidatedAuthorSecureToken {
  param (
    $RawToken,
    [Parameter(Mandatory)][string]$AuthorLogin
  )

  if ($RawToken -is [securestring]) {
    if ($RawToken.Length -eq 0) {
      throw "Configured pull request author credential for '$AuthorLogin' must be a nonempty token string without whitespace or control characters."
    }
    $Bstr = [IntPtr]::Zero
    $Plain = $null
    try {
      $Bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($RawToken)
      $Plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($Bstr)
      if ([string]::IsNullOrEmpty($Plain) -or $Plain -match '[\s\p{Cc}]') {
        throw "Configured pull request author credential for '$AuthorLogin' must be a nonempty token string without whitespace or control characters."
      }
    } finally {
      $Plain = $null
      if ($Bstr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($Bstr) }
    }
    $Copy = $null
    try {
      $Copy = $RawToken.Copy()
      $Copy.MakeReadOnly()
      $OwnedCopy = $Copy
      $Copy = $null
      return $OwnedCopy
    } finally {
      if ($null -ne $Copy) { $Copy.Dispose() }
    }
  }

  if ($RawToken -isnot [string] -or [string]::IsNullOrEmpty($RawToken) -or $RawToken -match '[\s\p{Cc}]') {
    throw "Configured pull request author credential for '$AuthorLogin' must be a nonempty token string without whitespace or control characters."
  }
  $Secure = [securestring]::new()
  try {
    foreach ($Char in $RawToken.GetEnumerator()) { $Secure.AppendChar($Char) }
    $Secure.MakeReadOnly()
    $OwnedSecure = $Secure
    $Secure = $null
    return $OwnedSecure
  } finally {
    if ($null -ne $Secure) { $Secure.Dispose() }
  }
}

function Get-WinGetPublicationCanonicalBindingKey {
  param ([AllowNull()]$Binding)
  if ($null -eq $Binding) { return $null }
  $Mode = [string](Get-WinGetPubField $Binding 'Mode')
  $BaseRef = [string](Get-WinGetPubField $Binding 'BaseRef')
  $Writer = Get-WinGetPubField $Binding 'Writer'
  $Dest = Get-WinGetPubField $Binding 'Destination'
  if ($Mode -cnotin 'Commit', 'PullRequest' -or [string]::IsNullOrWhiteSpace($BaseRef) -or $null -eq $Writer -or $null -eq $Dest) {
    return $null
  }
  $WKind = [string](Get-WinGetPubField $Writer 'Kind')
  $WId = [string](Get-WinGetPubField $Writer 'RepositoryId')
  $WRoot = Get-WinGetPubField $Writer 'ManifestPath'
  $DKind = [string](Get-WinGetPubField $Dest 'Kind')
  $DId = [string](Get-WinGetPubField $Dest 'RepositoryId')
  $DRoot = Get-WinGetPubField $Dest 'ManifestPath'
  if ([string]::IsNullOrWhiteSpace($WKind) -or [string]::IsNullOrWhiteSpace($WId) -or $WRoot -isnot [string] -or
    [string]::IsNullOrWhiteSpace($DKind) -or [string]::IsNullOrWhiteSpace($DId) -or $DRoot -isnot [string] -or $WRoot -cne $DRoot) {
    return $null
  }
  return (ConvertTo-Json -InputObject @($Mode, $WKind, $WId, $WRoot, $DKind, $DId, $DRoot, $BaseRef) -Compress)
}

function Get-WinGetPositiveSnapshotId {
  param ([AllowNull()]$Value)
  if ($null -eq $Value) { return $null }
  [long]$Parsed = 0L
  if ([long]::TryParse([string]$Value, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$Parsed) -and $Parsed -gt 0) {
    return $Parsed
  }
  return $null
}

function Test-WinGetPullRequestTitleSatisfied {
  param (
    [AllowNull()][string]$LiveTitle,
    [AllowNull()][string]$ExpectedTitle,
    [AllowNull()][string]$Identifier,
    [AllowNull()][string]$Version
  )
  if ([string]::IsNullOrWhiteSpace($LiveTitle) -or [string]::IsNullOrWhiteSpace($ExpectedTitle)) {
    return $false
  }
  if ([string]::Equals($LiveTitle, $ExpectedTitle, [StringComparison]::Ordinal)) {
    return $true
  }
  if (-not [string]::IsNullOrWhiteSpace($Identifier) -and -not [string]::IsNullOrWhiteSpace($Version)) {
    $LegacyUnprefixed = "$Identifier version $Version"
    if ([string]::Equals($ExpectedTitle, $LegacyUnprefixed, [StringComparison]::Ordinal)) {
      foreach ($Prefix in 'New package', 'New version', 'Add version', 'Update', 'Rollback') {
        if ([string]::Equals($LiveTitle, "${Prefix}: $ExpectedTitle", [StringComparison]::Ordinal)) {
          return $true
        }
      }
    }
  }
  return $false
}

function Format-WinGetDiagnosticToken {
  param (
    [AllowNull()]$Value,
    [int]$MaxLength = 128,
    [string]$Fallback = '<none>'
  )
  if ($null -eq $Value) { return $Fallback }
  $Text = [string]$Value
  if ([string]::IsNullOrWhiteSpace($Text)) { return $Fallback }
  $Text = [regex]::Replace($Text, '[\p{Cc}\p{Cf}]+', ' ').Trim()
  $Text = [regex]::Replace($Text, '\s{2,}', ' ')
  $Text = [regex]::Replace($Text, '(?i)\b(authorization\s*[:=]\s*(?:Bearer|Basic|Token)\s+)(?!<redacted>|\[REDACTED\])(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1<redacted>')
  $Text = [regex]::Replace($Text, '(?i)\b((?:password|passwd|pwd|secret|client_secret|token|access_token|refresh_token|id_token|auth_token|private_token|api_key|apikey|authorization)\s*[:=]\s*)(?!<redacted>|\[REDACTED\]|(?:Bearer|Basic|Token)\s+(?:<redacted>|\[REDACTED\]))(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1<redacted>')
  $Text = [regex]::Replace($Text, '(?<![A-Za-z0-9])(?:gh[pousr]_[A-Za-z0-9_]{12,}|github_pat_[A-Za-z0-9_]{12,}|syt_[A-Za-z0-9_=-]{12,}|bot\d+:[A-Za-z0-9_-]{12,})(?![A-Za-z0-9_-])', '<redacted>')
  $Text = [regex]::Replace($Text, '(?i)\b((?:Bearer|Basic|Token)\s+)(?![:=]|<redacted>|\[REDACTED\])(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1<redacted>')
  if ([string]::IsNullOrWhiteSpace($Text)) { return $Fallback }
  if ($Text.Length -gt $MaxLength) { $Text = $Text.Substring(0, $MaxLength) + '...' }
  return $Text
}

function Test-WinGetPullRequestAffirmativeMerged {
  param ([AllowNull()]$Pull)
  if ($null -eq $Pull) { return $false }
  $HasMergedProp = ($Pull -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pull).Contains('merged')) -or
    ($null -ne $Pull.PSObject.Properties['merged'])
  if ($HasMergedProp) {
    $MergedVal = Get-WinGetPubField $Pull 'merged'
    return ($MergedVal -is [bool] -and $MergedVal -eq $true)
  }
  $MergedAt = Get-WinGetPubField $Pull 'merged_at'
  if ($MergedAt -is [DateTimeOffset] -or $MergedAt -is [DateTime]) { return $true }
  if ($MergedAt -is [string] -and -not [string]::IsNullOrWhiteSpace($MergedAt)) {
    $ParsedMergedAt = [DateTimeOffset]::MinValue
    return [DateTimeOffset]::TryParse($MergedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$ParsedMergedAt)
  }
  return $false
}

function Test-WinGetPullRequestAffirmativeUnmergedClosed {
  param ([AllowNull()]$Pull)
  if ($null -eq $Pull) { return $false }
  $State = Get-WinGetPubField $Pull 'state'
  if ($State -isnot [string] -or -not [string]::Equals($State, 'closed', [StringComparison]::Ordinal)) {
    return $false
  }
  $HasMergedProp = ($Pull -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pull).Contains('merged')) -or
    ($null -ne $Pull.PSObject.Properties['merged'])
  if (-not $HasMergedProp) { return $false }
  $MergedVal = Get-WinGetPubField $Pull 'merged'
  if ($MergedVal -isnot [bool] -or $MergedVal -ne $false) { return $false }
  $HasMergedAtProp = ($Pull -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pull).Contains('merged_at')) -or
    ($null -ne $Pull.PSObject.Properties['merged_at'])
  if ($HasMergedAtProp) {
    $MergedAt = Get-WinGetPubField $Pull 'merged_at'
    if ($null -ne $MergedAt) { return $false }
  }
  return $true
}

function Resolve-WinGetOwnedOpenPullRequestHead {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)]$Pull,
    [Parameter(Mandatory)][string]$Branch,
    [Parameter(Mandatory)][int]$PrNumber
  )
  $ShaPattern = '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z'
  $PullHeadObj = Get-WinGetPubField $Pull 'head'
  $PrHeadSha = [string](Get-WinGetPubField $PullHeadObj 'sha')
  $WriterSvc = Get-WinGetPubField $Publication 'Writer'
  if ($null -ne $WriterSvc -and $WriterSvc.PSObject.Methods['GetHead']) {
    $WriterHead = $null
    try {
      $WriterHead = $WriterSvc.GetHead($Branch)
    } catch {
      if (Test-WinGetHttpNotFoundError -ErrorRecord $_) {
        throw "Writer branch '$Branch' for open PR #$PrNumber was not found on the writer repository."
      }
      throw
    }
    $WriterSha = if ($null -ne $WriterHead) { [string](Get-WinGetPubField $WriterHead 'Sha') } else { '' }
    if ($WriterSha -cnotmatch $ShaPattern) {
      throw "Writer branch '$Branch' for open PR #$PrNumber did not return a valid head commit SHA."
    }
    return [ordered]@{
      HeadSha          = $WriterSha
      PullHeadSha      = $PrHeadSha
      FromWriterBranch = $true
    }
  }
  return [ordered]@{
    HeadSha          = $PrHeadSha
    PullHeadSha      = $PrHeadSha
    FromWriterBranch = $false
  }
}

function Test-WinGetManifestVersionFilesComplete {
  param (
    [AllowNull()]$Files,
    [Parameter(Mandatory)][string]$PackageIdentifier,
    [Parameter(Mandatory)][string]$PackageVersion,
    [AllowNull()][string]$ManifestRoot
  )
  if ($null -eq $Files) { return $false }
  $PathSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($FileItem in @($Files)) {
    if ($FileItem -isnot [string] -or [string]::IsNullOrWhiteSpace($FileItem)) { return $false }
    $null = $PathSet.Add($FileItem)
  }
  if ($PathSet.Count -lt 3) { return $false }
  $VersionDir = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion -RootPath $ManifestRoot -ErrorAction Stop
  $LocaleRegex = [regex]::new('\A' + [regex]::Escape("$VersionDir/$PackageIdentifier.locale.") + '[A-Za-z0-9-]+\.yaml\z')
  $HasLocale = $false
  foreach ($PathItem in $PathSet) {
    if ($LocaleRegex.IsMatch($PathItem)) { $HasLocale = $true; break }
  }
  return $PathSet.Contains("$VersionDir/$PackageIdentifier.yaml") -and
    $PathSet.Contains("$VersionDir/$PackageIdentifier.installer.yaml") -and
    $HasLocale
}

function Resolve-WinGetDeletionVersionTarget {
  param (
    [AllowNull()][string[]]$Deletions,
    [AllowNull()][string]$ManifestRoot
  )
  $Targets = [Collections.Generic.List[object]]::new()
  $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $RootNorm = if ($null -ne $ManifestRoot) { $ManifestRoot.Replace('\', '/').Trim('/') } else { '' }
  foreach ($DelPath in @($Deletions)) {
    if ([string]::IsNullOrWhiteSpace($DelPath)) { continue }
    $RelPath = $DelPath.Replace('\', '/').TrimStart('/')
    if (-not [string]::IsNullOrWhiteSpace($RootNorm)) {
      if (-not $RelPath.StartsWith("$RootNorm/", [StringComparison]::Ordinal)) {
        return $null
      }
      $RelPath = $RelPath.Substring($RootNorm.Length + 1)
    }
    $Segs = $RelPath.Split('/')
    if ($Segs.Count -lt 5) { return $null }
    $CandId = ($Segs[1..($Segs.Count - 3)] -join '.')
    $CandVer = $Segs[$Segs.Count - 2]
    $CandFile = $Segs[$Segs.Count - 1]
    $ExpectedDir = $null
    try {
      $ExpectedDir = Get-WinGetGitHubPackagePath -PackageIdentifier $CandId -PackageVersion $CandVer -RootPath $RootNorm
    } catch {
      return $null
    }
    $ExpectedFileRe = '\A' + [regex]::Escape($CandId) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z'
    if ($DelPath -cne "$ExpectedDir/$CandFile" -or $CandFile -cnotmatch $ExpectedFileRe) {
      return $null
    }
    $PairKey = "$CandId|$CandVer"
    if ($Seen.Add($PairKey)) {
      $Targets.Add([pscustomobject]@{ PackageIdentifier = $CandId; PackageVersion = $CandVer })
    }
  }
  return @($Targets)
}

function Test-WinGetBranchMergedIntentSatisfied {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)]$Destination,
    [Parameter(Mandatory)][string]$BaseRef,
    [Parameter(Mandatory)][AllowEmptyString()][string]$ManifestRoot,
    [Parameter(Mandatory)][string]$Identifier,
    [Parameter(Mandatory)][string]$TargetVersion,
    [Parameter(Mandatory)][Collections.IDictionary]$ActionRecord,
    [Parameter(Mandatory)][Collections.IDictionary]$SavedChanges,
    [AllowNull()][string[]]$SavedDeletions
  )
  $Shape = [string](Get-WinGetPubField $ActionRecord 'Shape')
  if ($Shape -ceq 'Update') {
    if ($null -eq $Publication.PullRequest -or -not $Publication.PullRequest.PSObject.Methods['IsPlanApplied']) {
      return $false
    }
    return [bool]($Publication.PullRequest.IsPlanApplied($BaseRef, $SavedChanges))
  }
  if ($Shape -cnotin 'Add', 'AddAndRemove', 'Remove') {
    return $false
  }
  if ($null -eq $Destination -or -not $Destination.PSObject.Methods['GetHead'] -or -not $Destination.PSObject.Methods['ReadVersionFiles']) {
    return $false
  }
  $DestHead = $Destination.GetHead($BaseRef)
  $DestHeadSha = if ($null -ne $DestHead) { [string](Get-WinGetPubField $DestHead 'Sha') } else { '' }
  if ($DestHeadSha -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') {
    return $false
  }
  if ($Shape -cin 'Add', 'AddAndRemove') {
    $LiveAddFiles = $Destination.ReadVersionFiles($Identifier, $TargetVersion, $DestHeadSha)
    if (-not (Test-WinGetManifestVersionFilesComplete -Files $LiveAddFiles -PackageIdentifier $Identifier -PackageVersion $TargetVersion -ManifestRoot $ManifestRoot)) {
      return $false
    }
  }
  if ($Shape -cin 'AddAndRemove', 'Remove') {
    $DelTargets = Resolve-WinGetDeletionVersionTarget -Deletions $SavedDeletions -ManifestRoot $ManifestRoot
    if ($null -eq $DelTargets -or @($DelTargets).Count -eq 0) {
      return $false
    }
    $RemoveVer = [string](Get-WinGetPubField $ActionRecord 'RemoveVersion')
    if (-not [string]::IsNullOrWhiteSpace($RemoveVer)) {
      $MatchedRemoveVer = @($DelTargets | Where-Object { [string]::Equals($_.PackageVersion, $RemoveVer, [StringComparison]::Ordinal) }).Count -gt 0
      if (-not $MatchedRemoveVer) { return $false }
    }
    foreach ($DelTarget in @($DelTargets)) {
      $LiveRemFiles = $Destination.ReadVersionFiles($DelTarget.PackageIdentifier, $DelTarget.PackageVersion, $DestHeadSha)
      if ($null -eq $LiveRemFiles) { return $false }
      $RemArray = @($LiveRemFiles | Where-Object { $null -ne $_ })
      if ($RemArray.Count -ne 0) { return $false }
    }
  }
  return $true
}

function Test-WinGetLegacyPendingPackagePullRequest {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)]$Pull,
    [Parameter(Mandatory)][int]$PrNumber,
    [Parameter(Mandatory)][string]$Identifier,
    [Parameter(Mandatory)][string]$BaseRef
  )
  $PrService = Get-WinGetPubField $Publication 'PullRequest'
  if ($null -eq $PrService -or -not $PrService.PSObject.Methods['GetHead'] -or -not $PrService.PSObject.Methods['GetVersionsAt'] -or
    -not $PrService.PSObject.Methods['GetPullRequestFiles'] -or -not $PrService.PSObject.Methods['GetPullRequest']) {
    return $false
  }
  # 1. Confirm package absence at the live destination branch head (never via local/fork read chain).
  $DestIdentity = $PrService.GetIdentity()
  if ($null -eq $DestIdentity -or $DestIdentity.ManifestPath -isnot [string] -or [long]$DestIdentity.RepositoryId -le 0) { return $false }

  # Bind to immutable PR coordinates before fetching files.
  $ShaPattern = '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z'
  $RawChangedFiles = Get-WinGetPubField $Pull 'changed_files'
  [int]$ExpectedChangedFiles = 0
  if ($null -eq $RawChangedFiles -or
    -not [int]::TryParse([string]$RawChangedFiles, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$ExpectedChangedFiles) -or
    $ExpectedChangedFiles -lt 3) {
    return $false
  }
  $PullHead = Get-WinGetPubField $Pull 'head'
  $PullBase = Get-WinGetPubField $Pull 'base'
  $PullUser = Get-WinGetPubField $Pull 'user'
  $PullHeadRepo = Get-WinGetPubField $PullHead 'repo'
  $PullBaseRepo = Get-WinGetPubField $PullBase 'repo'
  $PullHeadSha = [string](Get-WinGetPubField $PullHead 'sha')
  $PullHeadRef = [string](Get-WinGetPubField $PullHead 'ref')
  $PullBaseSha = [string](Get-WinGetPubField $PullBase 'sha')
  $PullBaseRef = [string](Get-WinGetPubField $PullBase 'ref')
  $PullHeadRepoId = [long]((Get-WinGetPubField $PullHeadRepo 'id') ?? 0L)
  $PullBaseRepoId = [long]((Get-WinGetPubField $PullBaseRepo 'id') ?? 0L)
  $PullAuthor = [string](Get-WinGetPubField $PullUser 'login')
  if ($PullHeadSha -cnotmatch $ShaPattern -or $PullBaseSha -cnotmatch $ShaPattern -or
    [string]::IsNullOrWhiteSpace($PullHeadRef) -or [string]::IsNullOrWhiteSpace($PullAuthor) -or
    $PullHeadRepoId -le 0 -or $PullBaseRepoId -ne [long]$DestIdentity.RepositoryId -or
    -not [string]::Equals($PullBaseRef, $BaseRef, [StringComparison]::Ordinal)) {
    return $false
  }

  $DestHead = $PrService.GetHead($BaseRef)
  if ($null -eq $DestHead -or [string]::IsNullOrWhiteSpace([string]$DestHead.Sha)) { return $false }
  $Listing = $PrService.GetVersionsAt($Identifier, [string]$DestHead.Sha)
  if ($null -eq $Listing -or -not [string]::Equals([string](Get-WinGetPubField $Listing 'Status'), 'PackageNotFound', [StringComparison]::Ordinal)) {
    return $false
  }
  $Versions = Get-WinGetPubField $Listing 'Versions'
  if ($null -ne $Versions -and @($Versions).Count -gt 0) {
    return $false
  }

  # 2. Confirm the live PR satisfies the PendingPackage single-package addition-only multi-file manifest contract.
  $Files = @($PrService.GetPullRequestFiles($PrNumber))
  if ($Files.Count -lt 3 -or $Files.Count -ne $ExpectedChangedFiles) { return $false }
  $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -RootPath $DestIdentity.ManifestPath -ErrorAction Stop
  $FilePattern = [regex]::new('\A' + [regex]::Escape($Prefix) + '/(?<Version>[^/]+)/' +
    [regex]::Escape($Identifier) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z')
  $Delta = Get-PublicationReferenceDelta -Files $Files -FilePattern $FilePattern -PublishedVersion $null
  $DeltaVersion = [string]$Delta.Version
  if ([string]::IsNullOrWhiteSpace($DeltaVersion)) { return $false }
  $VersionDir = Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -PackageVersion $DeltaVersion -RootPath $DestIdentity.ManifestPath -ErrorAction Stop
  $VersionManifestPath = "$VersionDir/$Identifier.yaml"
  $InstallerManifestPath = "$VersionDir/$Identifier.installer.yaml"
  $LocaleRegex = [regex]::new('\A' + [regex]::Escape("$VersionDir/$Identifier.locale.") + '[A-Za-z0-9-]+\.yaml\z')
  $HasLocaleManifest = $false
  foreach ($P in $Delta.Paths) {
    if ($LocaleRegex.IsMatch([string]$P)) { $HasLocaleManifest = $true; break }
  }
  if (-not $Delta.Paths.Contains($VersionManifestPath) -or -not $Delta.Paths.Contains($InstallerManifestPath) -or -not $HasLocaleManifest) {
    return $false
  }

  # 3. Re-read PR metadata after fetching files to prove the file list belongs to the exact same PR revision.
  $Rechecked = $PrService.GetPullRequest($PrNumber)
  if ($null -eq $Rechecked) { return $false }
  $RecState = [string](Get-WinGetPubField $Rechecked 'state')
  $RecHead = Get-WinGetPubField $Rechecked 'head'
  $RecBase = Get-WinGetPubField $Rechecked 'base'
  $RecUser = Get-WinGetPubField $Rechecked 'user'
  $RecHeadRepo = Get-WinGetPubField $RecHead 'repo'
  $RecBaseRepo = Get-WinGetPubField $RecBase 'repo'
  [int]$RecChangedFiles = 0
  $RawRecChanged = Get-WinGetPubField $Rechecked 'changed_files'
  if ($null -eq $RawRecChanged -or
    -not [int]::TryParse([string]$RawRecChanged, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$RecChangedFiles)) {
    return $false
  }
  if (-not [string]::Equals($RecState, 'open', [StringComparison]::Ordinal) -or
    $RecChangedFiles -ne $ExpectedChangedFiles -or
    -not [string]::Equals([string](Get-WinGetPubField $RecHead 'sha'), $PullHeadSha, [StringComparison]::Ordinal) -or
    -not [string]::Equals([string](Get-WinGetPubField $RecHead 'ref'), $PullHeadRef, [StringComparison]::Ordinal) -or
    [long]((Get-WinGetPubField $RecHeadRepo 'id') ?? 0L) -ne $PullHeadRepoId -or
    -not [string]::Equals([string](Get-WinGetPubField $RecBase 'sha'), $PullBaseSha, [StringComparison]::Ordinal) -or
    -not [string]::Equals([string](Get-WinGetPubField $RecBase 'ref'), $PullBaseRef, [StringComparison]::Ordinal) -or
    [long]((Get-WinGetPubField $RecBaseRepo 'id') ?? 0L) -ne $PullBaseRepoId -or
    -not [string]::Equals([string](Get-WinGetPubField $RecUser 'login'), $PullAuthor, [StringComparison]::OrdinalIgnoreCase)) {
    return $false
  }
  return $true
}

function Assert-WinGetInPlacePullRequestAuthorized {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)]$Owner,
    [Parameter(Mandatory)]$Pull,
    [Parameter(Mandatory)][int]$PrNumber,
    [bool]$HasReferencePolicy = $false,
    $ReferencePolicyValue = $null,
    [AllowNull()][string]$Identifier = $null,
    [AllowNull()][string]$BaseRef = $null
  )

  $PullState = Get-WinGetPubField $Pull 'state'
  if ($PullState -isnot [string] -or -not [string]::Equals($PullState, 'open', [StringComparison]::Ordinal)) {
    throw "In-place PR #$PrNumber must be open before updating."
  }
  $PullDraft = Get-WinGetPubField $Pull 'draft'
  $PullMerged = Get-WinGetPubField $Pull 'merged'
  if ($PullDraft -isnot [bool] -or $PullDraft -or $PullMerged -isnot [bool] -or $PullMerged) {
    throw "In-place PR #$PrNumber must be affirmatively non-draft and unmerged."
  }
  $PullUser = Get-WinGetPubField $Pull 'user'
  $AuthorLoginRaw = Get-WinGetPubField $PullUser 'login'
  if ($AuthorLoginRaw -isnot [string] -or $AuthorLoginRaw -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*(?:\[bot\])?\z') {
    throw "In-place PR #$PrNumber did not provide a valid author login for policy verification."
  }
  $AuthorLogin = $AuthorLoginRaw

  $PubCfg = Get-WinGetPubField $Publication 'Config'
  $TaskCfg = Get-WinGetPubField $Owner 'Config'
  $PendingCfg = Get-WinGetPubField $PubCfg 'PendingPackage'
  $ExistingCfg = Get-WinGetPubField $PubCfg 'ExistingPackage'

  $PendingAllowed = $false
  if ($PendingCfg -is [Collections.IDictionary] -and [bool](Get-WinGetPubField $PendingCfg 'Enabled')) {
    $PendingAct = if ((Test-WinGetPubKey $PendingCfg 'Action') -and -not [string]::IsNullOrWhiteSpace([string]$PendingCfg['Action'])) { [string]$PendingCfg['Action'] } else { 'UpdatePullRequest' }
    if ($PendingAct -ceq 'UpdatePullRequest') {
      $TrustedPending = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      $PendingAuthorsRaw = Get-WinGetPubField $PendingCfg 'TrustedAuthors'
      if ($null -ne $PendingAuthorsRaw) {
        foreach ($Author in @($PendingAuthorsRaw)) {
          if ($Author -is [string] -and -not [string]::IsNullOrWhiteSpace($Author)) { $null = $TrustedPending.Add($Author) }
        }
      }
      if ($TrustedPending.Contains($AuthorLogin)) { $PendingAllowed = $true }
    }
  }

  $ExistingAllowed = $false
  $ExistingExplicitEnabled = if ($ExistingCfg -is [Collections.IDictionary] -and (Test-WinGetPubKey $ExistingCfg 'Enabled')) { [bool]$ExistingCfg['Enabled'] } else { $true }
  $EffectiveExistingAction = if ($TaskCfg -is [Collections.IDictionary] -and (Test-WinGetPubKey $TaskCfg 'WinGetExistingPackageAction') -and -not [string]::IsNullOrWhiteSpace([string]$TaskCfg['WinGetExistingPackageAction'])) {
    [string]$TaskCfg['WinGetExistingPackageAction']
  } elseif ($ExistingCfg -is [Collections.IDictionary] -and (Test-WinGetPubKey $ExistingCfg 'Action') -and -not [string]::IsNullOrWhiteSpace([string]$ExistingCfg['Action'])) {
    [string]$ExistingCfg['Action']
  } else {
    'NewPullRequest'
  }
  if ($ExistingExplicitEnabled -and $EffectiveExistingAction -ceq 'UpdatePullRequest' -and $ExistingCfg -is [Collections.IDictionary]) {
    $TrustedExisting = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $ExistingAuthorsRaw = Get-WinGetPubField $ExistingCfg 'TrustedAuthors'
    if ($null -ne $ExistingAuthorsRaw) {
      foreach ($Author in @($ExistingAuthorsRaw)) {
        if ($Author -is [string] -and -not [string]::IsNullOrWhiteSpace($Author)) { $null = $TrustedExisting.Add($Author) }
      }
    }
    if ($TrustedExisting.Contains($AuthorLogin)) { $ExistingAllowed = $true }
  }

  $Authorized = $false
  if ($HasReferencePolicy) {
    if ($ReferencePolicyValue -is [string] -and [string]::Equals($ReferencePolicyValue, 'PendingPackage', [StringComparison]::Ordinal)) {
      $Authorized = $PendingAllowed
    } elseif ($ReferencePolicyValue -is [string] -and [string]::Equals($ReferencePolicyValue, 'ExistingPackage', [StringComparison]::Ordinal)) {
      $Authorized = $ExistingAllowed
    } else {
      $Authorized = $false
    }
  } else {
    # Legacy saved plans without ReferencePolicy cannot distinguish PendingPackage vs ExistingPackage by saved field alone.
    # Fast-path when both policies permit this author; otherwise, when PendingPackage permits the author,
    # require live proof that the package is absent from destination AND the PR satisfies the PendingPackage
    # single-package addition-only contract (fail closed on any lookup/validation error).
    if ($PendingAllowed -and $ExistingAllowed) {
      $Authorized = $true
    } elseif ($PendingAllowed -and -not [string]::IsNullOrWhiteSpace($Identifier) -and -not [string]::IsNullOrWhiteSpace($BaseRef)) {
      try {
        $Authorized = [bool](Test-WinGetLegacyPendingPackagePullRequest -Publication $Publication -Pull $Pull -PrNumber $PrNumber -Identifier $Identifier -BaseRef $BaseRef)
      } catch {
        $Authorized = $false
      }
    } else {
      $Authorized = $false
    }
  }
  if (-not $Authorized) {
    throw "Pending in-place PR #$PrNumber authored by '$AuthorLogin' is no longer authorized for in-place updates under current publication policy."
  }
  return $AuthorLogin
}

function Resolve-WinGetPullRequestTitleCredential {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)]$Pull
  )

  $SecretVar = Get-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore
  if ($null -eq $SecretVar) { return $null }
  $Secrets = $SecretVar.Value
  if ($null -eq $Secrets -or $Secrets -isnot [Collections.IDictionary]) {
    throw 'Global DumplingsSecret must be a dictionary when configured.'
  }

  foreach ($Entry in $Secrets.GetEnumerator()) {
    if ($Entry.Key -is [string] -and [string]::Equals($Entry.Key, '__DumplingsSecretParseError', [StringComparison]::Ordinal) -and $null -ne $Entry.Value) {
      $ParseSentinel = $Entry.Value.PSObject.Properties['__DumplingsAuthorTokenConfigError']
      if ($null -ne $ParseSentinel -and -not [string]::IsNullOrWhiteSpace([string]$ParseSentinel.Value)) {
        throw [string]$ParseSentinel.Value
      }
      throw 'A configured secret source could not be parsed cleanly.'
    }
  }

  $MapMatches = [Collections.Generic.List[object]]::new()
  foreach ($Entry in $Secrets.GetEnumerator()) {
    if ($Entry.Key -is [string] -and [string]::Equals($Entry.Key, 'GitHubPullRequestAuthorTokens', [StringComparison]::OrdinalIgnoreCase)) {
      $MapMatches.Add($Entry)
    }
  }
  if ($MapMatches.Count -eq 0) { return $null }
  if ($MapMatches.Count -gt 1) {
    throw "Secret 'GitHubPullRequestAuthorTokens' is defined ambiguously."
  }
  $AuthorMap = $MapMatches[0].Value
  if ($null -ne $AuthorMap -and $AuthorMap -isnot [Collections.IDictionary]) {
    $SentinelProp = $AuthorMap.PSObject.Properties['__DumplingsAuthorTokenConfigError']
    if ($null -ne $SentinelProp -and -not [string]::IsNullOrWhiteSpace([string]$SentinelProp.Value)) {
      throw [string]$SentinelProp.Value
    }
  }
  if ($AuthorMap -isnot [Collections.IDictionary]) {
    throw "Secret 'GitHubPullRequestAuthorTokens' must be a mapping of GitHub logins to tokens."
  }

  $PullUser = Get-WinGetPubField $Pull 'user'
  $AuthorLoginRaw = Get-WinGetPubField $PullUser 'login'
  $AuthorLogin = if ($AuthorLoginRaw -is [string]) { $AuthorLoginRaw } else { '' }
  $MatchedEntries = [Collections.Generic.List[object]]::new()
  $EntryCount = 0
  foreach ($Entry in $AuthorMap.GetEnumerator()) {
    $EntryCount++
    if ($Entry.Key -isnot [string] -or $Entry.Key -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*(?:\[bot\])?\z') {
      throw "Secret 'GitHubPullRequestAuthorTokens' contains a malformed author key."
    }
    if (-not [string]::IsNullOrWhiteSpace($AuthorLogin) -and [string]::Equals($Entry.Key, $AuthorLogin, [StringComparison]::OrdinalIgnoreCase)) {
      $MatchedEntries.Add($Entry)
    }
  }
  if ($EntryCount -gt 0 -and [string]::IsNullOrWhiteSpace($AuthorLogin)) {
    $PrNumber = Get-WinGetPubField $Pull 'number'
    throw "Pull request #$PrNumber did not provide an author login to match against 'GitHubPullRequestAuthorTokens'."
  }
  if ($MatchedEntries.Count -eq 0) { return $null }
  if ($MatchedEntries.Count -gt 1) {
    throw "Secret 'GitHubPullRequestAuthorTokens' contains ambiguous entries for pull request author '$AuthorLogin'."
  }

  $SecureToken = ConvertTo-WinGetValidatedAuthorSecureToken -RawToken $MatchedEntries[0].Value -AuthorLogin $AuthorLogin
  try {
    if (-not (Test-WinGetPullRequestExplicitTokenMethod -Target $Publication.PullRequest -Name 'GetAuthenticatedUser' -ExpectedArgs 1) -or
      -not (Test-WinGetPullRequestExplicitTokenMethod -Target $Publication.PullRequest -Name 'SetPullRequestTitle' -ExpectedArgs 3)) {
      throw "Publication '$($Publication.Id)' pull request provider does not support explicit pull request author credentials for '$AuthorLogin'."
    }
    $Verified = $null
    $PriorErrCount = if ($null -ne $global:Error) { $global:Error.Count } else { 0 }
    $PriorErrTop = if ($PriorErrCount -gt 0) { $global:Error[0] } else { $null }
    try {
      $Verified = $Publication.PullRequest.GetAuthenticatedUser($SecureToken)
    } catch {
      $SafeErr = Format-WinGetSanitizedCredentialError -ErrorRecord $_ -Token $SecureToken
      throw "Configured pull request author credential for '$AuthorLogin' could not be verified through GitHub's authenticated-user endpoint: $SafeErr"
    } finally {
      Remove-WinGetErrorHistorySince -PriorTopError $PriorErrTop -PriorErrorCount $PriorErrCount
    }
    $VerifiedLoginRaw = Get-WinGetPubField $Verified 'login'
    $VerifiedIdRaw = Get-WinGetPubField $Verified 'id'
    $VerifiedId = 0L
    $HasValidId = if ($VerifiedIdRaw -is [int] -or $VerifiedIdRaw -is [long] -or $VerifiedIdRaw -is [int16] -or $VerifiedIdRaw -is [uint32]) {
      $VerifiedId = [long]$VerifiedIdRaw
      $VerifiedId -gt 0
    } elseif ($VerifiedIdRaw -is [uint64]) {
      $VerifiedIdRaw -gt 0 -and $VerifiedIdRaw -le [uint64][long]::MaxValue -and [long]::TryParse($VerifiedIdRaw.ToString([Globalization.CultureInfo]::InvariantCulture), [ref]$VerifiedId) -and $VerifiedId -gt 0
    } elseif ($VerifiedIdRaw -is [string] -and $VerifiedIdRaw -cmatch '\A[1-9][0-9]*\z') {
      [long]::TryParse($VerifiedIdRaw, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$VerifiedId) -and $VerifiedId -gt 0
    } else {
      $false
    }
    if ($VerifiedLoginRaw -isnot [string] -or [string]::IsNullOrWhiteSpace($VerifiedLoginRaw) -or -not $HasValidId) {
      throw "Configured pull request author credential for '$AuthorLogin' did not return a valid authenticated GitHub user."
    }
    if (-not [string]::Equals($VerifiedLoginRaw, $AuthorLogin, [StringComparison]::OrdinalIgnoreCase)) {
      $SafeVerifiedLogin = if ($VerifiedLoginRaw -cmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*(?:\[bot\])?\z') {
        Format-WinGetSanitizedCredentialError -ErrorRecord $VerifiedLoginRaw -Token $SecureToken
      } else {
        '[unrecognized account]'
      }
      throw "Configured pull request author credential for '$AuthorLogin' authenticated as '$SafeVerifiedLogin' instead of '$AuthorLogin'."
    }
    $ResultToken = $SecureToken
    $SecureToken = $null
    return $ResultToken
  } finally {
    if ($null -ne $SecureToken) { $SecureToken.Dispose() }
  }
}

function Resolve-WinGetPublicationStateOwner {
  param ($Task)
  if ($null -eq $Task) { return $null }
  $Owner = if (Test-WinGetPubFieldPresent $Task 'StateOwner') { Get-WinGetPubField $Task 'StateOwner' } else { $Task }
  if ($null -eq $Owner) { return $null }
  if (-not (Test-WinGetPubFieldPresent $Owner 'Config')) { return $null }
  if ([bool](Get-WinGetPubField $Owner 'IsDynamic')) { return $null }
  if (-not [string]::IsNullOrWhiteSpace([string](Get-WinGetPubField $Owner 'ScriptText'))) { return $null }
  $HasScriptPath = -not [string]::IsNullOrWhiteSpace([string](Get-WinGetPubField $Owner 'ScriptPath'))
  $HasPath = -not [string]::IsNullOrWhiteSpace([string](Get-WinGetPubField $Owner 'Path'))
  if (-not $HasScriptPath -and -not $HasPath) { return $null }
  if (-not (Test-WinGetPubFieldPresent $Owner 'TaskData')) { return $null }
  return $Owner
}

function Request-WinGetPublicationClaim {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)][Collections.IDictionary]$Target,
    [Parameter(Mandatory)][string]$Identifier,
    [Parameter(Mandatory)][string]$BaseRef
  )

  $ClaimKey = Get-WinGetDestinationClaimKey `
    -Kind ([string]$Target['Kind']) `
    -Owner ([string]$Target['Owner']) `
    -Repository ([string]$Target['Repository']) `
    -RepositoryId ([string]$Target['RepositoryId']) `
    -ManifestPath ([string]$Target['ManifestPath']) `
    -PackageIdentifier $Identifier `
    -Mode ([string]$Publication.Config.Mode) `
    -Branch $BaseRef
  $IsDynamic = [bool](Get-WinGetPubField $Task 'IsDynamic')
  $ParentTask = [string](Get-WinGetPubField $Task 'ParentTask')
  $AllowOwners = if ($IsDynamic -and -not [string]::IsNullOrWhiteSpace($ParentTask)) { @($ParentTask) } else { @() }

  $TaskName = [string](Get-WinGetPubField $Task 'Name')
  if (Get-Command -Name 'Request-DumplingsClaim' -CommandType Function, Alias -ErrorAction Ignore) {
    $Res = Request-DumplingsClaim -Namespace 'winget.destination' -Key $ClaimKey -Owner $TaskName -AllowOwner $AllowOwners
    return $Res
  }
  if ((Get-Command -Name 'Test-DumplingsCoordinatorRpc' -CommandType Function, Alias -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc)) {
    $Res = Invoke-DumplingsCoordinatorRpc -Method 'core.claim.acquire' -Params @{
      Namespace  = 'winget.destination'
      Key        = $ClaimKey
      Owner      = $TaskName
      AllowOwner = $AllowOwners
    }
    return @{ Acquired = [bool]$Res['Acquired']; Owner = [string]$Res['Owner'] }
  }
  $Storage = Get-Variable DumplingsStorage -Scope Global -ValueOnly -ErrorAction Ignore
  if ($Storage -is [Collections.IDictionary]) {
    if (-not (Test-WinGetPubKey $Storage '__DumplingsWinGetDestinationClaims') -or $Storage['__DumplingsWinGetDestinationClaims'] -isnot [Collections.Concurrent.ConcurrentDictionary[string, string]]) {
      $Storage['__DumplingsWinGetDestinationClaims'] = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    }
    $Claims = $Storage['__DumplingsWinGetDestinationClaims']
    [string]$ExistingOwner = $null
    if ($Claims.TryAdd($ClaimKey, $TaskName)) {
      return @{ Acquired = $true; Owner = $TaskName }
    }
    $null = $Claims.TryGetValue($ClaimKey, [ref]$ExistingOwner)
    $Allowed = ($ExistingOwner -ceq $TaskName) -or ($AllowOwners -ccontains $ExistingOwner)
    return @{ Acquired = $Allowed; Owner = $ExistingOwner }
  }
  return @{ Acquired = $true; Owner = $TaskName }
}

function Complete-WinGetPublicationInstanceId {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Ids = [ordered]@{}
  $BaseDir = try { (Get-Location -PSProvider FileSystem -ErrorAction Stop).ProviderPath } catch { $null }
  if ($BaseDir) {
    foreach ($FileName in @('Preset.yaml', 'Preset.Local.yaml', 'Presets/core.yaml', 'Presets/winget-publication.yaml', 'Presets/parsers.yaml')) {
      $PresetFile = [IO.Path]::Combine($BaseDir, $FileName)
      if (-not [IO.File]::Exists($PresetFile)) { continue }
      try {
        $Text = [IO.File]::ReadAllText($PresetFile)
        foreach ($Match in [regex]::Matches($Text, '(?m)^\s*-\s*id:\s*([A-Za-z][A-Za-z0-9._-]*)\s*\r?\n\s*name:\s*([^\r\n]+)')) {
          $IdVal = $Match.Groups[1].Value.Trim()
          $NameVal = $Match.Groups[2].Value.Trim()
          if (($NameVal -ilike '*WinGet.Publication*' -or $NameVal -ilike '*WinGet.Repository*') -and -not $Ids.Contains($IdVal)) {
            $Ids[$IdVal] = "$NameVal instance from $FileName"
          }
        }
      } catch { $null = $_ }
    }
  }
  foreach ($Key in $Ids.Keys) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Ids[$Key])
    }
  }
}

function Get-WinGetPublicationPendingPlanKey {
  param (
    [Collections.IDictionary]$TargetBinding,
    [string]$PackageIdentifier,
    [string]$PackageVersion,
    [AllowNull()]$SnapshotId,
    [string]$PlanHash
  )
  $Parts = @(
    $TargetBinding.Mode
    $TargetBinding.Writer.Kind
    [string]$TargetBinding.Writer.RepositoryId
    $TargetBinding.Writer.ManifestPath
    $TargetBinding.Destination.Kind
    [string]$TargetBinding.Destination.RepositoryId
    $TargetBinding.Destination.ManifestPath
    $TargetBinding.BaseRef
    $PackageIdentifier
    $PackageVersion
    $SnapshotId
    $PlanHash
  )
  $Json = ConvertTo-Json -InputObject $Parts -Compress
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Json))).ToLowerInvariant()
}

function ConvertTo-CompactPublicationReceiptIdentity {
  param ([AllowNull()]$Identity)
  $Sanitized = ConvertTo-PublicationReceiptIdentity $Identity
  if ($Sanitized -isnot [Collections.IDictionary]) { return $Sanitized }
  $Out = [ordered]@{}
  if (Test-WinGetPubKey $Sanitized 'Kind') { $Out['Kind'] = $Sanitized['Kind'] }
  if (Test-WinGetPubKey $Sanitized 'RepositoryId') { $Out['RepositoryId'] = $Sanitized['RepositoryId'] }
  if (Test-WinGetPubKey $Sanitized 'ManifestPath') {
    # Never omit empty string ManifestPath — canonical binding key requires a string.
    $Out['ManifestPath'] = if ($null -eq $Sanitized['ManifestPath']) { '' } else { [string]$Sanitized['ManifestPath'] }
  }
  return $Out
}

function ConvertTo-CompactSettledPublicationReceipt {
  param ([Parameter(Mandatory)][Collections.IDictionary]$Receipt)
  $Compact = [ordered]@{}
  $SkipFields = @('Content', 'OutputPath', 'RemovalReceipts', 'Baseline', 'Deletions', 'RemovalReason', 'PullRequestTitle')
  $OptionalNonEmpty = @('PullRequestUrl', 'Branch', 'BaseCommit', 'Commit', 'ActionShape', 'TaskPackageIdentifier')
  foreach ($Name in $Receipt.Keys) {
    if ($Name -cin $SkipFields) { continue }
    $Val = $Receipt[$Name]
    if ($Name -cin 'Writer', 'Destination') {
      $Compact[$Name] = ConvertTo-CompactPublicationReceiptIdentity $Val
      continue
    }
    if ($Name -ceq 'PullRequestNumber' -and $null -eq $Val) { continue }
    if ($Name -cin $OptionalNonEmpty -and ($null -eq $Val -or ($Val -is [string] -and [string]::IsNullOrWhiteSpace($Val)))) { continue }
    $Compact[$Name] = Copy-Object $Val
  }
  return $Compact
}

function Set-WinGetPublicationReceiptInData {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Data,
    [Parameter(Mandatory)][Collections.IDictionary]$Receipt
  )

  if ($Receipt.Status -in 'Planned', 'ClaimedByAnotherTask') { return }
  if (-not (Test-WinGetPubKey $Data 'Publications') -or $Data['Publications'] -isnot [Collections.IDictionary]) { $Data['Publications'] = [ordered]@{} }
  $Pubs = $Data['Publications']
  $Key = Get-WinGetPublicationReceiptKey $Receipt
  $IsSettled = Test-WinGetPublicationSettledStatus -Status $Receipt['Status']
  $Saved = if ($IsSettled) {
    ConvertTo-CompactSettledPublicationReceipt -Receipt $Receipt
  } else {
    $Full = [ordered]@{}
    foreach ($Name in $Receipt.Keys) { if ($Name -cnotin 'Content', 'OutputPath', 'RemovalReceipts', 'PullRequestTitle') { $Full[$Name] = Copy-Object $Receipt[$Name] } }
    foreach ($Name in 'Writer', 'Destination') { $Full[$Name] = ConvertTo-PublicationReceiptIdentity $Receipt[$Name] }
    if ((Test-WinGetPubKey $Full 'Baseline') -and $Full['Baseline'] -is [Collections.IDictionary] -and (Test-WinGetPubKey $Full['Baseline'] 'Identity') -and $Full['Baseline']['Identity']) { $Full['Baseline']['Identity'] = ConvertTo-PublicationReceiptIdentity $Full['Baseline']['Identity'] }
    $Full
  }
  if ((Test-WinGetPubKey $Saved 'SnapshotId') -and $Saved['SnapshotId'] -and $IsSettled) {
    foreach ($OldKey in @($Pubs.Keys)) {
      $Old = $Pubs[$OldKey]
      if ($Old['SnapshotId'] -ne $Saved['SnapshotId'] -or $Old['PackageIdentifier'] -cne $Saved['PackageIdentifier'] -or $Old['PackageVersion'] -cne $Saved['PackageVersion']) { continue }
      $OldRoute = Copy-Object $Old
      $OldRoute['ContentHash'] = $Saved['ContentHash']
      $OldRoute['PlanHash'] = $Saved['PlanHash']
      if ((Get-WinGetPublicationReceiptKey $OldRoute) -ceq $Key -and $OldKey -cne $Key) { $null = $Pubs.Remove($OldKey) }
    }
  }
  $Pubs[$Key] = $Saved
}

function Remove-MatchingUnfinishedWinGetReceipt {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Data,
    [Parameter(Mandatory)][Collections.IDictionary]$Filter,
    [string[]]$AllowedStatuses = @('Prepared', 'AwaitingPullRequest')
  )
  if (-not (Test-WinGetPubKey $Data 'Publications') -or $Data['Publications'] -isnot [Collections.IDictionary]) { return $false }
  $FilterBKey = [string](Get-WinGetPubField $Filter 'BindingKey')
  $FilterId = [string](Get-WinGetPubField $Filter 'PackageIdentifier')
  $FilterVer = [string](Get-WinGetPubField $Filter 'PackageVersion')
  $FilterSnap = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $Filter 'SnapshotId')
  $FilterPlanHash = [string](Get-WinGetPubField $Filter 'PlanHash')
  $FilterBranch = [string](Get-WinGetPubField $Filter 'Branch')
  $FilterPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Filter 'PullRequestNumber')
  $PubsMap = $Data['Publications']
  $Removed = $false
  foreach ($PubKey in @($PubsMap.Keys)) {
    $PubRec = $PubsMap[$PubKey]
    if ($PubRec -isnot [Collections.IDictionary]) { continue }
    $PubStatus = Get-WinGetPubField $PubRec 'Status'
    if ($PubStatus -isnot [string] -or $PubStatus -cnotin $AllowedStatuses) { continue }
    if (-not [string]::Equals((Get-WinGetPublicationCanonicalBindingKey -Binding $PubRec), $FilterBKey, [StringComparison]::Ordinal)) { continue }
    if (-not [string]::Equals([string](Get-WinGetPubField $PubRec 'PackageIdentifier'), $FilterId, [StringComparison]::Ordinal)) { continue }
    if (-not [string]::IsNullOrWhiteSpace($FilterVer) -and
      -not [string]::Equals([string](Get-WinGetPubField $PubRec 'PackageVersion'), $FilterVer, [StringComparison]::Ordinal)) {
      continue
    }
    if ($null -ne $FilterSnap) {
      $RecSnapVal = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $PubRec 'SnapshotId')
      if ($null -eq $RecSnapVal -or $RecSnapVal -ne $FilterSnap) { continue }
    }
    if (-not [string]::IsNullOrWhiteSpace($FilterPlanHash) -and
      -not [string]::Equals([string](Get-WinGetPubField $PubRec 'PlanHash'), $FilterPlanHash, [StringComparison]::Ordinal)) {
      continue
    }
    if (-not [string]::IsNullOrWhiteSpace($FilterBranch) -and
      -not [string]::Equals([string](Get-WinGetPubField $PubRec 'Branch'), $FilterBranch, [StringComparison]::Ordinal)) {
      continue
    }
    if ($FilterPrNum -gt 0) {
      $RecPrVal = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $PubRec 'PullRequestNumber')
      if ($RecPrVal -gt 0 -and $RecPrVal -ne $FilterPrNum) { continue }
    }
    $null = $PubsMap.Remove($PubKey)
    $Removed = $true
  }
  if ($Removed -and $PubsMap.Count -eq 0) {
    $null = $Data.Remove('Publications')
  }
  return $Removed
}

function Invoke-WinGetPublicationReceiptPruning {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Data,
    [AllowNull()]$Owner,
    [AllowNull()][Collections.IDictionary]$CurrentReceipt,
    [int]$MaxSettledPerRoute = 3
  )
  if (-not (Test-WinGetPubKey $Data 'Publications') -or $Data['Publications'] -isnot [Collections.IDictionary] -or $Data['Publications'].Count -eq 0) {
    return $false
  }
  $Pubs = $Data['Publications']
  $ProtectedSnaps = [Collections.Generic.HashSet[long]]::new()
  foreach ($CandSnap in @(
      $(if ($null -ne $CurrentReceipt) { Get-WinGetPubField $CurrentReceipt 'SnapshotId' }),
      $(if ($null -ne $Owner) { Get-WinGetPubField $Owner 'SnapshotId' }),
      (Get-WinGetPubField $Data 'LastScannedSnapshotId')
    )) {
    $ParsedSnap = Get-WinGetPositiveSnapshotId $CandSnap
    if ($null -ne $ParsedSnap) { $null = $ProtectedSnaps.Add($ParsedSnap) }
  }

  $RemainingInPlacePlans = [Collections.Generic.List[object]]::new()
  if ((Test-WinGetPubKey $Data 'PendingPublicationPlans') -and $Data['PendingPublicationPlans'] -is [Collections.IDictionary]) {
    foreach ($PendingItem in @($Data['PendingPublicationPlans'].Values)) {
      if ($PendingItem -isnot [Collections.IDictionary]) { continue }
      $PlanSnap = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $PendingItem 'SnapshotId')
      if ($null -ne $PlanSnap) { $null = $ProtectedSnaps.Add($PlanSnap) }
      $PlanBKey = Get-WinGetPublicationCanonicalBindingKey -Binding (Get-WinGetPubField $PendingItem 'TargetBinding')
      $PlanId = [string](Get-WinGetPubField $PendingItem 'PackageIdentifier')
      $PlanActions = Get-WinGetPubField $PendingItem 'Actions'
      foreach ($PlanAct in @($PlanActions)) {
        if ($PlanAct -isnot [Collections.IDictionary]) { continue }
        if ([string]::Equals([string](Get-WinGetPubField $PlanAct 'Kind'), 'InPlaceUpdate', [StringComparison]::Ordinal)) {
          $ActPr = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $PlanAct 'PullRequestNumber')
          $ActBr = [string](Get-WinGetPubField $PlanAct 'Branch')
          if ($null -ne $PlanSnap -and $ActPr -gt 0 -and -not [string]::IsNullOrWhiteSpace($PlanBKey) -and -not [string]::IsNullOrWhiteSpace($PlanId) -and -not [string]::IsNullOrWhiteSpace($ActBr)) {
            $RemainingInPlacePlans.Add([pscustomobject]@{
                BindingKey = $PlanBKey; PackageIdentifier = $PlanId; PullRequestNumber = $ActPr; Branch = $ActBr; SnapshotId = $PlanSnap
              })
          }
        }
      }
    }
  }

  if ((Test-WinGetPubKey $Data 'PendingMetadata') -and $Data['PendingMetadata'] -is [Collections.IList]) {
    foreach ($IceRow in @($Data['PendingMetadata'])) {
      if ($IceRow -isnot [Collections.IDictionary]) { continue }
      $IceStatus = [string](Get-WinGetPubField $IceRow 'DeliveryStatus')
      $RawIcePending = Get-WinGetPubField $IceRow 'PendingFields'
      $IcePending = @($RawIcePending | Where-Object { $null -ne $_ })
      $IceValues = Get-WinGetPubField $IceRow 'Values'
      $IceValuesCount = if ($IceValues -is [Collections.IDictionary]) { $IceValues.psbase.Count } else { 0 }
      $IsUnsettledIce = ($IceStatus -cne 'Delivered') -or $IcePending.Count -gt 0 -or $IceValuesCount -gt 0
      if (-not $IsUnsettledIce) { continue }
      foreach ($IceSnapRaw in @((Get-WinGetPubField $IceRow 'SnapshotId'), (Get-WinGetPubField $IceRow 'PublicationSnapshotId'))) {
        $IceSnap = Get-WinGetPositiveSnapshotId $IceSnapRaw
        if ($null -ne $IceSnap) { $null = $ProtectedSnaps.Add($IceSnap) }
      }
      $PubDel = Get-WinGetPubField $IceRow 'PublicationDelivery'
      if ($PubDel -is [Collections.IDictionary]) {
        foreach ($DelEntry in @($PubDel.Values)) {
          if ($DelEntry -is [Collections.IDictionary]) {
            $DelSnap = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $DelEntry 'ReceiptSnapshotId')
            if ($null -ne $DelSnap) { $null = $ProtectedSnaps.Add($DelSnap) }
          }
        }
      }
    }
  }

  $ProtectedKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $SettledEntries = [Collections.Generic.List[object]]::new()
  foreach ($PubKey in @($Pubs.Keys)) {
    $Rec = $Pubs[$PubKey]
    if ($Rec -isnot [Collections.IDictionary]) { continue }
    $Status = Get-WinGetPubField $Rec 'Status'
    if (-not (Test-WinGetPublicationSettledStatus -Status $Status)) { continue }
    $RecSnap = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $Rec 'SnapshotId')
    $RecBKey = Get-WinGetPublicationCanonicalBindingKey -Binding $Rec
    $RecId = [string](Get-WinGetPubField $Rec 'PackageIdentifier')
    if ($null -eq $RecSnap -or [string]::IsNullOrWhiteSpace($RecBKey) -or [string]::IsNullOrWhiteSpace($RecId)) { continue }
    $RecPr = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Rec 'PullRequestNumber')
    $RecBranch = [string](Get-WinGetPubField $Rec 'Branch')
    if ($ProtectedSnaps.Contains($RecSnap)) {
      $null = $ProtectedKeys.Add([string]$PubKey)
    }
    if ([string]::Equals([string]$Status, 'UpdatedPullRequest', [StringComparison]::Ordinal) -and $RecPr -gt 0) {
      foreach ($PendingIp in $RemainingInPlacePlans) {
        if ($RecSnap -gt $PendingIp.SnapshotId -and
          $RecPr -eq $PendingIp.PullRequestNumber -and
          [string]::Equals($RecBKey, $PendingIp.BindingKey, [StringComparison]::Ordinal) -and
          [string]::Equals($RecId, $PendingIp.PackageIdentifier, [StringComparison]::Ordinal) -and
          [string]::Equals($RecBranch, $PendingIp.Branch, [StringComparison]::Ordinal)) {
          $null = $ProtectedKeys.Add([string]$PubKey)
          break
        }
      }
    }
    $SettledEntries.Add([pscustomobject]@{
        Key               = [string]$PubKey
        SnapshotId        = $RecSnap
        BindingKey        = $RecBKey
        PackageIdentifier = $RecId
        PullRequestNumber = $RecPr
      })
  }

  $RemovedKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  # Rule C1: Same-PR collapse — keep only the newest settled SnapshotId per (route, package, PR#), plus protected keys.
  $ByPr = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::Ordinal)
  foreach ($Entry in $SettledEntries) {
    if ($Entry.PullRequestNumber -le 0) { continue }
    $PrGroupKey = "$($Entry.BindingKey)|$($Entry.PackageIdentifier)|$($Entry.PullRequestNumber)"
    if (-not $ByPr.ContainsKey($PrGroupKey)) { $ByPr[$PrGroupKey] = [Collections.Generic.List[object]]::new() }
    $ByPr[$PrGroupKey].Add($Entry)
  }
  foreach ($Grp in $ByPr.Values) {
    if ($Grp.Count -le 1) { continue }
    $Ordered = @($Grp | Sort-Object -Property @{ Expression = { $_.SnapshotId }; Descending = $true }, @{ Expression = { $_.Key }; Descending = $false })
    for ($i = 1; $i -lt $Ordered.Count; $i++) {
      if (-not $ProtectedKeys.Contains($Ordered[$i].Key)) {
        $null = $RemovedKeys.Add($Ordered[$i].Key)
      }
    }
  }

  # Rule C2: Per-route retention cap — keep at most MaxSettledPerRoute newest settled receipts per (route, package), plus protected keys.
  $ByRoute = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::Ordinal)
  foreach ($Entry in $SettledEntries) {
    if ($RemovedKeys.Contains($Entry.Key)) { continue }
    $RouteGroupKey = "$($Entry.BindingKey)|$($Entry.PackageIdentifier)"
    if (-not $ByRoute.ContainsKey($RouteGroupKey)) { $ByRoute[$RouteGroupKey] = [Collections.Generic.List[object]]::new() }
    $ByRoute[$RouteGroupKey].Add($Entry)
  }
  foreach ($Grp in $ByRoute.Values) {
    if ($Grp.Count -le $MaxSettledPerRoute) { continue }
    $Ordered = @($Grp | Sort-Object -Property @{ Expression = { $_.SnapshotId }; Descending = $true }, @{ Expression = { $_.Key }; Descending = $false })
    for ($i = $MaxSettledPerRoute; $i -lt $Ordered.Count; $i++) {
      if (-not $ProtectedKeys.Contains($Ordered[$i].Key)) {
        $null = $RemovedKeys.Add($Ordered[$i].Key)
      }
    }
  }

  $Changed = $false
  foreach ($RemKey in $RemovedKeys) {
    if ($Pubs.Contains($RemKey)) {
      $null = $Pubs.Remove($RemKey)
      $Changed = $true
    }
  }
  # Also compact retained legacy settled receipts during the same atomic pass.
  foreach ($KeepKey in @($Pubs.Keys)) {
    $KeepRec = $Pubs[$KeepKey]
    if ($KeepRec -isnot [Collections.IDictionary]) { continue }
    if (-not (Test-WinGetPublicationSettledStatus -Status (Get-WinGetPubField $KeepRec 'Status'))) { continue }
    $Compacted = ConvertTo-CompactSettledPublicationReceipt -Receipt $KeepRec
    if (-not (Test-ObjectValueEqual $KeepRec $Compacted)) {
      $Pubs[$KeepKey] = $Compacted
      $Changed = $true
    }
  }
  if ($Pubs.Count -eq 0) {
    $null = $Data.Remove('Publications')
    $Changed = $true
  }
  return $Changed
}

function Remove-SupersededWinGetInPlacePendingPlans {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Data,
    [Parameter(Mandatory)][Collections.IDictionary]$Receipt,
    [Parameter(Mandatory)][string]$VerifiedLiveHeadSha,
    [AllowNull()][string]$ExcludePlanKey = $null
  )
  if (-not (Test-WinGetPubKey $Data 'PendingPublicationPlans') -or $Data['PendingPublicationPlans'] -isnot [Collections.IDictionary] -or $Data['PendingPublicationPlans'].Count -eq 0) {
    return $false
  }
  $RawRecStatus = Get-WinGetPubField $Receipt 'Status'
  if ($RawRecStatus -isnot [string] -or -not [string]::Equals($RawRecStatus, 'UpdatedPullRequest', [StringComparison]::Ordinal)) { return $false }
  $ReceiptSnap = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $Receipt 'SnapshotId')
  if ($null -eq $ReceiptSnap) { return $false }
  $ReceiptCommit = [string](Get-WinGetPubField $Receipt 'Commit')
  if ($ReceiptCommit -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z' -or
    $VerifiedLiveHeadSha -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z' -or
    -not [string]::Equals($ReceiptCommit, $VerifiedLiveHeadSha, [StringComparison]::Ordinal)) {
    return $false
  }
  $ReceiptPr = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Receipt 'PullRequestNumber')
  if ($ReceiptPr -le 0) {
    return $false
  }
  $ReceiptId = [string](Get-WinGetPubField $Receipt 'PackageIdentifier')
  $ReceiptBranch = [string](Get-WinGetPubField $Receipt 'Branch')
  $ReceiptBKey = Get-WinGetPublicationCanonicalBindingKey -Binding $Receipt
  if ([string]::IsNullOrWhiteSpace($ReceiptId) -or [string]::IsNullOrWhiteSpace($ReceiptBranch) -or [string]::IsNullOrWhiteSpace($ReceiptBKey)) {
    return $false
  }

  $Pruned = $false
  $Plans = $Data['PendingPublicationPlans']
  foreach ($OtherKey in @($Plans.Keys)) {
    if (-not [string]::IsNullOrWhiteSpace($ExcludePlanKey) -and [string]::Equals([string]$OtherKey, $ExcludePlanKey, [StringComparison]::Ordinal)) { continue }
    $OtherPlan = $Plans[$OtherKey]
    if ($OtherPlan -isnot [Collections.IDictionary]) { continue }
    if (-not (Test-WinGetPendingPlanValid -Plan $OtherPlan).IsValid) { continue }
    $OtherSnap = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $OtherPlan 'SnapshotId')
    if ($null -eq $OtherSnap -or $OtherSnap -ge $ReceiptSnap) { continue }
    if (-not [string]::Equals([string](Get-WinGetPubField $OtherPlan 'PackageIdentifier'), $ReceiptId, [StringComparison]::Ordinal)) { continue }
    $OtherBKey = Get-WinGetPublicationCanonicalBindingKey -Binding (Get-WinGetPubField $OtherPlan 'TargetBinding')
    if ([string]::IsNullOrWhiteSpace($OtherBKey) -or -not [string]::Equals($OtherBKey, $ReceiptBKey, [StringComparison]::Ordinal)) { continue }
    $RawOtherActions = Get-WinGetPubField $OtherPlan 'Actions'
    $OtherActions = @($RawOtherActions | Where-Object { $null -ne $_ })
    if ($OtherActions.Count -eq 0) { continue }
    $AllMatchingInPlace = $true
    foreach ($OtherAct in $OtherActions) {
      if ($OtherAct -isnot [Collections.IDictionary]) { $AllMatchingInPlace = $false; break }
      $OtherPr = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $OtherAct 'PullRequestNumber')
      if (-not [string]::Equals([string](Get-WinGetPubField $OtherAct 'Kind'), 'InPlaceUpdate', [StringComparison]::Ordinal) -or
        $OtherPr -le 0 -or
        $OtherPr -ne $ReceiptPr -or -not [string]::Equals([string](Get-WinGetPubField $OtherAct 'Branch'), $ReceiptBranch, [StringComparison]::Ordinal)) {
        $AllMatchingInPlace = $false
        break
      }
    }
    if ($AllMatchingInPlace) {
      $null = $Plans.Remove($OtherKey)
      $Pruned = $true
      foreach ($OtherAct in $OtherActions) {
        $SupRecFilter = [ordered]@{
          BindingKey        = $ReceiptBKey
          PackageIdentifier = $ReceiptId
          PackageVersion    = [string](Get-WinGetPubField $OtherPlan 'PackageVersion')
          SnapshotId        = $OtherSnap
          PlanHash          = [string](Get-WinGetPubField $OtherAct 'PlanHash')
          Branch            = $ReceiptBranch
          PullRequestNumber = $ReceiptPr
        }
        $null = Remove-MatchingUnfinishedWinGetReceipt -Data $Data -Filter $SupRecFilter -AllowedStatuses @('Prepared', 'AwaitingPullRequest', 'AwaitingTitle')
      }
    }
  }
  if ($Pruned -and $Plans.Count -eq 0) {
    $null = $Data.Remove('PendingPublicationPlans')
  }
  return $Pruned
}

function Find-SupersededWinGetInPlaceReceipt {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Data,
    [Parameter(Mandatory)][string]$BindingKey,
    [Parameter(Mandatory)][string]$Identifier,
    [Parameter(Mandatory)][int]$PrNumber,
    [Parameter(Mandatory)][string]$Branch,
    [Parameter(Mandatory)][long]$PlanSnapshotId,
    [Parameter(Mandatory)][string]$LiveHeadSha
  )
  if (-not (Test-WinGetPubKey $Data 'Publications') -or $Data['Publications'] -isnot [Collections.IDictionary]) {
    return $null
  }
  if ($LiveHeadSha -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { return $null }
  foreach ($Rec in @($Data['Publications'].Values)) {
    if ($Rec -isnot [Collections.IDictionary]) { continue }
    $RawRecStatus = Get-WinGetPubField $Rec 'Status'
    if ($RawRecStatus -isnot [string] -or -not [string]::Equals($RawRecStatus, 'UpdatedPullRequest', [StringComparison]::Ordinal)) { continue }
    $RecSnap = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $Rec 'SnapshotId')
    if ($null -eq $RecSnap -or $RecSnap -le $PlanSnapshotId) { continue }
    $RecCommit = [string](Get-WinGetPubField $Rec 'Commit')
    if ($RecCommit -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z' -or -not [string]::Equals($RecCommit, $LiveHeadSha, [StringComparison]::Ordinal)) { continue }
    $RecPr = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Rec 'PullRequestNumber')
    if ($RecPr -le 0 -or $RecPr -ne $PrNumber) {
      continue
    }
    if (-not [string]::Equals([string](Get-WinGetPubField $Rec 'PackageIdentifier'), $Identifier, [StringComparison]::Ordinal)) { continue }
    if (-not [string]::Equals([string](Get-WinGetPubField $Rec 'Branch'), $Branch, [StringComparison]::Ordinal)) { continue }
    $RecBKey = Get-WinGetPublicationCanonicalBindingKey -Binding $Rec
    if ([string]::IsNullOrWhiteSpace($RecBKey) -or -not [string]::Equals($RecBKey, $BindingKey, [StringComparison]::Ordinal)) { continue }
    return $Rec
  }
  return $null
}

function Save-WinGetPublicationStateAtomically {
  param (
    $Task,
    [AllowNull()][Collections.IDictionary]$Receipt,
    [AllowNull()][string]$PlanKey,
    [AllowNull()][Collections.IDictionary]$PendingPlan,
    [switch]$RemovePendingPlan,
    [AllowNull()][string]$VerifiedLiveHeadSha = $null,
    [AllowNull()][Collections.IDictionary]$RetireUnfinishedReceiptFilter = $null
  )

  $Owner = Resolve-WinGetPublicationStateOwner -Task $Task
  if ($null -eq $Owner) { return }
  $Preference = Get-Variable DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
  if (!$Preference -or !$Preference['EnableWrite'] -or $Preference['Dry']) { return }
  $Data = Get-DumplingsTaskData -Context $Owner
  $HadPubs = Test-WinGetPubKey $Data 'Publications'
  $PrevPubs = if ($HadPubs) { Copy-Object $Data['Publications'] } else { $null }
  $HadPlans = Test-WinGetPubKey $Data 'PendingPublicationPlans'
  $PrevPlans = if ($HadPlans) { Copy-Object $Data['PendingPublicationPlans'] } else { $null }
  $Changed = $false
  try {
    if ($null -ne $Receipt -and $Receipt.Status -notin 'Planned', 'ClaimedByAnotherTask') {
      Set-WinGetPublicationReceiptInData -Data $Data -Receipt $Receipt
      $Changed = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($PlanKey)) {
      if ($RemovePendingPlan) {
        if ((Test-WinGetPubKey $Data 'PendingPublicationPlans') -and $Data['PendingPublicationPlans'] -is [Collections.IDictionary] -and (Test-WinGetPubKey $Data['PendingPublicationPlans'] $PlanKey)) {
          $null = $Data['PendingPublicationPlans'].Remove($PlanKey)
          if ($Data['PendingPublicationPlans'].Count -eq 0) {
            $null = $Data.Remove('PendingPublicationPlans')
          }
          $Changed = $true
        }
      } elseif ($null -ne $PendingPlan) {
        if (-not (Test-WinGetPubKey $Data 'PendingPublicationPlans') -or $Data['PendingPublicationPlans'] -isnot [Collections.IDictionary]) {
          $Data['PendingPublicationPlans'] = [ordered]@{}
        }
        $Data['PendingPublicationPlans'][$PlanKey] = Copy-Object $PendingPlan
        $Changed = $true
      }
    }
    if ($RemovePendingPlan -and $null -ne $RetireUnfinishedReceiptFilter) {
      $RetireAllowedStatuses = [string[]]@(if ((Test-WinGetPubKey $RetireUnfinishedReceiptFilter 'AllowedStatuses') -and $null -ne $RetireUnfinishedReceiptFilter['AllowedStatuses']) {
          $RetireUnfinishedReceiptFilter['AllowedStatuses']
        } else {
          'Prepared', 'AwaitingPullRequest'
        })
      if (Remove-MatchingUnfinishedWinGetReceipt -Data $Data -Filter $RetireUnfinishedReceiptFilter -AllowedStatuses $RetireAllowedStatuses) {
        $Changed = $true
      }
    }
    $RawSaveRecStatus = if ($null -ne $Receipt) { Get-WinGetPubField $Receipt 'Status' } else { $null }
    if ($null -ne $Receipt -and -not [string]::IsNullOrWhiteSpace($VerifiedLiveHeadSha) -and
      $RawSaveRecStatus -is [string] -and [string]::Equals($RawSaveRecStatus, 'UpdatedPullRequest', [StringComparison]::Ordinal)) {
      if (Remove-SupersededWinGetInPlacePendingPlans -Data $Data -Receipt $Receipt -VerifiedLiveHeadSha $VerifiedLiveHeadSha -ExcludePlanKey $PlanKey) {
        $Changed = $true
      }
    }
    if ($null -ne $Receipt -and (Test-WinGetPublicationSettledStatus -Status $RawSaveRecStatus)) {
      if (Invoke-WinGetPublicationReceiptPruning -Data $Data -Owner $Owner -CurrentReceipt $Receipt) {
        $Changed = $true
      }
    }
    if ($Changed) {
      Save-DumplingsTaskData -Context $Owner
    }
  } catch {
    if ($HadPubs) { $Data['Publications'] = $PrevPubs } else { $null = $Data.Remove('Publications') }
    if ($HadPlans) { $Data['PendingPublicationPlans'] = $PrevPlans } else { $null = $Data.Remove('PendingPublicationPlans') }
    throw
  }
}

function Save-WinGetPendingPublicationPlan {
  param ($Task, [Parameter(Mandatory)][string]$PlanKey, [Parameter(Mandatory)][Collections.IDictionary]$Plan)
  Save-WinGetPublicationStateAtomically -Task $Task -PlanKey $PlanKey -PendingPlan $Plan
}

function Remove-WinGetPendingPublicationPlan {
  param ($Task, [Parameter(Mandatory)][string]$PlanKey)
  Save-WinGetPublicationStateAtomically -Task $Task -PlanKey $PlanKey -RemovePendingPlan
}

function ConvertTo-PublicationAdditionsBase64 {
  param ([AllowNull()][Collections.IDictionary]$Additions)
  $Out = [ordered]@{}
  if ($Additions -is [Collections.IDictionary]) {
    foreach ($Pair in $Additions.GetEnumerator()) {
      $Out[[string]$Pair.Key] = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$Pair.Value))
    }
  }
  return $Out
}

function ConvertFrom-PublicationAdditionsBase64 {
  param ([AllowNull()][Collections.IDictionary]$ActionRecord)
  $Out = [ordered]@{}
  if ($ActionRecord -isnot [Collections.IDictionary]) { return $Out }
  if ((Test-WinGetPubKey $ActionRecord 'AdditionsBase64') -and $ActionRecord['AdditionsBase64'] -is [Collections.IDictionary]) {
    foreach ($Pair in $ActionRecord['AdditionsBase64'].GetEnumerator()) {
      $Out[[string]$Pair.Key] = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$Pair.Value))
    }
    return $Out
  }
  if ((Test-WinGetPubKey $ActionRecord 'Additions') -and $ActionRecord['Additions'] -is [Collections.IDictionary]) {
    foreach ($Pair in $ActionRecord['Additions'].GetEnumerator()) {
      $Out[[string]$Pair.Key] = [string]$Pair.Value
    }
  }
  return $Out
}

function Get-WinGetPublicationTitle {
  param (
    [Parameter(Mandatory)][string]$Identifier,
    [Parameter(Mandatory)][string]$Version,
    [AllowNull()][string]$ReferenceIdentifier,
    [AllowNull()][string[]]$PublishedVersions,
    [AllowNull()][string]$PublishedPackageVersion,
    [switch]$PackageIsMissing,
    [AllowNull()][string]$SourceVersion,
    [switch]$HasRealVersion,
    [AllowNull()][string]$OverrideCommitType,
    [AllowNull()][string]$ActionShape
  )

  $CommitType = if (-not [string]::IsNullOrWhiteSpace($OverrideCommitType)) {
    $OverrideCommitType.Trim()
  } elseif ($PackageIsMissing -or (-not [string]::IsNullOrWhiteSpace($ReferenceIdentifier) -and $Identifier -cne $ReferenceIdentifier)) {
    'New package'
  } else {
    $NormalizedPublished = [string[]]@($PublishedVersions | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($NormalizedPublished.Count -eq 0 -and [string]::IsNullOrWhiteSpace($PublishedPackageVersion)) {
      'New package'
    } elseif ($NormalizedPublished -ccontains $Version) {
      'Update'
    } else {
      $HighestPublished = if ($NormalizedPublished.Count -gt 0) {
        [string]($NormalizedPublished | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1)
      } else {
        $PublishedPackageVersion
      }
      if ([string]::IsNullOrWhiteSpace($HighestPublished)) {
        'New package'
      } else {
        switch (([WinGetVersion]$Version).CompareTo([WinGetVersion]$HighestPublished)) {
          { $_ -gt 0 } { 'New version'; continue }
          0 { 'Update'; continue }
          { $_ -lt 0 } {
            if ($ActionShape -ceq 'AddAndRemove') { 'Rollback' } else { 'Add version' }
            continue
          }
        }
      }
    }
  }

  $Suffix = if ($HasRealVersion -and -not [string]::IsNullOrWhiteSpace($SourceVersion)) { " ($SourceVersion)" } else { '' }
  return "${CommitType}: ${Identifier} version ${Version}${Suffix}"
}

function Invoke-WinGetBranchPlanAction {
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)][Collections.IDictionary]$Writer,
    [Parameter(Mandatory)][Collections.IDictionary]$Target,
    [Parameter(Mandatory)][string]$BaseRef,
    [Parameter(Mandatory)][Collections.IDictionary]$ActionRecord,
    [Parameter(Mandatory)][Collections.IDictionary]$Receipt,
    [AllowNull()][string]$PlanKey,
    [AllowNull()][Collections.IDictionary]$PendingPlan,
    [AllowEmptyCollection()][object[]]$CloseCandidates = @(),
    [scriptblock]$Logger = { param($Message, $Level) if ($Level -ceq 'Warning') { Write-Warning $Message } else { Write-Verbose "[$Level] $Message" } },
    [switch]$PersistReceipt
  )

  $Additions = ConvertFrom-PublicationAdditionsBase64 -ActionRecord $ActionRecord
  $Deletions = [string[]]@($ActionRecord['Deletions'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
  $Branch = [string]$ActionRecord['Branch']
  $BaseSha = [string]$ActionRecord['BaseSha']
  $Message = [string]$ActionRecord['Message']
  $Changes = @{ Message = $Message; Additions = $Additions; Deletions = $Deletions; BaseSha = $BaseSha }

  $Recovered = $false
  $Head = $null
  if ($ActionRecord['Status'] -cin 'AwaitingPullRequest', 'Prepared' -and -not [string]::IsNullOrWhiteSpace([string]$ActionRecord['Commit']) -and $Publication.Writer.PSObject.Methods['GetPlanCommit']) {
    $VerifiedHead = [string]($Publication.Writer.GetPlanCommit($Branch, $Changes))
    if (-not [string]::Equals($VerifiedHead, [string]$ActionRecord['Commit'], [StringComparison]::Ordinal)) {
      throw 'The saved publication branch changed; refusing to overwrite it.'
    }
    $Head = $VerifiedHead
    $Recovered = $true
  }

  if (-not $Recovered -and $Publication.Config.Mode -ceq 'PullRequest') {
    $FastForwardStatus = $null
    if ($Writer.RepositoryId -cne $Target.RepositoryId) {
      if ([string]::IsNullOrWhiteSpace($Publication.Config['ForkBaseRef'])) { throw 'Fork publication requires ForkBaseRef.' }
      $WriterFastForward = $Publication.Writer.PSObject.Methods['FastForward']
      if ($null -ne $WriterFastForward -and @($WriterFastForward.OverloadDefinitions | Where-Object { ($_ -split ',').Count -ge 4 }).Count -gt 0) {
        $FastForwardStatus = [string]($Publication.Writer.FastForward($Publication.Config.ForkBaseRef, $Target, $BaseSha, $BaseRef))
      } else {
        $FastForwardStatus = [string]($Publication.Writer.FastForward($Publication.Config.ForkBaseRef, $Target, $BaseSha))
      }
    }
    try {
      if ($Writer.RepositoryId -cne $Target.RepositoryId -and $Publication.Writer.PSObject.Methods['CreateBranchFromTarget']) {
        $null = $Publication.Writer.CreateBranchFromTarget($Branch, $BaseSha, $Target, $BaseRef)
      } else {
        $null = $Publication.Writer.CreateBranch($Branch, $BaseSha)
      }
    } catch {
      $BranchError = $_
      $BranchHandled = $false
      $BranchConfirmedAbsent = $false
      if ($Publication.Writer.PSObject.Methods['GetPlanCommit']) {
        try {
          $Head = $Publication.Writer.GetPlanCommit($Branch, $Changes)
          $Recovered = $true
          $BranchHandled = $true
        } catch { $null = $_ }
      }
      if (-not $BranchHandled -and $Publication.Writer.PSObject.Methods['GetHead']) {
        try {
          $ExistingHead = $Publication.Writer.GetHead($Branch)
          if ($ExistingHead -and [string]::Equals([string]$ExistingHead.Sha, $BaseSha, [StringComparison]::Ordinal)) {
            $BranchHandled = $true
          }
        } catch {
          if (Test-WinGetHttpNotFoundError -ErrorRecord $_) {
            $BranchConfirmedAbsent = $true
          }
        }
      }
      if (-not $BranchHandled -and $BranchConfirmedAbsent -and
        (Test-WinGetHttpNotFoundError -ErrorRecord $BranchError) -and
        $Writer.RepositoryId -cne $Target.RepositoryId -and
        $FastForwardStatus -cin 'Synced', 'Updated', 'Unchanged', 'Reset' -and
        -not [string]::IsNullOrWhiteSpace([string]$Publication.Config['ForkBaseRef']) -and
        [string]::Equals([string]$ActionRecord['Status'], 'Prepared', [StringComparison]::Ordinal) -and
        [string]::IsNullOrWhiteSpace([string]$ActionRecord['Commit'])) {
        $ForkBaseRef = [string]$Publication.Config['ForkBaseRef']
        $ForkHead = $Publication.Writer.GetHead($ForkBaseRef)
        $ForkHeadSha = if ($null -ne $ForkHead) { [string](Get-WinGetPubField $ForkHead 'Sha') } else { '' }
        $ForkBaseAuthorized = ($FastForwardStatus -cin 'Synced', 'Updated')
        if (-not $ForkBaseAuthorized -and $FastForwardStatus -cin 'Unchanged', 'Reset') {
          $PrSvcCheck = Get-WinGetPubField $Publication 'PullRequest'
          if ($null -ne $PrSvcCheck -and $PrSvcCheck.PSObject.Methods['GetHead']) {
            $UpstreamHeadSha = [string](Get-WinGetPubField ($PrSvcCheck.GetHead($BaseRef)) 'Sha')
            $ForkBaseAuthorized = (-not [string]::IsNullOrWhiteSpace($UpstreamHeadSha) -and [string]::Equals($ForkHeadSha, $UpstreamHeadSha, [StringComparison]::Ordinal))
          }
        }
        if ($ForkBaseAuthorized -and $ForkHeadSha -cmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z' -and
          -not [string]::Equals($ForkHeadSha, $BaseSha, [StringComparison]::Ordinal)) {
          Assert-WinGetForkBaseRebaseSafe `
            -Publication $Publication -Writer $Writer -BaseRef $BaseRef -OldBaseSha $BaseSha -ForkHeadSha $ForkHeadSha `
            -ActionRecord $ActionRecord -Receipt $Receipt -Deletions $Deletions
          $OldBaseSha = $BaseSha
          $BaseSha = $ForkHeadSha
          $Changes['BaseSha'] = $ForkHeadSha
          $ActionRecord['BaseSha'] = $ForkHeadSha
          $Receipt.BaseCommit = $ForkHeadSha
          if (-not [string]::IsNullOrWhiteSpace($PlanKey) -and $null -ne $PendingPlan) {
            Save-WinGetPublicationStateAtomically -Task $Task -Receipt $(if ($PersistReceipt) { $Receipt }) -PlanKey $PlanKey -PendingPlan $PendingPlan
          }
          $null = & $Logger "GitHub rejected creating branch '$Branch' at base '$OldBaseSha' with HTTP 404; rebasing unpublished branch action onto fork '$ForkBaseRef' head '$ForkHeadSha'." 'Warning'
          $Publication.Writer.CreateBranch($Branch, $ForkHeadSha)
          $BranchHandled = $true
        }
      }
      if (-not $BranchHandled) { throw $BranchError }
    }
  }
  if (-not $Recovered) {
    if ([string]::Equals([string]$ActionRecord['Status'], 'AwaitingPullRequest', [StringComparison]::Ordinal)) {
      throw 'Pending AwaitingPullRequest action could not be reconciled to its recorded commit; refusing to create a fresh commit.'
    }
    if ([string]::Equals([string]$ActionRecord['Shape'], 'Remove', [StringComparison]::Ordinal)) {
      if ($null -ne $Additions -and $Additions.Count -gt 0) {
        throw 'Refusing to commit a standalone Remove branch action that contains manifest additions.'
      }
    } else {
      $RuntimeAddCheck = Test-WinGetActionAdditionsValid -Action $ActionRecord -ActionIndex 0 -KindLabel 'BranchAction'
      if (-not [bool]$RuntimeAddCheck.IsValid) {
        throw "Refusing to commit non-removal branch action: $(Format-WinGetDiagnosticToken -Value $RuntimeAddCheck.Reason -MaxLength 256)."
      }
      if ($null -eq $Additions -or $Additions.Count -eq 0) {
        throw 'Refusing to commit non-removal branch action without manifest additions.'
      }
      foreach ($AddPair in ([Collections.IDictionary]$Additions).GetEnumerator()) {
        if ($AddPair.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($AddPair.Value)) {
          throw 'Refusing to commit non-removal branch action with empty or whitespace manifest content.'
        }
      }
    }
    try { $Head = $Publication.Writer.Commit($Branch, $BaseSha, $Changes) }
    catch {
      $CommitError = $_
      if (!$Publication.Writer.PSObject.Methods['GetPlanCommit']) { throw }
      try {
        $Head = $Publication.Writer.GetPlanCommit($Branch, $Changes)
      } catch {
        throw $CommitError
      }
    }
  }

  $Receipt.Branch = $Branch
  $Receipt.BaseCommit = $BaseSha
  $Receipt.Commit = $Head
  $ActionRecord['Commit'] = $Head

  if ([string]::Equals([string]$Head, $BaseSha, [StringComparison]::Ordinal)) {
    $Receipt.Status = 'Unchanged'
    $ActionRecord['Status'] = 'Unchanged'
    $null = $ActionRecord.Remove('AdditionsBase64')
    $null = $ActionRecord.Remove('Additions')
    $CanRemovePlan = $PendingPlan -and (@($PendingPlan.Actions | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0) -and (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $PendingPlan))
    Save-WinGetPublicationStateAtomically -Task $Task -Receipt $(if ($PersistReceipt) { $Receipt }) -PlanKey $PlanKey -PendingPlan $(if (-not $CanRemovePlan) { $PendingPlan }) -RemovePendingPlan:$CanRemovePlan
    return $Receipt
  }
  if ($Publication.Config.Mode -ceq 'Commit') {
    $Receipt.Status = 'Committed'
    $ActionRecord['Status'] = 'Committed'
    $null = $ActionRecord.Remove('AdditionsBase64')
    $null = $ActionRecord.Remove('Additions')
    $CanRemovePlan = $PendingPlan -and (@($PendingPlan.Actions | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0) -and (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $PendingPlan))
    Save-WinGetPublicationStateAtomically -Task $Task -Receipt $(if ($PersistReceipt) { $Receipt }) -PlanKey $PlanKey -PendingPlan $(if (-not $CanRemovePlan) { $PendingPlan }) -RemovePendingPlan:$CanRemovePlan
    return $Receipt
  }
  if ($Publication.PullRequest.PSObject.Methods['IsPlanApplied']) {
    $PlanAlreadyApplied = $false
    try {
      $PlanAlreadyApplied = [bool]$Publication.PullRequest.IsPlanApplied($BaseRef, $Changes)
    } catch {
      $null = & $Logger "Failed to compare candidate changes with the current target: $_. Continuing PR submission." 'Warning'
    }
    if ($PlanAlreadyApplied) {
      $Receipt.Status = 'Unchanged'
      $ActionRecord['Status'] = 'Unchanged'
      $null = $ActionRecord.Remove('AdditionsBase64')
      $null = $ActionRecord.Remove('Additions')
      $CanRemovePlan = $PendingPlan -and (@($PendingPlan.Actions | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0) -and (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $PendingPlan))
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $(if ($PersistReceipt) { $Receipt }) -PlanKey $PlanKey -PendingPlan $(if (-not $CanRemovePlan) { $PendingPlan }) -RemovePendingPlan:$CanRemovePlan
      return $Receipt
    }
  }

  $Receipt.Status = 'AwaitingPullRequest'
  $ActionRecord['Status'] = 'AwaitingPullRequest'
  Save-WinGetPublicationStateAtomically -Task $Task -Receipt $(if ($PersistReceipt) { $Receipt }) -PlanKey $PlanKey -PendingPlan $PendingPlan

  $Title = if (-not [string]::IsNullOrWhiteSpace($Message)) { $Message } else { "$($Receipt.PackageIdentifier) version $($Receipt.PackageVersion)" }
  $HasSavedBodyBase64 = (Test-WinGetPubKey $ActionRecord 'BodyBase64') -and $null -ne $ActionRecord['BodyBase64']
  $HasSavedBody = $HasSavedBodyBase64 -or ((Test-WinGetPubKey $ActionRecord 'Body') -and $null -ne $ActionRecord['Body'])
  $Body = if ($HasSavedBodyBase64) {
    ConvertFrom-WinGetPublicationBodyBase64 -BodyBase64 ([string]$ActionRecord['BodyBase64'])
  } elseif ($HasSavedBody) {
    [string]$ActionRecord['Body']
  } else {
    # Hook-free deterministic fallback only for legacy saved plans missing Body/BodyBase64.
    # Persist BodyBase64 BEFORE OpenPullRequest so subsequent retries replay the exact fallback verbatim.
    $FallbackKind = if ([string]$ActionRecord['Shape'] -ceq 'Remove') { 'Removal' } else { 'Primary' }
    $ComputedFallback = Get-WinGetPublicationPullRequestBody -Publication $Publication -Writer $Writer -Task $Task -Receipt $Receipt -Kind $FallbackKind -ActionShape ([string]$ActionRecord['Shape']) -Identifier ([string]$Receipt.PackageIdentifier) -Version ([string]$Receipt.PackageVersion) -SourceVersion ([string]$Receipt.SourceVersion) -Title $Title -SkipHooks -Logger $Logger
    $ActionRecord['BodyBase64'] = ConvertTo-WinGetPublicationBodyBase64 -Body $ComputedFallback
    if (-not [string]::IsNullOrWhiteSpace($PlanKey) -and $null -ne $PendingPlan) {
      Save-WinGetPublicationStateAtomically -Task $Task -PlanKey $PlanKey -PendingPlan $PendingPlan
    }
    $HasSavedBody = $true
    $ComputedFallback
  }
  $Result = Complete-WinGetPublicationPullRequest -Publication $Publication -Receipt $Receipt -Title $Title -Body $Body -VerbatimSaved:$HasSavedBody
  $ActionRecord['Status'] = $Result.Status
  $ActionRecord['PullRequestNumber'] = $Result.PullRequestNumber
  $ActionRecord['PullRequestUrl'] = $Result.PullRequestUrl
  $null = $ActionRecord.Remove('AdditionsBase64')
  $null = $ActionRecord.Remove('Additions')
  $CanRemovePlan = $PendingPlan -and (@($PendingPlan.Actions | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0) -and (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $PendingPlan))
  Save-WinGetPublicationStateAtomically -Task $Task -Receipt $(if ($PersistReceipt) { $Result }) -PlanKey $PlanKey -PendingPlan $(if (-not $CanRemovePlan) { $PendingPlan }) -RemovePendingPlan:$CanRemovePlan

  if ($Result.Status -ceq 'Submitted') {
    $HookKind = if ([string]$ActionRecord['Shape'] -ceq 'Remove') { 'Removal' } else { 'Primary' }
    $null = Invoke-WinGetPullRequestPublishedHook -Publication $Publication -Task $Task -Receipt $Result -Kind $HookKind -ActionShape ([string]$ActionRecord['Shape']) -Title $Title -Logger $Logger
  }

  $Closed = [Collections.Generic.HashSet[int]]::new()
  foreach ($Pull in $CloseCandidates) {
    if ($Pull.number -eq $Result.PullRequestNumber -or !$Closed.Add([int]$Pull.number)) { continue }
    try {
      $Current = $Publication.PullRequest.GetPullRequest($Pull.number)
      if ($Current.state -cne 'open') { continue }
      if (-not [string]::Equals([string]$Current.head.sha, [string]$Pull.head.sha, [StringComparison]::Ordinal)) { throw 'The PR head changed after comparison.' }
      $null = $Publication.PullRequest.ClosePullRequest($Pull.number)
    } catch { $null = & $Logger "Could not close superseded PR #$($Pull.number): $_" 'Warning' }
  }
  return $Result
}

function Resolve-WinGetDestinationVersionRefresh {
  param (
    [Parameter(Mandatory)]$Destination,
    [Parameter(Mandatory)][string]$BaseSha,
    [Parameter(Mandatory)][string]$PublicationId,
    [Parameter(Mandatory)][string]$Identifier,
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string[]]$FreshDestVersions,
    [bool]$ReaderWasRollback,
    [bool]$ExactFromDestBase,
    [AllowNull()]$Reference,
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)][hashtable]$Options,
    [bool]$SkipInstallerAnalysis,
    [bool]$PreserveReleaseNotes,
    [Parameter(Mandatory)][scriptblock]$Logger
  )

  $DestLatest = [string]($FreshDestVersions | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1)
  if (-not $ReaderWasRollback -and [WinGetVersion]$DestLatest -gt [WinGetVersion]$Version) {
    throw "Refusing to publish '$Identifier/$Version': a newer version '$DestLatest' is already published at destination '$PublicationId'."
  }
  $Result = [ordered]@{
    DestVersions           = $FreshDestVersions
    DestLatest             = $DestLatest
    RefreshedExact         = $false
    ExactPublishedManifest = $null
    RebuiltManifest        = $false
    Updated                = $null
    Content                = $null
    ContentHash            = $null
    Provenance             = $null
  }
  if ($FreshDestVersions -ccontains $Version -and -not $ExactFromDestBase) {
    $DestExactRead = $Destination.ReadManifestsAt($Identifier, $Version, $BaseSha)
    if ($null -eq $DestExactRead -or $DestExactRead.Status -cne 'Found') {
      throw "The published target version '$Identifier/$Version' is unavailable at destination '$PublicationId'."
    }
    $ExactManifest = ConvertFrom-WinGetManifestYaml -Content $DestExactRead.Documents
    $Result.RefreshedExact = $true
    $Result.ExactPublishedManifest = $ExactManifest
    if ($null -eq $Reference) {
      $NewUpdated = New-WinGetPublicationManifest -Task $Task -Manifest (Copy-Object $ExactManifest) @Options -SkipInstallerAnalysis:$SkipInstallerAnalysis -PreserveReleaseNotes:$PreserveReleaseNotes -Logger $Logger
      $NewValidation = Get-WinGetManifestValidationResult -Manifest $NewUpdated
      if (!$NewValidation.IsValid) { throw "Manifest validation failed: $($NewValidation.Errors.Message -join '; ')" }
      $NewContent = ConvertTo-WinGetManifestYaml -Manifest $NewUpdated
      $Result.RebuiltManifest = $true
      $Result.Updated = $NewUpdated
      $Result.Content = $NewContent
      $Result.ContentHash = Get-WinGetPublicationContentHash -Content $NewContent
      if ((Test-WinGetPubKey $DestExactRead 'Provenance') -and $null -ne $DestExactRead['Provenance']) {
        $Result.Provenance = $DestExactRead['Provenance']
      }
    }
  }
  return $Result
}

function Invoke-WinGetManifestPublication {
  <#
  .SYNOPSIS
    Generate, validate and publish one candidate through its bound repository services.
  .PARAMETER Publication
    Service supplied by a configured WinGet.Publication instance.
  .PARAMETER Task
    Task context or explicit-state view. Installer files are borrowed.
  .PARAMETER Dry
    Return the complete plan and write review manifests, but perform no remote writes.
  .PARAMETER OutputPath
    Optional output leaf. Without it the caller receives content without writing files.
  .PARAMETER SkipInstallerAnalysis
    Pass the task's explicit installer-analysis policy to manifest projection.
  .PARAMETER IsRecovery
    Enforce strict recovery semantics (forbids IgnorePRCheck/Force bypass, fails closed on incomplete PR checks).
  .PARAMETER Logger
    Message and severity callback. Does not receive credentials or transport objects.
  .OUTPUTS
    A receipt with destination identities, content hash, baseline provenance and outcome.
  #>
  [CmdletBinding()]
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param (
    [Parameter(Mandatory)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGet.Publication' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetPublicationInstanceId -WordToComplete $w } $wordToComplete }
      })]
    $Publication,
    [Parameter(Mandatory)]$Task,
    [switch]$Dry,
    [string]$OutputPath,
    [switch]$SkipInstallerAnalysis,
    [switch]$IsRecovery,
    [scriptblock]$Logger = { param($Message, $Level) if ($Level -ceq 'Warning') { Write-Warning $Message } else { Write-Verbose "[$Level] $Message" } }
  )

  $TaskCfg = Get-WinGetPubField $Task 'Config'
  $TaskState = Get-WinGetPubField $Task 'CurrentState'
  $PubCfg = Get-WinGetPubField $Publication 'Config'
  $ReferenceId = Get-WinGetPubField $TaskCfg 'WinGetIdentifier'
  $Identifier = (Get-WinGetPubField $TaskCfg 'WinGetNewPackageIdentifier') ?? $ReferenceId
  $Version = if (Test-WinGetPubKey $TaskState 'RealVersion') { $TaskState['RealVersion'] } else { Get-WinGetPubField $TaskState 'Version' }
  $HasHistorical = Test-WinGetPubKey $TaskCfg 'HistoricalUpdate'
  $IsHistorical = [bool]($HasHistorical -and $TaskCfg['HistoricalUpdate'])
  if ($HasHistorical -and $TaskCfg['HistoricalUpdate'] -isnot [bool]) {
    throw 'HistoricalUpdate must be a boolean.'
  }

  $ExistingPkgCfg = Get-WinGetPubField $PubCfg 'ExistingPackage'
  $EffectiveExistingAction = if ((Test-WinGetPubKey $TaskCfg 'WinGetExistingPackageAction') -and -not [string]::IsNullOrWhiteSpace([string]$TaskCfg['WinGetExistingPackageAction'])) {
    $RawExistingAction = [string]$TaskCfg['WinGetExistingPackageAction']
    if ($RawExistingAction -cnotin 'NewPullRequest', 'UpdatePullRequest') {
      throw "Invalid WinGetExistingPackageAction '$RawExistingAction'. Expected NewPullRequest or UpdatePullRequest."
    }
    $RawExistingAction
  } elseif ($ExistingPkgCfg -and (Get-WinGetPubField $ExistingPkgCfg 'Action')) {
    [string](Get-WinGetPubField $ExistingPkgCfg 'Action')
  } else {
    'NewPullRequest'
  }
  if ($EffectiveExistingAction -ceq 'UpdatePullRequest' -and (-not $ExistingPkgCfg -or -not @((Get-WinGetPubField $ExistingPkgCfg 'TrustedAuthors') | Where-Object { $null -ne $_ }).Count)) {
    throw 'WinGetExistingPackageAction UpdatePullRequest requires ExistingPackage.TrustedAuthors on the publication.'
  }

  Assert-WinGetPublicationPolicy -Config $Publication.Config

  # For full-intent recovery, establish destination presence & latest published version directly on
  # the pinned destination head for the EFFECTIVE identifier (including renames!) BEFORE consulting
  # the (potentially stale/local-first) baseline reader, and carry that verified head through planning.
  # For HistoricalUpdate recovery, require the exact version to exist at the pinned destination and
  # generate the correction directly from those pinned destination documents!
  $RecoveryVerifiedHead = $null
  $RecoveryDestCheckedVersions = $false
  $RecoveryDestVersions = [string[]]@()
  $RecoveryHistoricalBaseline = $null
  if ($IsRecovery) {
    $RecoveryDest = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Writer } else { $Publication.PullRequest }
    $RecoveryBaseRef = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Config.Branch } else { $Publication.Config.BaseRef }
    $RecoveryVerifiedHead = $RecoveryDest.GetHead($RecoveryBaseRef)
    if ($IsHistorical) {
      if ($ReferenceId -cne $Identifier) {
        throw 'HistoricalUpdate cannot change PackageIdentifier.'
      }
      $RecoveryHistoricalBaseline = $RecoveryDest.ReadManifestsAt($Identifier, $Version, $RecoveryVerifiedHead.Sha)
      if ($RecoveryHistoricalBaseline.Status -cne 'Found') {
        throw "HistoricalUpdate recovery requires exact published version '$Identifier/$Version' to exist at destination '$($Publication.Id)'."
      }
      if ($RecoveryDest.PSObject.Methods['GetVersionsAt']) {
        $DestVersions = $RecoveryDest.GetVersionsAt($Identifier, $RecoveryVerifiedHead.Sha)
        if ($DestVersions.Status -ceq 'Found' -and $DestVersions.Versions.Count -gt 0) {
          $RecoveryDestCheckedVersions = $true
          $RecoveryDestVersions = [string[]]@($DestVersions.Versions)
        }
      }
    } else {
      if ($RecoveryDest.PSObject.Methods['GetVersionsAt']) {
        $DestVersions = $RecoveryDest.GetVersionsAt($Identifier, $RecoveryVerifiedHead.Sha)
        $RecoveryDestCheckedVersions = $true
        if ($DestVersions.Status -ceq 'Found' -and $DestVersions.Versions.Count -gt 0) {
          $RecoveryDestVersions = [string[]]@($DestVersions.Versions)
          if ($DestVersions.Versions -ccontains $Version) {
            # Confirm exact valid manifest set at the same SHA (never settle on bare version filename alone).
            $ConfirmedTarget = $RecoveryDest.ReadManifestsAt($Identifier, $Version, $RecoveryVerifiedHead.Sha)
            if ($ConfirmedTarget.Status -ceq 'Found') {
              $WriterIdentity = $Publication.Writer.GetIdentity()
              $TargetIdentity = if ($Publication.Config.Mode -ceq 'PullRequest') { $Publication.PullRequest.GetIdentity() } else { $WriterIdentity }
              return [ordered]@{
                TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = $Version
                Writer = $WriterIdentity; Destination = $TargetIdentity; BaseRef = $RecoveryBaseRef; ContentHash = ''
                BaseCommit = $RecoveryVerifiedHead.Sha; Commit = $RecoveryVerifiedHead.Sha
                Baseline = $null; Status = 'Unchanged'; Content = $null
                SourceVersion = (Get-WinGetPubField $TaskState 'Version'); SnapshotId = (Get-WinGetPubField $Task 'SnapshotId')
              }
            }
          }
          $DestLatest = $DestVersions.Versions | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1
          if ([WinGetVersion]$DestLatest -gt [WinGetVersion]$Version) {
            throw "Refusing to recover '$Identifier/$Version': a newer version '$DestLatest' is already published."
          }
        }
      } else {
        $RecoveryTargetRead = $RecoveryDest.ReadManifestsAt($Identifier, $Version, $RecoveryVerifiedHead.Sha)
        if ($RecoveryTargetRead.Status -ceq 'Found') {
          $WriterIdentity = $Publication.Writer.GetIdentity()
          $TargetIdentity = if ($Publication.Config.Mode -ceq 'PullRequest') { $Publication.PullRequest.GetIdentity() } else { $WriterIdentity }
          return [ordered]@{
            TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = $Version
            Writer = $WriterIdentity; Destination = $TargetIdentity; BaseRef = $RecoveryBaseRef; ContentHash = ''
            BaseCommit = $RecoveryVerifiedHead.Sha; Commit = $RecoveryVerifiedHead.Sha
            Baseline = $null; Status = 'Unchanged'; Content = $null
            SourceVersion = (Get-WinGetPubField $TaskState 'Version'); SnapshotId = (Get-WinGetPubField $Task 'SnapshotId')
          }
        }
        throw "Recovery for '$Identifier/$Version' requires a destination service supporting GetVersionsAt to confirm no newer version is published."
      }
    }
  }

  # Keep baseline discovery strictly side-effect-free (never trigger POST /merge-upstream
  # before validation, destination claim acquisition, and durable Prepared persistence).
  # Skip unused Reader.GetVersions when HistoricalUpdate recovery already pinned destination documents!
  $Versions = $null
  $TraceText = ''
  if ($null -eq $RecoveryHistoricalBaseline) {
    $Versions = $Publication.Reader.GetVersions($ReferenceId)
    $TraceText = if ((Test-WinGetPubKey $Versions 'Trace') -and $null -ne $Versions['Trace']) {
      Format-WinGetRepositoryReadTrace -Trace $Versions['Trace']
    } else {
      ''
    }
    if ($TraceText) {
      $null = & $Logger "WinGet baseline resolution ($ReferenceId): $TraceText" 'Verbose'
    }
  }
  $TraceSuffix = if ($TraceText) { " ($TraceText)" } else { '' }

  $PublishedVersions = [string[]]@()
  $PublishedManifest = $null
  $ExactPublishedManifest = $null
  $Reference = $null
  $PreserveReleaseNotes = $false

  if ($IsHistorical) {
    if ($ReferenceId -cne $Identifier) {
      throw 'HistoricalUpdate cannot change PackageIdentifier.'
    }
    if ($null -ne $RecoveryHistoricalBaseline) {
      $PublishedVersions = if ($RecoveryDestCheckedVersions) { $RecoveryDestVersions } else { [string[]]@($Version) }
      $Baseline = $RecoveryHistoricalBaseline
    } else {
      if ($Versions.Status -cne 'Found' -or -not $Versions.Versions.Count -or $Versions.Versions -cnotcontains $Version) {
        throw "HistoricalUpdate requires exact published version '$ReferenceId/$Version' to exist in publication '$($Publication.Id)'$TraceSuffix."
      }
      $PublishedVersions = [string[]]@($Versions.Versions)
      $Baseline = if ($Versions['Snapshot']) {
        $Publication.Reader.ReadManifests($ReferenceId, $Version, $Versions.Snapshot)
      } else {
        $Publication.Reader.ReadManifests($ReferenceId, $Version)
      }
      if ($Baseline.Status -cne 'Found') { throw "The exact historical baseline '$ReferenceId/$Version' is unavailable." }
    }
    $PublishedManifest = ConvertFrom-WinGetManifestYaml -Content $Baseline.Documents
    $ExactPublishedManifest = $PublishedManifest
    $Manifest = Copy-Object $PublishedManifest
    $PreserveReleaseNotes = $true
  } elseif ($Versions.Status -ceq 'Found' -and $Versions.Versions.Count) {
    $PublishedVersions = [string[]]@($Versions.Versions)
    $ReferenceVersion = $Versions.Versions | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1
    if ($IsRecovery -and -not $RecoveryDestCheckedVersions -and -not $IsHistorical -and $ReferenceId -ceq $Identifier -and [WinGetVersion]$ReferenceVersion -gt [WinGetVersion]$Version) {
      throw "Refusing to recover '$Identifier/$Version': a newer version '$ReferenceVersion' is already published."
    }
    $Baseline = if ($Versions['Snapshot']) {
      $Publication.Reader.ReadManifests($ReferenceId, $ReferenceVersion, $Versions.Snapshot)
    } else {
      $Publication.Reader.ReadManifests($ReferenceId, $ReferenceVersion)
    }
    if ($Baseline.Status -cne 'Found') { throw "The selected baseline '$ReferenceId/$ReferenceVersion' is unavailable." }
    $PublishedManifest = ConvertFrom-WinGetManifestYaml -Content $Baseline.Documents
    if ($ReferenceId -ceq $Identifier -and $PublishedVersions -ccontains $Version) {
      if ($ReferenceVersion -ceq $Version) {
        $ExactPublishedManifest = $PublishedManifest
      } else {
        $ExactRead = if ($Versions['Snapshot']) {
          $Publication.Reader.ReadManifests($ReferenceId, $Version, $Versions.Snapshot)
        } else {
          $Publication.Reader.ReadManifests($ReferenceId, $Version)
        }
        if ($ExactRead.Status -ceq 'Found') {
          $ExactPublishedManifest = ConvertFrom-WinGetManifestYaml -Content $ExactRead.Documents
        }
      }
    }
    $Manifest = Copy-Object $PublishedManifest
    if (-not $IsRecovery -and $EffectiveExistingAction -ceq 'UpdatePullRequest') {
      $Reference = Find-WinGetPublicationReference -Publication $Publication -PackageIdentifier $ReferenceId -PublishedVersion $ReferenceVersion -Logger $Logger
    }
  } elseif (-not $IsRecovery -and $Versions.Status -in 'PackageNotFound', 'MissingLocalRoot' -and $Publication.Config['PendingPackage'] -and $Publication.Config.PendingPackage['Enabled']) {
    $Reference = Find-WinGetPublicationReference -Publication $Publication -PackageIdentifier $ReferenceId -Logger $Logger
    if (!$Reference) { throw "No trusted pending baseline was found for '$ReferenceId'$TraceSuffix." }
  } else {
    throw "No baseline manifests were found for '$ReferenceId' in publication '$($Publication.Id)'$TraceSuffix."
  }

  if ($Reference) {
    if ([WinGetVersion]$Version -lt [WinGetVersion]$Reference.PackageVersion) { throw 'The candidate version sorts below the trusted pending baseline.' }
    $Manifest = Copy-Object $Reference.Manifest
    $Baseline = @{ Provenance = @{ PullRequestNumber = $Reference.PullRequest.number; Revision = $Reference.HeadSha; Identity = $Publication.PullRequest.GetIdentity() } }
  }
  $Options = @{}
  if (Test-WinGetPubKey $PubCfg 'ManifestVersion') { $Options.ManifestVersion = $PubCfg['ManifestVersion'] }
  $Updated = New-WinGetPublicationManifest -Task $Task -Manifest $Manifest @Options -SkipInstallerAnalysis:$SkipInstallerAnalysis -PreserveReleaseNotes:$PreserveReleaseNotes -Logger $Logger
  $Validation = Get-WinGetManifestValidationResult -Manifest $Updated
  if (!$Validation.IsValid) { throw "Manifest validation failed: $($Validation.Errors.Message -join '; ')" }
  $Content = ConvertTo-WinGetManifestYaml -Manifest $Updated
  $ContentHash = Get-WinGetPublicationContentHash -Content $Content
  $Writer = $Publication.Writer.GetIdentity()
  $Target = if ($Publication.Config.Mode -ceq 'PullRequest') { $Publication.PullRequest.GetIdentity() } else { $Writer }
  if ($Writer.ManifestPath -cne $Target.ManifestPath) { throw 'The writer and PR target must use the same manifest root.' }
  $BaseRef = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Config.Branch } else { $Publication.Config.BaseRef }

  $Receipt = [ordered]@{
    TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = $Version
    Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = $ContentHash
    Baseline = $Baseline.Provenance; Status = 'Planned'; Content = $Content
    SourceVersion = (Get-WinGetPubField $TaskState 'Version'); SnapshotId = (Get-WinGetPubField $Task 'SnapshotId')
  }

  $Preference = Get-Variable DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
  # Ordinary legacy PR bypass is Force OR global IgnorePRCheck OR task IgnorePRCheck. Never bypassed in recovery.
  $BypassBlockingPrs = (-not $IsRecovery) -and (
    [bool](${Preference}?['Force']) -or
    [bool](${Preference}?['IgnorePRCheck']) -or
    [bool]((Test-WinGetPubKey $TaskCfg 'IgnorePRCheck') -and $TaskCfg['IgnorePRCheck'])
  )

  $Open = if ($Publication.Config.Mode -ceq 'PullRequest') {
    Get-WinGetPublicationOpenPullRequests -Publication $Publication -Identifier $Identifier -Logger $Logger -CandidateVersion $Version -FailOnSearchError:$IsRecovery
  } else {
    @{ SelfPullRequests = @(); BlockingPullRequests = @() }
  }
  $Blocking = @($Open.BlockingPullRequests | Where-Object { !$Reference -or $_.number -ne $Reference.PullRequest.number })
  if ($Blocking.Count) {
    if ($BypassBlockingPrs) {
      $null = & $Logger "Ignoring blocking pull request(s) #$($Blocking.number -join ', #') for '$Identifier/$Version' as configured." 'Warning'
    } else {
      $Receipt.Status = 'BlockedByPullRequest'
      $Receipt.BlockingPullRequests = @($Blocking.number)
      if ($IsRecovery) {
        throw "Recovery for '$Identifier/$Version' is blocked by open pull request(s): #$($Blocking.number -join ', #')."
      }
      return $Receipt
    }
  }

  $Removal = @{ Deletions = @(); Reason = $null; Inferred = $false; RemoveVersion = $null; LookupStatus = $null }
  $Destination = $Publication.Config.Mode -ceq 'Commit' ? $Publication.Writer : $Publication.PullRequest
  $Base = $RecoveryVerifiedHead
  $DestCheckedVersions = $RecoveryDestCheckedVersions
  $EffectiveDestVersions = $RecoveryDestVersions
  $TaskHasRemoveLastVersion = Test-WinGetPubKey $TaskCfg 'RemoveLastVersion'
  $PubHasRemoveLastVersion = Test-WinGetPubKey $PubCfg 'RemoveLastVersion'
  if ($TaskHasRemoveLastVersion -and $TaskCfg['RemoveLastVersion'] -isnot [bool]) {
    throw 'Task RemoveLastVersion must be a boolean.'
  }
  $IsExplicitRemoveLastVersion = (
    ($TaskHasRemoveLastVersion -and [bool]$TaskCfg['RemoveLastVersion']) -or
    (-not $TaskHasRemoveLastVersion -and $PubHasRemoveLastVersion -and [bool]$PubCfg['RemoveLastVersion'])
  )
  $NeedsRemovalCheck = (-not $IsHistorical) -and $PublishedManifest -and (
    $IsExplicitRemoveLastVersion -or
    (-not $TaskHasRemoveLastVersion -and -not $PubHasRemoveLastVersion -and $ReferenceId -ceq $Identifier -and $PublishedManifest.Installers.Count)
  )
  $ReaderWasRollback = ($ReferenceId -ceq $Identifier -and $null -ne $PublishedManifest -and ([WinGetVersion]$Version -lt [WinGetVersion]$PublishedManifest.PackageVersion))
  $ExactFromDestBase = $false
  if ($NeedsRemovalCheck) {
    if (-not $Base) { $Base = $Destination.GetHead($BaseRef) }
    $RemovalRefAlreadyChecked = $RecoveryDestCheckedVersions -and ($ReferenceId -ceq $Identifier)
    $RemovalTargetVersion = if ($RemovalRefAlreadyChecked) {
      if ($RecoveryDestVersions.Count -gt 0) {
        [string]($RecoveryDestVersions | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1)
      } else { '' }
    } else {
      [string]$PublishedManifest.PackageVersion
    }
    if ($IsExplicitRemoveLastVersion -and -not $RemovalRefAlreadyChecked -and $Destination.PSObject.Methods['GetVersionsAt']) {
      $DestVersionsResult = $Destination.GetVersionsAt($ReferenceId, $Base.Sha)
      if ($null -ne $DestVersionsResult -and $DestVersionsResult.Status -ceq 'Found' -and $DestVersionsResult.Versions.Count -gt 0) {
        $FreshDestVersions = [string[]]@($DestVersionsResult.Versions)
        $RemovalTargetVersion = [string]($FreshDestVersions | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1)
        if ($ReferenceId -ceq $Identifier) {
          $Refresh = Resolve-WinGetDestinationVersionRefresh `
            -Destination $Destination -BaseSha $Base.Sha -PublicationId $Publication.Id `
            -Identifier $Identifier -Version $Version -FreshDestVersions $FreshDestVersions `
            -ReaderWasRollback $ReaderWasRollback -ExactFromDestBase $ExactFromDestBase `
            -Reference $Reference -Task $Task -Options $Options `
            -SkipInstallerAnalysis $SkipInstallerAnalysis -PreserveReleaseNotes $PreserveReleaseNotes -Logger $Logger
          $DestCheckedVersions = $true
          $EffectiveDestVersions = $Refresh.DestVersions
          if ($Refresh.RefreshedExact) {
            $ExactPublishedManifest = $Refresh.ExactPublishedManifest
            $ExactFromDestBase = $true
          }
          if ($Refresh.RebuiltManifest) {
            $Updated = $Refresh.Updated
            $Content = $Refresh.Content
            $ContentHash = $Refresh.ContentHash
            $Receipt.Content = $Content
            $Receipt.ContentHash = $ContentHash
            if ($null -ne $Refresh.Provenance) { $Receipt.Baseline = $Refresh.Provenance }
          }
        }
      } else {
        throw 'The published version selected for removal is unavailable.'
      }
    }
    if (-not [string]::IsNullOrWhiteSpace($RemovalTargetVersion) -and ($ReferenceId -cne $Identifier -or $RemovalTargetVersion -cne $Updated.PackageVersion)) {
      $Removal = Get-WinGetPublicationRemoval -Publication $Publication -Identifier $Identifier -ReferenceIdentifier $ReferenceId -ReferenceManifest $PublishedManifest -UpdatedManifest $Updated -Revision $Base.Sha -Logger $Logger -TaskConfig $TaskCfg -ReferenceVersion $RemovalTargetVersion
      if (-not $IsExplicitRemoveLastVersion -and -not $RemovalRefAlreadyChecked -and
        ($Removal.LookupStatus -ceq 'VersionNotFound' -or $Removal.Deletions.Count -gt 0) -and
        $Destination.PSObject.Methods['GetVersionsAt']) {
        $FallbackDestVersions = $null
        try {
          $FallbackDestVersions = $Destination.GetVersionsAt($ReferenceId, $Base.Sha)
        } catch {
          $null = & $Logger "Could not refresh destination versions for '$ReferenceId': $_. Continuing without inferred removal." 'Warning'
          $Removal = @{ Deletions = @(); Reason = $null; Inferred = $true; RemoveVersion = $null; LookupStatus = $Removal.LookupStatus }
        }
        if ($null -ne $FallbackDestVersions) {
          if ($FallbackDestVersions.Status -ceq 'Found' -and $FallbackDestVersions.Versions.Count -gt 0) {
            $FreshInferredVersions = [string[]]@($FallbackDestVersions.Versions)
            $FreshRemovalVersion = [string]($FreshInferredVersions | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1)
            if ($ReferenceId -ceq $Identifier) {
              $Refresh = Resolve-WinGetDestinationVersionRefresh `
                -Destination $Destination -BaseSha $Base.Sha -PublicationId $Publication.Id `
                -Identifier $Identifier -Version $Version -FreshDestVersions $FreshInferredVersions `
                -ReaderWasRollback $ReaderWasRollback -ExactFromDestBase $ExactFromDestBase `
                -Reference $Reference -Task $Task -Options $Options `
                -SkipInstallerAnalysis $SkipInstallerAnalysis -PreserveReleaseNotes $PreserveReleaseNotes -Logger $Logger
              $DestCheckedVersions = $true
              $EffectiveDestVersions = $Refresh.DestVersions
              if ($Refresh.RefreshedExact) {
                $ExactPublishedManifest = $Refresh.ExactPublishedManifest
                $ExactFromDestBase = $true
              }
              if ($Refresh.RebuiltManifest) {
                $Updated = $Refresh.Updated
                $Content = $Refresh.Content
                $ContentHash = $Refresh.ContentHash
                $Receipt.Content = $Content
                $Receipt.ContentHash = $ContentHash
                if ($null -ne $Refresh.Provenance) { $Receipt.Baseline = $Refresh.Provenance }
              }
            }
            if ($FreshRemovalVersion -cne $RemovalTargetVersion) {
              if (-not [string]::IsNullOrWhiteSpace($FreshRemovalVersion) -and ($ReferenceId -cne $Identifier -or $FreshRemovalVersion -cne $Updated.PackageVersion)) {
                $Removal = Get-WinGetPublicationRemoval -Publication $Publication -Identifier $Identifier -ReferenceIdentifier $ReferenceId -ReferenceManifest $PublishedManifest -UpdatedManifest $Updated -Revision $Base.Sha -Logger $Logger -TaskConfig $TaskCfg -ReferenceVersion $FreshRemovalVersion
              } else {
                $Removal = @{ Deletions = @(); Reason = $null; Inferred = $true; RemoveVersion = $null; LookupStatus = $null }
              }
            }
          } else {
            $Removal = @{ Deletions = @(); Reason = $null; Inferred = $true; RemoveVersion = $null; LookupStatus = [string]$FallbackDestVersions.Status }
          }
        }
      }
    }
  }

  $RequestedRemovals = [Collections.Generic.List[string]]::new()
  if ($Removal.RemoveVersion) { $RequestedRemovals.Add([string]$Removal.RemoveVersion) }
  $MaxRollbackRemovals = if (Test-WinGetPubKey $PubCfg 'MaxRollbackRemovalPullRequests') { [int]$PubCfg['MaxRollbackRemovalPullRequests'] } else { 2 }
  $PlanPublishedVersions = if ($DestCheckedVersions) { $EffectiveDestVersions } else { $PublishedVersions }
  $PackageIsMissingAtTarget = ($null -eq $PublishedManifest) -or ($DestCheckedVersions -and $PlanPublishedVersions.Count -eq 0)
  $TitlePublishedVersion = if ($DestCheckedVersions) {
    if ($PlanPublishedVersions.Count -gt 0) {
      [string]($PlanPublishedVersions | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1)
    } else { $null }
  } elseif ($PublishedManifest) {
    [string]$PublishedManifest.PackageVersion
  } else { $null }
  $SubmissionPlan = New-WinGetSubmissionPlan `
    -PackageIdentifier $Identifier `
    -TargetVersion $Version `
    -PublishedVersions $PlanPublishedVersions `
    -RemoveVersions ([string[]]$RequestedRemovals.ToArray()) `
    -MaxRollbackRemovalPullRequests $MaxRollbackRemovals `
    -PackageIsMissing:$PackageIsMissingAtTarget `
    -IsIdentifierChange:($ReferenceId -cne $Identifier) `
    -HistoricalUpdate:$IsHistorical

  $PrimaryAction = $SubmissionPlan.Actions[0]
  $StandaloneRemovalActions = @($SubmissionPlan.Actions | Where-Object { $_.Shape -ceq 'Remove' })

  # Resolve primary-action deletions: pending reference removal, AddAndRemove version removal, or stale locales on Update.
  $PrimaryDeletions = [Collections.Generic.List[string]]::new()
  $PrimaryRemovalReason = $Removal.Reason
  if ($Reference -and $Reference.RemovedPaths.Count) {
    if (!$Base) { $Base = $Destination.GetHead($BaseRef) }
    $RefPaths = [string[]]@($Destination.ReadVersionFiles($ReferenceId, $Reference.RemovedPackageVersion, $Base.Sha))
    $ExpectedRef = [Collections.Generic.HashSet[string]]::new([string[]]$Reference.RemovedPaths, [StringComparer]::Ordinal)
    if (!$ExpectedRef.SetEquals($RefPaths)) { throw 'The pending reference removal no longer matches the complete published version.' }
    if ($Removal.Deletions.Count) {
      $CurrentRemoval = [Collections.Generic.HashSet[string]]::new([string[]]$Removal.Deletions, [StringComparer]::Ordinal)
      if (!$CurrentRemoval.SetEquals($RefPaths)) { throw 'The publication policy and pending reference remove different versions; choose one removal before publishing.' }
    }
    foreach ($P in $RefPaths) { $PrimaryDeletions.Add($P) }
    $PrimaryRemovalReason = $PrimaryRemovalReason ?? 'Preserve the pending reference version removal'
  } elseif ($PrimaryAction.Shape -ceq 'AddAndRemove' -and -not [string]::IsNullOrWhiteSpace([string]$PrimaryAction.RemoveVersion)) {
    if ($Removal.RemoveVersion -ceq $PrimaryAction.RemoveVersion -and $Removal.Deletions.Count -gt 0) {
      foreach ($P in $Removal.Deletions) { $PrimaryDeletions.Add([string]$P) }
    } else {
      if (!$Base) { $Base = $Destination.GetHead($BaseRef) }
      $RemFiles = [string[]]@($Destination.ReadVersionFiles($Identifier, $PrimaryAction.RemoveVersion, $Base.Sha))
      if ($RemFiles.Count -lt 3) { throw "A complete manifest set for version '$Identifier/$($PrimaryAction.RemoveVersion)' was not returned." }
      foreach ($P in $RemFiles) { $PrimaryDeletions.Add($P) }
      $PrimaryRemovalReason = $PrimaryRemovalReason ?? "Rollback removal of higher version $($PrimaryAction.RemoveVersion)"
    }
  } elseif ($PrimaryAction.Shape -ceq 'Update' -and -not $Reference -and $null -ne $ExactPublishedManifest) {
    # Detect stale published locales on in-place update and schedule their removal in the Update PR.
    $NewLocaleSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($LocKey in $Content.Locale.Keys) {
      if (-not [string]::IsNullOrWhiteSpace([string]$LocKey)) { $null = $NewLocaleSet.Add([string]$LocKey) }
    }
    $StaleLocales = [Collections.Generic.List[string]]::new()
    $SeenLocale = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $AllPubLocales = [Collections.Generic.List[string]]::new()
    if ($ExactPublishedManifest.DefaultLocalization -is [Collections.IDictionary] -and $ExactPublishedManifest.DefaultLocalization['PackageLocale']) {
      $AllPubLocales.Add([string]$ExactPublishedManifest.DefaultLocalization['PackageLocale'])
    }
    foreach ($PubLoc in @($ExactPublishedManifest.Localizations)) {
      if ($PubLoc -is [Collections.IDictionary] -and $PubLoc['PackageLocale']) {
        $AllPubLocales.Add([string]$PubLoc['PackageLocale'])
      }
    }
    foreach ($Tag in $AllPubLocales) {
      if (-not $NewLocaleSet.Contains($Tag) -and $SeenLocale.Add($Tag)) { $StaleLocales.Add($Tag) }
    }
    if ($StaleLocales.Count -gt 0) {
      if (!$Base) { $Base = $Destination.GetHead($BaseRef) }
      $ExactPrefix = Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -PackageVersion $Version -RootPath $Writer.ManifestPath
      $ExistingVersionFiles = [Collections.Generic.HashSet[string]]::new([string[]]@($Destination.ReadVersionFiles($Identifier, $Version, $Base.Sha)), [StringComparer]::Ordinal)
      foreach ($StaleTag in $StaleLocales) {
        $StalePath = "$ExactPrefix/$Identifier.locale.$StaleTag.yaml"
        if ($ExistingVersionFiles.Contains($StalePath)) { $PrimaryDeletions.Add($StalePath) }
      }
      if ($IsHistorical -and $PrimaryDeletions.Count -gt 0) {
        throw "HistoricalUpdate cannot delete existing locale file(s): $($PrimaryDeletions -join ', ')."
      }
    }
  }

  $Receipt.Deletions = @($PrimaryDeletions.ToArray() | Select-Object -Unique)
  $Receipt.RemovalReason = $PrimaryRemovalReason
  $Receipt.PlanHash = Get-WinGetPublicationPlanHash -ContentHash $ContentHash -Deletions $Receipt.Deletions
  $Receipt.ActionShape = $PrimaryAction.Shape
  if ($StandaloneRemovalActions.Count -gt 0) {
    $Receipt.PlannedStandaloneRemovals = [string[]]@($StandaloneRemovalActions | ForEach-Object { [string]$_.RemoveVersion })
  }

  $CloseCandidates = [Collections.Generic.List[object]]::new()
  $MatchedSelfPr = $null
  $ShouldCloseOld = !('CloseOldPullRequests' -in $Publication.Config.Keys) -or $Publication.Config.CloseOldPullRequests
  $PlannedDelSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Receipt.Deletions), [StringComparer]::Ordinal)

  # When a rename plan deletes files under $ReferenceId, also check open PRs touching $ReferenceId!
  $RefExtraSelfPrs = [Collections.Generic.List[object]]::new()
  if ($Publication.Config.Mode -ceq 'PullRequest' -and $ReferenceId -cne $Identifier -and $PlannedDelSet.Count -gt 0) {
    $RefOpen = Get-WinGetPublicationOpenPullRequests -Publication $Publication -Identifier $ReferenceId -Logger $Logger -FailOnSearchError:$IsRecovery
    $RefSeen = [Collections.Generic.HashSet[int]]::new()
    foreach ($P in @($Open.BlockingPullRequests) + @($Open.SelfPullRequests)) { $null = $RefSeen.Add([int]$P.number) }
    $RefDelBlockers = [Collections.Generic.List[int]]::new()
    foreach ($RefPull in @($RefOpen.BlockingPullRequests)) {
      if (-not $RefSeen.Add([int]$RefPull.number)) { continue }
      $TouchesDel = @($RefPull.Files | Where-Object {
          $Fn = [string](Get-WinGetPubField $_ 'filename')
          $Pn = [string](Get-WinGetPubField $_ 'previous_filename')
          (-not [string]::IsNullOrWhiteSpace($Fn) -and $PlannedDelSet.Contains($Fn)) -or
          (-not [string]::IsNullOrWhiteSpace($Pn) -and $PlannedDelSet.Contains($Pn))
        }).Count -gt 0
      if ($TouchesDel) { $RefDelBlockers.Add([int]$RefPull.number) }
    }
    if ($RefDelBlockers.Count -gt 0) {
      if ($BypassBlockingPrs) {
        $null = & $Logger "Ignoring blocking pull request(s) #$($RefDelBlockers -join ', #') touching '$ReferenceId' deletions as configured." 'Warning'
      } else {
        $Receipt.Status = 'BlockedByPullRequest'
        $Receipt.BlockingPullRequests = @($RefDelBlockers.ToArray())
        if ($IsRecovery) {
          throw "Recovery for '$Identifier/$Version' is blocked by open pull request(s) touching '$ReferenceId' deletions: #$($RefDelBlockers -join ', #')."
        }
        return $Receipt
      }
    }
    foreach ($RefSelf in @($RefOpen.SelfPullRequests)) {
      if ($RefSeen.Add([int]$RefSelf.number)) { $RefExtraSelfPrs.Add($RefSelf) }
    }
  }

  if ($ShouldCloseOld -or $IsRecovery) {
    $PackagePrefix = (Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -RootPath $Target.ManifestPath) + '/'
    $PackageFile = '\A' + [regex]::Escape($PackagePrefix) + '[^/]+/' + [regex]::Escape($Identifier) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z'
    $VersionPrefix = "$PackagePrefix$Version/"
    $AllSelfPrs = @($Open.SelfPullRequests) + @($RefExtraSelfPrs.ToArray())
    foreach ($Pull in $AllSelfPrs) {
      try {
        $MatchesConfiguredWriter = ($null -ne $Pull.head -and $null -ne $Pull.head.repo -and [string]$Pull.head.repo.id -ceq [string]$Writer.RepositoryId)
        $IsWriterBranchReference = (
          $null -ne $Reference -and
          $null -ne $Reference.PullRequest -and
          [string](Get-WinGetPubField $Reference 'SourceKind') -ceq 'WriterBranch' -and
          [int]$Pull.number -eq [int]$Reference.PullRequest.number
        )
        $IsEqualSelfPr = $false
        $WriterHeadDivergedFromPrView = $false
        $LiveSelfHead = $null
        if ($MatchesConfiguredWriter -and -not $IsWriterBranchReference -and
          $null -ne $Publication.Writer -and $Publication.Writer.PSObject.Methods['GetHead']) {
          $LiveSelfHead = Resolve-WinGetOwnedOpenPullRequestHead -Publication $Publication -Pull $Pull -Branch ([string]$Pull.head.ref) -PrNumber ([int]$Pull.number)
          if (-not [string]::Equals([string]$LiveSelfHead.HeadSha, [string]$LiveSelfHead.PullHeadSha, [StringComparison]::Ordinal)) {
            $WriterHeadDivergedFromPrView = $true
          }
        }
        if ($WriterHeadDivergedFromPrView) {
          if ($IsRecovery) {
            throw "Open self pull request #$($Pull.number) view head '$($Pull.head.sha)' lags behind live writer branch '$($Pull.head.ref)' head '$($LiveSelfHead.HeadSha)'; cannot verify conflicts during recovery."
          }
          $null = & $Logger "Skipping PR #$($Pull.number) for equality and automatic closure because its PR view head '$($Pull.head.sha)' lags behind live writer branch '$($Pull.head.ref)' head '$($LiveSelfHead.HeadSha)'." 'Warning'
          continue
        }
        if (-not $MatchedSelfPr -and $MatchesConfiguredWriter) {
          if ($IsWriterBranchReference) {
            # Compare against already-validated pinned writer branch content & deletions, and verify live writer branch head!
            $LiveRefHead = Resolve-WinGetOwnedOpenPullRequestHead -Publication $Publication -Pull $Pull -Branch ([string]$Pull.head.ref) -PrNumber ([int]$Pull.number)
            if ([string]::Equals([string]$LiveRefHead.HeadSha, [string]$Reference.HeadSha, [StringComparison]::Ordinal) -and
              [string]::Equals([string]$Reference.PackageVersion, $Version, [StringComparison]::Ordinal)) {
              $RefContentHash = Get-WinGetPublicationContentHash -Content $Reference.Content
              $RefRemSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Reference.RemovedPaths | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }), [StringComparer]::Ordinal)
              $ExpectedDelSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Receipt.Deletions | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }), [StringComparer]::Ordinal)
              if ([string]::Equals($RefContentHash, $ContentHash, [StringComparison]::Ordinal) -and $RefRemSet.SetEquals($ExpectedDelSet)) {
                $IsEqualSelfPr = $true
              }
            }
          } else {
            $IsEqualSelfPr = [bool](Test-WinGetPublicationPullRequestEquality -Publication $Publication -PullRequest $Pull -Identifier $Identifier -Version $Version -Content $Content -Deletions $Receipt.Deletions)
          }
        }
        if ($IsEqualSelfPr) {
          $MatchedSelfPr = $Pull
          if (-not $IsRecovery) { break }
          continue
        }
        $TouchesCandidate = Test-WinGetPullRequestOverlapsPaths -PullRequest $Pull -VersionPrefix $VersionPrefix -DeletionSet $PlannedDelSet
        if ($IsRecovery) {
          if ($TouchesCandidate) {
            throw "Conflicting open self pull request #$($Pull.number) exists for '$Identifier/$Version' during recovery."
          }
          continue
        }
        if (-not $ShouldCloseOld) { continue }
        if ($Reference -and $Reference.PullRequest -and [int]$Pull.number -eq [int]$Reference.PullRequest.number) { continue }
        $PullTitle = [string](Get-WinGetPubField $Pull 'title')
        $PullBody = [string](Get-WinGetPubField $Pull 'body')
        $PullHeadRef = if ($null -ne $Pull.head) { [string](Get-WinGetPubField $Pull.head 'ref') } else { '' }
        $IsDeferredMetadataPr = (
          $PullTitle -clike '* (deferred metadata)' -or
          $PullBody -clike '*<!-- dumplings:ice-metadata -->*' -or
          ($MatchesConfiguredWriter -and $PullHeadRef.StartsWith('dumplings-ice/', [StringComparison]::Ordinal) -and $PullTitle -clike 'Fill release metadata for *')
        )
        if ($IsDeferredMetadataPr) { continue }
        $OtherFiles = @($Pull.Files | Where-Object {
            $Fn = [string](Get-WinGetPubField $_ 'filename')
            $Pn = [string](Get-WinGetPubField $_ 'previous_filename')
            $Fn -cnotmatch $PackageFile -or (-not [string]::IsNullOrWhiteSpace($Pn) -and $Pn -cnotmatch $PackageFile)
          })
        $SameVersion = @($Pull.Files | Where-Object { $_.filename.StartsWith($VersionPrefix, [StringComparison]::Ordinal) }).Count -gt 0
        $Newer = @($Pull.Files | Where-Object {
            if ($_.filename -cmatch $PackageFile) {
              $Leaf = $_.filename.Substring($PackagePrefix.Length).Split('/')[0]
              [WinGetVersion]$Leaf -gt [WinGetVersion]$Version
            }
          }).Count -gt 0
        if (!$OtherFiles.Count -and !$Newer -and ($SameVersion -or $PrimaryRemovalReason)) { $CloseCandidates.Add($Pull) }
      } catch {
        if ($IsRecovery) { throw }
        $null = & $Logger "Failed to compare candidate changes with PR #$($Pull.number): $_. Submission will continue and that PR will remain open." 'Warning'
      }
    }
  }

  $PendingAction = if ($PublishedManifest) { $EffectiveExistingAction } else {
    if ($Publication.Config['PendingPackage'] -and $Publication.Config.PendingPackage['Action']) { $Publication.Config.PendingPackage.Action } else { 'UpdatePullRequest' }
  }
  $OverrideCommitType = if ($Preference -is [Collections.IDictionary] -and (Test-WinGetPubKey $Preference 'NewCommitType')) { [string]$Preference['NewCommitType'] } else { $null }
  $HasRealVersion = (Test-WinGetPubKey $TaskState 'RealVersion') -and -not [string]::IsNullOrWhiteSpace([string]$TaskState['RealVersion'])
  $PrimaryTitle = Get-WinGetPublicationTitle `
    -Identifier $Identifier `
    -Version $Version `
    -ReferenceIdentifier $ReferenceId `
    -PublishedVersions $PlanPublishedVersions `
    -PublishedPackageVersion $TitlePublishedVersion `
    -PackageIsMissing:$PackageIsMissingAtTarget `
    -SourceVersion ([string](Get-WinGetPubField $TaskState 'Version')) `
    -HasRealVersion:$HasRealVersion `
    -OverrideCommitType $OverrideCommitType `
    -ActionShape ([string]$PrimaryAction.Shape)

  $MatchedSelfPrNum = 0
  if ($null -ne $MatchedSelfPr) {
    $MatchedSelfPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $MatchedSelfPr 'number')
    if ($MatchedSelfPrNum -le 0) {
      throw "Matched self pull request for '$Identifier/$Version' returned an invalid pull request number."
    }
  }

  $NeedsInPlaceTitleReconcile = (
    $null -ne $MatchedSelfPr -and
    $null -ne $Reference -and
    $null -ne $Reference.PullRequest -and
    $PendingAction -ceq 'UpdatePullRequest' -and
    $StandaloneRemovalActions.Count -eq 0 -and
    $MatchedSelfPrNum -eq (ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Reference.PullRequest 'number')) -and
    [string](Get-WinGetPubField $MatchedSelfPr 'title') -cne $PrimaryTitle
  )

  if ($MatchedSelfPr -and $StandaloneRemovalActions.Count -eq 0 -and -not $NeedsInPlaceTitleReconcile) {
    $MatchedCommit = if ($null -ne $Reference -and [string](Get-WinGetPubField $Reference 'SourceKind') -ceq 'WriterBranch' -and
      $null -ne $Reference.PullRequest -and $MatchedSelfPrNum -eq [int]$Reference.PullRequest.number) {
      [string]$Reference.HeadSha
    } else {
      [string]$MatchedSelfPr.head.sha
    }
    $Receipt.Status = 'ExistingPullRequest'
    $Receipt.PullRequestNumber = $MatchedSelfPrNum
    $Receipt.PullRequestUrl = $MatchedSelfPr.html_url
    $MatchedSelfTitle = [string](Get-WinGetPubField $MatchedSelfPr 'title')
    if (-not [string]::IsNullOrWhiteSpace($MatchedSelfTitle)) { $Receipt.PullRequestTitle = $MatchedSelfTitle.Trim() }
    $Receipt.Branch = $MatchedSelfPr.head.ref
    $Receipt.Commit = $MatchedCommit
    $Receipt.BaseCommit = $MatchedSelfPr.base.sha
    return $Receipt
  }

  if ($OutputPath) {
    $null = Add-WinGetLocalManifests -PackageIdentifier $Identifier -Manifest $Content -Path $OutputPath
    $Receipt.OutputPath = [IO.Path]::GetFullPath($OutputPath)
  }
  if ($Dry) { return $Receipt }

  $Prior = Get-WinGetPublicationReceipt -Task $Task -Receipt $Receipt

  $ClaimResult = Request-WinGetPublicationClaim -Publication $Publication -Task $Task -Target $Target -Identifier $Identifier -BaseRef $BaseRef
  if (-not [bool]$ClaimResult['Acquired']) {
    $Owner = [string]$ClaimResult['Owner']
    $Receipt.Status = 'ClaimedByAnotherTask'
    $null = & $Logger "Skipping '$Identifier' for '$($Publication.Id)'; task '$Owner' owns the destination claim." 'Warning'
    return $Receipt
  }

  if (!$Base) { $Base = $Destination.GetHead($BaseRef) }
  if ($Base.Sha -notmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { throw 'The publication base did not return a valid commit.' }

  $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -PackageVersion $Version -RootPath $Writer.ManifestPath
  $Additions = [ordered]@{}
  $Additions["$Prefix/$Identifier.yaml"] = $Content.Version
  if ($Content.Installer) { $Additions["$Prefix/$Identifier.installer.yaml"] = $Content.Installer }
  foreach ($Locale in $Content.Locale.Keys) { $Additions["$Prefix/$Identifier.locale.$Locale.yaml"] = $Content.Locale[$Locale] }

  $TargetBinding = Get-WinGetPublicationBinding -Publication $Publication

  # Path 1: In-place PR update (single-action) — persist Prepared BEFORE Writer.Commit (or AwaitingTitle for title-only reconcile)!
  if ($Reference -and $PendingAction -ceq 'UpdatePullRequest' -and $StandaloneRemovalActions.Count -eq 0) {
    $ExpectedRefPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Reference.PullRequest 'number')
    if ($ExpectedRefPrNum -le 0) { throw 'The captured pending PR reference is missing a valid PR number.' }
    $Pull = $Publication.PullRequest.GetPullRequest($ExpectedRefPrNum)
    $LiveFreshPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Pull 'number')
    $ExpectedRefHeadRef = [string](Get-WinGetPubField (Get-WinGetPubField $Reference.PullRequest 'head') 'ref')
    $RefUsesWriterBranch = [string]::Equals([string](Get-WinGetPubField $Reference 'SourceKind'), 'WriterBranch', [StringComparison]::Ordinal)
    $FreshCoordsMatch = (
      $LiveFreshPrNum -eq $ExpectedRefPrNum -and
      [string]::Equals([string]$Pull.state, 'open', [StringComparison]::Ordinal) -and
      (-not [string]::IsNullOrWhiteSpace($ExpectedRefHeadRef) ? [string]::Equals([string]$Pull.head.ref, $ExpectedRefHeadRef, [StringComparison]::Ordinal) : $true) -and
      [long]$Pull.head.repo.id -eq [long]$Writer.RepositoryId -and
      [string]::Equals([string]$Pull.base.ref, $BaseRef, [StringComparison]::Ordinal) -and
      [long]$Pull.base.repo.id -eq [long]$Target.RepositoryId
    )
    if ($RefUsesWriterBranch) {
      if (-not $FreshCoordsMatch) { throw 'The pending PR no longer matches the captured head and configured writer.' }
      $LiveOpenHead = Resolve-WinGetOwnedOpenPullRequestHead -Publication $Publication -Pull $Pull -Branch ([string]$Pull.head.ref) -PrNumber ([int]$Pull.number)
      if (-not [string]::Equals([string]$LiveOpenHead.HeadSha, [string]$Reference.HeadSha, [StringComparison]::Ordinal)) {
        throw "Writer branch '$($Pull.head.ref)' head '$($LiveOpenHead.HeadSha)' changed from captured head '$($Reference.HeadSha)'; retry from the current branch head."
      }
    } else {
      if (-not $FreshCoordsMatch -or
        -not [string]::Equals([string]$Pull.head.sha, [string]$Reference.HeadSha, [StringComparison]::Ordinal) -or
        -not [string]::Equals([string]$Pull.base.sha, [string]$Reference.PullRequest.base.sha, [StringComparison]::Ordinal) -or
        [int]$Pull.changed_files -ne [int]$Reference.PullRequest.changed_files) { throw 'The pending PR no longer matches the captured head and configured writer.' }
      $LiveOpenHead = Resolve-WinGetOwnedOpenPullRequestHead -Publication $Publication -Pull $Pull -Branch ([string]$Pull.head.ref) -PrNumber ([int]$Pull.number)
      if (-not [string]::Equals([string]$LiveOpenHead.HeadSha, [string]$Reference.HeadSha, [StringComparison]::Ordinal)) {
        throw "Writer branch '$($Pull.head.ref)' head '$($LiveOpenHead.HeadSha)' changed from captured head '$($Reference.HeadSha)'; retry from the current branch head."
      }
    }
    if ($Pull.head.ref -ceq $Pull.head.repo.default_branch -or $Pull.head.ref -ceq $BaseRef -or $Pull.head.ref -ceq $Publication.Config['ForkBaseRef'] -or $Pull.head.ref -ceq $Writer['Ref']) { throw 'An in-place pending update cannot write a default or configured base branch.' }
    if ($Identifier -cne $Reference.Manifest.PackageIdentifier) { throw 'In-place pending PR updates cannot change package identity.' }
    $LiveRefPolicy = if ($PublishedManifest) { 'ExistingPackage' } else { 'PendingPackage' }
    $AuthorizedAuthor = Assert-WinGetInPlacePullRequestAuthorized -Publication $Publication -Owner $Task -Pull $Pull -PrNumber ([int]$Pull.number) -HasReferencePolicy:$true -ReferencePolicyValue $LiveRefPolicy
    $InPlaceDeletions = @($Receipt.Deletions) + @($Reference.Paths | Where-Object { $_ -cnotin $Additions.Keys })
    $InPlaceDeletions = [string[]]@($InPlaceDeletions | Select-Object -Unique)
    $ExpectedTitle = $PrimaryTitle
    $NeedsTitleUpdate = ([string](Get-WinGetPubField $Pull 'title')) -cne $ExpectedTitle
    $InPlaceChanges = @{ Message = $ExpectedTitle; Additions = $Additions; Deletions = $InPlaceDeletions; BaseSha = $Reference.HeadSha }

    $TitleToken = $null
    try {
      # Verify any configured PR author title credential before persisting Prepared or pushing a commit.
      if ($NeedsTitleUpdate) {
        $TitleToken = Resolve-WinGetPullRequestTitleCredential -Publication $Publication -Pull $Pull
      }

      $PlanKey = Get-WinGetPublicationPendingPlanKey -TargetBinding $TargetBinding -PackageIdentifier $Identifier -PackageVersion $Version -SnapshotId $Receipt.SnapshotId -PlanHash $Receipt.PlanHash
      $InPlaceActionRec = [ordered]@{
        ActionIndex       = 0
        Kind              = 'InPlaceUpdate'
        ReferencePolicy   = if ($PublishedManifest) { 'ExistingPackage' } else { 'PendingPackage' }
        Shape             = $PrimaryAction.Shape
        TargetVersion     = $Version
        PullRequestNumber = [int]$Pull.number
        PullRequestUrl    = [string]$Pull.html_url
        Branch            = [string]$Pull.head.ref
        OriginalHeadSha   = [string]$Reference.HeadSha
        BaseSha           = [string]$Reference.HeadSha
        ExpectedTitle     = $ExpectedTitle
        Message           = $ExpectedTitle
        Deletions         = $InPlaceDeletions
        PlanHash          = $Receipt.PlanHash
        ContentHash       = $ContentHash
        Status            = if ($NeedsInPlaceTitleReconcile) { 'AwaitingTitle' } else { 'Prepared' }
        Commit            = if ($NeedsInPlaceTitleReconcile) { [string]$Reference.HeadSha } else { $null }
      }
      if (-not $NeedsInPlaceTitleReconcile) {
        $InPlaceActionRec['AdditionsBase64'] = ConvertTo-PublicationAdditionsBase64 -Additions $Additions
      }
      $PendingPlan = [ordered]@{
        PlanKey           = $PlanKey
        SnapshotId        = $Receipt.SnapshotId
        PackageIdentifier = $Identifier
        PackageVersion    = $Version
        SourceVersion     = $Task.CurrentState.Version
        TargetBinding     = $TargetBinding
        Actions           = @($InPlaceActionRec)
      }
      $Receipt.Branch = $Pull.head.ref
      $Receipt.BaseCommit = $Reference.HeadSha
      $Receipt.PullRequestNumber = $Pull.number
      $Receipt.PullRequestUrl = $Pull.html_url
      if ($NeedsInPlaceTitleReconcile) {
        $Receipt.Commit = $Reference.HeadSha
        if ($NeedsTitleUpdate) {
          $Receipt.Status = 'AwaitingTitle'
          Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -PlanKey $PlanKey -PendingPlan $PendingPlan
        }
      } else {
        $Receipt.Status = 'Prepared'
        # Persist Prepared BEFORE calling Writer.Commit so a lost commit response is fully recoverable on the next unchanged poll!
        Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -PlanKey $PlanKey -PendingPlan $PendingPlan

        $Receipt.Commit = $Publication.Writer.Commit($Pull.head.ref, $Reference.HeadSha, $InPlaceChanges)
        $InPlaceActionRec['Commit'] = $Receipt.Commit
        $null = $InPlaceActionRec.Remove('AdditionsBase64')
        $null = $InPlaceActionRec.Remove('Additions')
        if ($NeedsTitleUpdate) {
          $Receipt.Status = 'AwaitingTitle'
          $InPlaceActionRec['Status'] = 'AwaitingTitle'
          Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -PlanKey $PlanKey -PendingPlan $PendingPlan
        }
      }

      $UpdatedPull = $null
      if ($NeedsTitleUpdate) {
        $PriorErrCount = if ($null -ne $global:Error) { $global:Error.Count } else { 0 }
        $PriorErrTop = if ($PriorErrCount -gt 0) { $global:Error[0] } else { $null }
        try {
          $UpdatedPull = Invoke-WinGetPullRequestTitleUpdate -Publication $Publication -Number ([int]$Pull.number) -Title $ExpectedTitle -ExpectedAuthor $AuthorizedAuthor -Token $TitleToken
        } catch {
          $SafeErr = Format-WinGetSanitizedCredentialError -ErrorRecord $_ -Token $TitleToken
          throw "Manifest commit '$($Receipt.Commit)' reached PR #$($Pull.number), but its title could not be updated: $SafeErr. Retry the title through the selected pending-PR policy."
        } finally {
          Remove-WinGetErrorHistorySince -PriorTopError $PriorErrTop -PriorErrorCount $PriorErrCount
        }
      } elseif ($NeedsInPlaceTitleReconcile) {
        $UpdatedPull = $Pull
      }
      $LiveVerification = Assert-WinGetInPlacePostUpdateLiveHead `
        -Publication $Publication -UpdatedPull $UpdatedPull -PrNumber ([int]$Pull.number) `
        -ExpectedHeadSha ([string]$Receipt.Commit) -ExpectedBranch ([string]$Pull.head.ref) `
        -ExpectedHeadRepoId ([long]$Writer.RepositoryId) -ExpectedBaseRepoId ([long]$Target.RepositoryId) -ExpectedBaseRef $BaseRef `
        -ExpectedTitle $ExpectedTitle -Identifier $Identifier -Version $Version `
        -PreviousHeadSha $(if (-not $NeedsInPlaceTitleReconcile) { [string]$Reference.HeadSha })
      $Receipt.Status = if ($LiveVerification.IsMerged) { 'AlreadyPublished' } else { 'UpdatedPullRequest' }
      $SettledInPlaceTitle = if (-not [string]::IsNullOrWhiteSpace([string]$LiveVerification.LiveTitle)) { ([string]$LiveVerification.LiveTitle).Trim() } elseif (-not [string]::IsNullOrWhiteSpace($ExpectedTitle)) { $ExpectedTitle.Trim() } else { '' }
      if (-not [string]::IsNullOrWhiteSpace($SettledInPlaceTitle)) { $Receipt.PullRequestTitle = $SettledInPlaceTitle }
      $VerifiedHeadForPrune = if ($LiveVerification.IsMerged) { $null } else { [string]$LiveVerification.LiveHeadSha }
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -PlanKey $PlanKey -RemovePendingPlan -VerifiedLiveHeadSha $VerifiedHeadForPrune
      return $Receipt
    } finally {
      if ($null -ne $TitleToken) { $TitleToken.Dispose() }
    }
  }

  # Path 2: Single-action or multi-action branch-to-PR / commit plan — persist Prepared with full Additions BEFORE first remote mutation!
  $Recoverable = $Prior -and $Prior.Status -cin 'Prepared', 'AwaitingPullRequest', 'Submitted', 'AlreadyPublished'
  $SourceBase = if ($MatchedSelfPr) { [string]$MatchedSelfPr.base.sha }
  elseif ($Recoverable -and $Prior['BaseCommit']) { $Prior.BaseCommit }
  else { $Base.Sha }
  $PrimaryBranch = if ($MatchedSelfPr) {
    [string]$MatchedSelfPr.head.ref
  } elseif ($Publication.Config.Mode -ceq 'Commit') {
    $BaseRef
  } elseif ($Recoverable) {
    $PriorBranch = [string](Get-WinGetPubField $Prior 'Branch')
    if (Test-WinGetPublicationBranchNameValid -Branch $PriorBranch) {
      $PriorBranch
    } elseif ([string]::Equals([string]$Prior.Status, 'Prepared', [StringComparison]::Ordinal) -and
      [string]::IsNullOrWhiteSpace([string](Get-WinGetPubField $Prior 'Commit')) -and
      (Test-WinGetPublicationUnsetPullRequestNumber -Value (Get-WinGetPubField $Prior 'PullRequestNumber'))) {
      New-WinGetPublicationBranchName -Identifier $Identifier -Version $Version -PlanHash $Receipt.PlanHash
    } else {
      throw "Prior publication receipt for '$Identifier/$Version' has missing or invalid Git branch name '$(Format-WinGetDiagnosticToken -Value $PriorBranch -MaxLength 128)' with status '$($Prior.Status)'."
    }
  } else {
    New-WinGetPublicationBranchName -Identifier $Identifier -Version $Version -PlanHash $Receipt.PlanHash
  }

  $PlanActions = [Collections.Generic.List[object]]::new()
  # Compose PR body only for newly prepared PR actions (never for Commit mode or an already-matched self PR).
  $PrimaryBody = if ($Publication.Config.Mode -ceq 'PullRequest' -and -not $MatchedSelfPr) {
    Get-WinGetPublicationPullRequestBody -Publication $Publication -Writer $Writer -Reference $Reference -Task $Task -Receipt $Receipt -Manifest $Updated -Kind 'Primary' -ActionShape ([string]$PrimaryAction.Shape) -Identifier $Identifier -Version $Version -SourceVersion ([string](Get-WinGetPubField $TaskState 'Version')) -Title $PrimaryTitle -Logger $Logger
  } else { $null }
  $PrimaryActionRec = [ordered]@{
    ActionIndex   = 0
    Kind          = 'BranchAction'
    Shape         = $PrimaryAction.Shape
    TargetVersion = $Version
    RemoveVersion = $PrimaryAction.RemoveVersion
    Branch        = $PrimaryBranch
    BaseSha       = $SourceBase
    Message       = $PrimaryTitle
    AdditionsBase64 = if ($MatchedSelfPr) { $null } else { ConvertTo-PublicationAdditionsBase64 -Additions $Additions }
    Deletions     = $Receipt.Deletions
    ContentHash   = $ContentHash
    PlanHash      = $Receipt.PlanHash
    Status        = if ($MatchedSelfPr) { 'ExistingPullRequest' } else { 'Prepared' }
    Commit        = if ($MatchedSelfPr) { [string]$MatchedSelfPr.head.sha } elseif ($Recoverable -and $Prior['Commit']) { [string]$Prior.Commit } else { $null }
    PullRequestNumber = if ($MatchedSelfPr) { $MatchedSelfPrNum } else { $null }
    PullRequestUrl    = if ($MatchedSelfPr) { [string]$MatchedSelfPr.html_url } else { $null }
  }
  if ($null -ne $PrimaryBody) { $PrimaryActionRec['BodyBase64'] = ConvertTo-WinGetPublicationBodyBase64 -Body $PrimaryBody }
  if ($MatchedSelfPr) { $null = $PrimaryActionRec.Remove('AdditionsBase64') }
  $PlanActions.Add($PrimaryActionRec)

  $ActionIdx = 1
  foreach ($RemAction in $StandaloneRemovalActions) {
    $RemVer = [string]$RemAction.RemoveVersion
    $RemFiles = [string[]]@($Destination.ReadVersionFiles($Identifier, $RemVer, $Base.Sha))
    if ($RemFiles.Count -lt 3) { throw "A complete manifest set for rollback removal '$Identifier/$RemVer' was not returned." }
    $RemPlanHash = Get-WinGetPublicationPlanHash -ContentHash '' -Deletions $RemFiles
    $RemBranch = if ($Publication.Config.Mode -ceq 'Commit') { $BaseRef } else { New-WinGetPublicationBranchName -Identifier $Identifier -Version $RemVer -PlanHash $RemPlanHash -Remove }
    $RemTitle = "Remove version: $Identifier version $RemVer"
    $RemActionRec = [ordered]@{
        ActionIndex   = $ActionIdx
        Kind          = 'BranchAction'
        Shape         = 'Remove'
        TargetVersion = $null
        RemoveVersion = $RemVer
        Branch        = $RemBranch
        BaseSha       = $Base.Sha
        Message       = $RemTitle
        Additions     = [ordered]@{}
        Deletions     = $RemFiles
        ContentHash   = ''
        PlanHash      = $RemPlanHash
        Status        = 'Prepared'
        Commit        = $null
      }
    if ($Publication.Config.Mode -ceq 'PullRequest') {
      $RemBody = Get-WinGetPublicationPullRequestBody -Publication $Publication -Writer $Writer -Task $Task -Kind 'Removal' -ActionShape 'Remove' -Identifier $Identifier -Version $RemVer -SourceVersion ([string](Get-WinGetPubField $TaskState 'Version')) -Title $RemTitle -Logger $Logger
      $RemActionRec['BodyBase64'] = ConvertTo-WinGetPublicationBodyBase64 -Body $RemBody
    }
    $PlanActions.Add($RemActionRec)
    $ActionIdx++
  }

  $PlanKey = Get-WinGetPublicationPendingPlanKey -TargetBinding $TargetBinding -PackageIdentifier $Identifier -PackageVersion $Version -SnapshotId $Receipt.SnapshotId -PlanHash $Receipt.PlanHash
  $PendingPlan = [ordered]@{
    PlanKey             = $PlanKey
    SnapshotId          = $Receipt.SnapshotId
    ReferenceIdentifier = $ReferenceId
    PackageIdentifier   = $Identifier
    PackageVersion      = $Version
    SourceVersion       = $Task.CurrentState.Version
    TargetBinding       = $TargetBinding
    Actions             = @($PlanActions.ToArray())
  }
  if ($SubmissionPlan.IsRollback) {
    $PendingPlan['IsRollback'] = $true
    if (-not [string]::IsNullOrWhiteSpace([string]$SubmissionPlan.LatestPublishedVersion)) {
      $PendingPlan['LatestPublishedVersion'] = [string]$SubmissionPlan.LatestPublishedVersion
    }
    if ($null -ne $SubmissionPlan.HigherPublishedVersions -and $SubmissionPlan.HigherPublishedVersions.Count -gt 0) {
      $PendingPlan['HigherPublishedVersions'] = [string[]]@($SubmissionPlan.HigherPublishedVersions)
    }
  }
  if ($null -ne $Reference -and $null -ne $Reference.PullRequest) {
    $RefPersistNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Reference.PullRequest 'number')
    if ($RefPersistNum -le 0) {
      throw "Reference pull request for '$Identifier/$Version' has invalid pull request number '$(Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Reference.PullRequest 'number') -MaxLength 32)'."
    }
    $RefPersistEntry = [ordered]@{
      Number  = $RefPersistNum
      HeadSha = [string]$Reference.HeadSha
    }
    if ([string]::Equals([string](Get-WinGetPubField $Reference 'SourceKind'), 'WriterBranch', [StringComparison]::Ordinal)) {
      $RefPersistEntry['SourceKind'] = 'WriterBranch'
      $RefPersistEntry['HeadBranch'] = [string](Get-WinGetPubField (Get-WinGetPubField $Reference.PullRequest 'head') 'ref')
      $RefPersistEntry['HeadRepositoryId'] = [long]$Writer.RepositoryId
    }
    $PendingPlan['ReferencePullRequest'] = $RefPersistEntry
  }

  $Receipt.Branch = $PrimaryBranch
  $Receipt.BaseCommit = $SourceBase
  $Receipt.Status = if ($MatchedSelfPr) { 'ExistingPullRequest' } else { 'Prepared' }
  if ($MatchedSelfPr) {
    $Receipt.PullRequestNumber = $MatchedSelfPrNum
    $Receipt.PullRequestUrl = $MatchedSelfPr.html_url
    $MatchedSelfTitle = [string](Get-WinGetPubField $MatchedSelfPr 'title')
    if (-not [string]::IsNullOrWhiteSpace($MatchedSelfTitle)) { $Receipt.PullRequestTitle = $MatchedSelfTitle.Trim() }
    $Receipt.Commit = $MatchedSelfPr.head.sha
  }
  # Persist Prepared plan with full Additions BEFORE the first remote mutation!
  Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -PlanKey $PlanKey -PendingPlan $PendingPlan

  if (-not $MatchedSelfPr) {
    $Receipt = Invoke-WinGetBranchPlanAction `
      -Publication $Publication -Task $Task -Writer $Writer -Target $Target -BaseRef $BaseRef `
      -ActionRecord $PrimaryActionRec -Receipt $Receipt -PlanKey $PlanKey -PendingPlan $PendingPlan `
      -CloseCandidates $CloseCandidates.ToArray() -Logger $Logger -PersistReceipt
  }

  # Execute any standalone rollback removal actions sequentially, chaining Commit-mode BaseSha!
  $RemovalReceipts = [Collections.Generic.List[object]]::new()
  $LastCommittedSha = if ($Publication.Config.Mode -ceq 'Commit' -and -not [string]::IsNullOrWhiteSpace([string]$Receipt.Commit)) { [string]$Receipt.Commit } else { $null }
  for ($i = 1; $i -lt $PendingPlan.Actions.Count; $i++) {
    $RemAct = $PendingPlan.Actions[$i]
    if ($Publication.Config.Mode -ceq 'Commit' -and -not [string]::IsNullOrWhiteSpace($LastCommittedSha) -and -not [string]::Equals([string]$RemAct['BaseSha'], $LastCommittedSha, [StringComparison]::Ordinal)) {
      $RemAct['BaseSha'] = $LastCommittedSha
      Save-WinGetPendingPublicationPlan -Task $Task -PlanKey $PlanKey -Plan $PendingPlan
    }
    $RemReceipt = [ordered]@{
      TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = [string]$RemAct.RemoveVersion
      Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = ''
      Baseline = $Baseline.Provenance; Status = 'Prepared'; Content = $null
      Deletions = [string[]]@($RemAct.Deletions); PlanHash = [string]$RemAct.PlanHash; ActionShape = 'Remove'
      SourceVersion = $Task.CurrentState.Version; SnapshotId = $Receipt.SnapshotId
    }
    $SettledRem = Invoke-WinGetBranchPlanAction `
      -Publication $Publication -Task $Task -Writer $Writer -Target $Target -BaseRef $BaseRef `
      -ActionRecord $RemAct -Receipt $RemReceipt -PlanKey $PlanKey -PendingPlan $PendingPlan `
      -Logger $Logger -PersistReceipt
    if ($Publication.Config.Mode -ceq 'Commit' -and -not [string]::IsNullOrWhiteSpace([string]$SettledRem.Commit)) {
      $LastCommittedSha = [string]$SettledRem.Commit
    }
    $RemovalReceipts.Add($SettledRem)
  }
  if ($RemovalReceipts.Count -gt 0) {
    $Receipt.RemovalReceipts = $RemovalReceipts.ToArray()
  }

  # Clear pending plan once every action has settled (after rollback PR cross-linking if applicable).
  $AllSettled = @($PendingPlan.Actions | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0
  if ($AllSettled) {
    $CrossLinkFinished = $true
    if (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $PendingPlan) {
      $CrossLinkFinished = [bool](Update-WinGetRollbackPullRequestCrossLink -Publication $Publication -PendingPlan $PendingPlan -Logger $Logger)
    }
    if ($CrossLinkFinished) {
      Remove-WinGetPendingPublicationPlan -Task $Task -PlanKey $PlanKey
    } else {
      Save-WinGetPendingPublicationPlan -Task $Task -PlanKey $PlanKey -Plan $PendingPlan
    }
  }
  return $Receipt
}

function Test-WinGetCancellationException {
  param ([AllowNull()][Exception]$Exception)

  if ($null -eq $Exception) { return $false }
  # Affirmative TimeoutException anywhere in the chain indicates HttpClient.Timeout, not caller cancellation.
  for ($Cause = $Exception; $null -ne $Cause; $Cause = $Cause.InnerException) {
    if ($Cause -is [TimeoutException]) { return $false }
  }
  for ($Cause = $Exception; $null -ne $Cause; $Cause = $Cause.InnerException) {
    if ($Cause -is [Threading.Tasks.TaskCanceledException]) {
      if ($Cause.CancellationToken.IsCancellationRequested -or ($null -ne $Cause.Task -and $Cause.Task.IsCanceled)) { return $true }
    } elseif ($Cause -is [OperationCanceledException]) {
      return $true
    }
  }
  return $false
}

function Get-WinGetSafeServiceDescriptor {
  param (
    [AllowNull()]$Service,
    [AllowNull()]$CachedDescriptor
  )

  if ($CachedDescriptor -is [Collections.IDictionary]) { return $CachedDescriptor }
  if ($null -eq $Service -or -not $Service.PSObject.Methods['GetDescriptor']) { return $null }
  try {
    $Desc = $Service.GetDescriptor()
    if ($Desc -is [Collections.IDictionary]) { return $Desc }
  } catch {
    if (Test-WinGetCancellationException -Exception $_.Exception) { throw }
  }
  return $null
}

function Test-WinGetPublicationOfflineBindingCandidate {
  <#
  .SYNOPSIS
    Diagnostic-only offline check to decide whether a publication service whose GetIdentity() failed
    could canonically match a pending plan's TargetBinding (never used to select a service for execution).
  #>
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)][Collections.IDictionary]$TargetBinding
  )

  $Config = Get-WinGetPubField $Publication 'Config'
  $PubMode = [string](Get-WinGetPubField $Config 'Mode')
  $PlanMode = [string](Get-WinGetPubField $TargetBinding 'Mode')
  if (-not [string]::IsNullOrWhiteSpace($PubMode) -and -not [string]::IsNullOrWhiteSpace($PlanMode) -and
    -not [string]::Equals($PubMode, $PlanMode, [StringComparison]::Ordinal)) {
    return $false
  }

  $PubBaseRef = if ([string]::Equals($PubMode, 'Commit', [StringComparison]::Ordinal)) {
    [string](Get-WinGetPubField $Config 'Branch')
  } else {
    [string](Get-WinGetPubField $Config 'BaseRef')
  }
  $PlanBaseRef = [string](Get-WinGetPubField $TargetBinding 'BaseRef')
  if (-not [string]::IsNullOrWhiteSpace($PubBaseRef) -and -not [string]::IsNullOrWhiteSpace($PlanBaseRef) -and
    -not [string]::Equals($PubBaseRef, $PlanBaseRef, [StringComparison]::Ordinal)) {
    return $false
  }

  $CachedManifestPath = Get-WinGetPubField $Publication 'ManifestPath'
  $WriterDesc = Get-WinGetSafeServiceDescriptor -Service (Get-WinGetPubField $Publication 'Writer') -CachedDescriptor (Get-WinGetPubField $Publication 'Descriptor')
  $PlanWriter = Get-WinGetPubField $TargetBinding 'Writer'
  if ($PlanWriter -is [Collections.IDictionary]) {
    $PlanWriterKind = [string](Get-WinGetPubField $PlanWriter 'Kind')
    $PubWriterKind = if ($null -ne $WriterDesc) { [string](Get-WinGetPubField $WriterDesc 'Kind') } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($PubWriterKind) -and -not [string]::IsNullOrWhiteSpace($PlanWriterKind) -and
      -not [string]::Equals($PubWriterKind, $PlanWriterKind, [StringComparison]::Ordinal)) {
      return $false
    }
    $PlanWriterRoot = if (Test-WinGetPubKey $PlanWriter 'ManifestPath') { ([string]$PlanWriter['ManifestPath']).Replace('\', '/').Trim('/') } else { $null }
    $PubWriterRoot = if ($null -ne $CachedManifestPath) {
      ([string]$CachedManifestPath).Replace('\', '/').Trim('/')
    } elseif ($null -ne $WriterDesc -and (Test-WinGetPubKey $WriterDesc 'ManifestPath')) {
      ([string]$WriterDesc['ManifestPath']).Replace('\', '/').Trim('/')
    } else {
      $null
    }
    if ($null -ne $PubWriterRoot -and $null -ne $PlanWriterRoot -and
      -not [string]::Equals($PubWriterRoot, $PlanWriterRoot, [StringComparison]::Ordinal)) {
      return $false
    }
  }

  $DestSvc = if ([string]::Equals($PubMode, 'PullRequest', [StringComparison]::Ordinal)) {
    Get-WinGetPubField $Publication 'PullRequest'
  } else {
    Get-WinGetPubField $Publication 'Writer'
  }
  $DestDesc = Get-WinGetSafeServiceDescriptor -Service $DestSvc -CachedDescriptor $(if (-not [string]::Equals($PubMode, 'PullRequest', [StringComparison]::Ordinal)) { Get-WinGetPubField $Publication 'Descriptor' })
  $PlanDest = Get-WinGetPubField $TargetBinding 'Destination'
  if ($PlanDest -is [Collections.IDictionary]) {
    $PlanDestKind = [string](Get-WinGetPubField $PlanDest 'Kind')
    $PubDestKind = if ($null -ne $DestDesc) { [string](Get-WinGetPubField $DestDesc 'Kind') } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($PubDestKind) -and -not [string]::IsNullOrWhiteSpace($PlanDestKind) -and
      -not [string]::Equals($PubDestKind, $PlanDestKind, [StringComparison]::Ordinal)) {
      return $false
    }
    $PlanDestRoot = if (Test-WinGetPubKey $PlanDest 'ManifestPath') { ([string]$PlanDest['ManifestPath']).Replace('\', '/').Trim('/') } else { $null }
    $PubDestRoot = if ($null -ne $DestDesc -and (Test-WinGetPubKey $DestDesc 'ManifestPath')) {
      ([string]$DestDesc['ManifestPath']).Replace('\', '/').Trim('/')
    } elseif ($null -ne $CachedManifestPath) {
      ([string]$CachedManifestPath).Replace('\', '/').Trim('/')
    } else {
      $null
    }
    if ($null -ne $PubDestRoot -and $null -ne $PlanDestRoot -and
      -not [string]::Equals($PubDestRoot, $PlanDestRoot, [StringComparison]::Ordinal)) {
      return $false
    }
  }

  return $true
}

function Resume-DumplingsTaskPublicationPlan {
  <#
  .SYNOPSIS
    Automatically resume unfinished durable publication plans (in-place updates, branch-to-PR,
    or multi-PR rollback removals) on the next run, even when discovery returns Unchanged.
  .PARAMETER Context
    Disk-backed StateFormat 2 PackageTask owning Data.yaml and bound publication services.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)]$Context)

  $Owner = Resolve-WinGetPublicationStateOwner -Task $Context
  if ($null -eq $Owner) { return }
  $Preference = Get-Variable DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
  if (-not $Preference -or -not $Preference['EnableWrite'] -or -not $Preference['EnableSubmit'] -or $Preference['Dry']) { return }

  $Data = Get-DumplingsTaskData -Context $Owner
  if (-not (Test-WinGetPubKey $Data 'PendingPublicationPlans') -or $Data['PendingPublicationPlans'] -isnot [Collections.IDictionary] -or $Data['PendingPublicationPlans'].Count -eq 0) {
    return
  }

  $Services = Get-WinGetPubField $Context 'Services'
  $AllPubs = [Collections.Generic.List[object]]::new()
  $BoundList = $null
  if ($Services -is [Collections.Generic.IReadOnlyDictionary[string, object]]) {
    $null = $Services.TryGetValue('publish', [ref]$BoundList)
  } elseif (Test-WinGetPubKey $Services 'publish') {
    $BoundList = $Services['publish']
  }
  foreach ($P in @($BoundList)) { if ($null -ne $P) { $AllPubs.Add($P) } }
  if ($AllPubs.Count -eq 0) { return }

  $Logger = if (Get-Command -Name 'New-DumplingsTaskLogger' -CommandType Function, Alias -ErrorAction Ignore) {
    New-DumplingsTaskLogger -Context $Owner
  } else {
    { param($Message, $Level) Write-Verbose "[$Level] $Message" }
  }

  $PubByBindingKey = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $AmbiguousKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $BindingErrors = [Collections.Generic.List[object]]::new()
  foreach ($Pub in $AllPubs) {
    try {
      $B = Get-WinGetPublicationBinding -Publication $Pub
      $BKey = Get-WinGetPublicationCanonicalBindingKey -Binding $B
      if ([string]::IsNullOrWhiteSpace($BKey)) { continue }
      if ($PubByBindingKey.ContainsKey($BKey)) {
        if (-not [object]::ReferenceEquals($PubByBindingKey[$BKey], $Pub) -and [string]$PubByBindingKey[$BKey].Id -cne [string]$Pub.Id) {
          $null = $AmbiguousKeys.Add($BKey)
        }
      } else {
        $PubByBindingKey[$BKey] = $Pub
      }
    } catch {
      if (Test-WinGetCancellationException -Exception $_.Exception) { throw }
      $PubIdVal = [string](Get-WinGetPubField $Pub 'Id')
      $SafeReason = Format-WinGetDiagnosticToken -Value (Format-WinGetSanitizedCredentialError -ErrorRecord $_ -Token $null) -MaxLength 320
      $BindingErrors.Add([pscustomobject]@{
          Publication   = $Pub
          PublicationId = $PubIdVal
          Reason        = $SafeReason
        })
    }
  }

  # For multiple single-action Prepared InPlaceUpdate plans sharing the exact same route, package, PR, branch,
  # and original head (e.g. rapid consecutive releases before an in-place commit succeeded), run the newest snapshot
  # first and defer strictly older competing plans so an older snapshot cannot move the PR head out from under newer ones.
  $CompetingGroups = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::Ordinal)
  $AllKeys = @($Data['PendingPublicationPlans'].Keys)
  foreach ($K in $AllKeys) {
    $P = $Data['PendingPublicationPlans'][$K]
    if ($P -isnot [Collections.IDictionary]) { continue }
    if (-not (Test-WinGetPendingPlanValid -Plan $P).IsValid) { continue }
    $PSnap = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $P 'SnapshotId')
    $PBKey = Get-WinGetPublicationCanonicalBindingKey -Binding (Get-WinGetPubField $P 'TargetBinding')
    $PId = [string](Get-WinGetPubField $P 'PackageIdentifier')
    $RawPActs = Get-WinGetPubField $P 'Actions'
    $PActs = @($RawPActs | Where-Object { $null -ne $_ })
    if ($null -eq $PSnap -or [string]::IsNullOrWhiteSpace($PBKey) -or [string]::IsNullOrWhiteSpace($PId) -or $PActs.Count -ne 1) { continue }
    $SingleAct = $PActs[0]
    if ($SingleAct -isnot [Collections.IDictionary]) { continue }
    if (-not [string]::Equals([string](Get-WinGetPubField $SingleAct 'Kind'), 'InPlaceUpdate', [StringComparison]::Ordinal) -or
      -not [string]::Equals([string](Get-WinGetPubField $SingleAct 'Status'), 'Prepared', [StringComparison]::Ordinal) -or
      -not [string]::IsNullOrWhiteSpace([string](Get-WinGetPubField $SingleAct 'Commit'))) {
      continue
    }
    $ActPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $SingleAct 'PullRequestNumber')
    $ActBranch = [string](Get-WinGetPubField $SingleAct 'Branch')
    $ActOrigHead = [string](Get-WinGetPubField $SingleAct 'OriginalHeadSha')
    if ($ActPrNum -le 0 -or [string]::IsNullOrWhiteSpace($ActBranch) -or [string]::IsNullOrWhiteSpace($ActOrigHead)) {
      continue
    }
    $GroupKey = "$PBKey|$PId|$ActPrNum|$ActBranch|$ActOrigHead"
    if (-not $CompetingGroups.ContainsKey($GroupKey)) {
      $CompetingGroups[$GroupKey] = [Collections.Generic.List[object]]::new()
    }
    $CompetingGroups[$GroupKey].Add([pscustomobject]@{ Key = $K; SnapshotId = $PSnap })
  }
  $DeferredCompetingKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $PriorityCompetingKeys = [Collections.Generic.List[string]]::new()
  foreach ($Grp in $CompetingGroups.Values) {
    if ($Grp.Count -le 1) { continue }
    $OrderedGrp = @($Grp | Sort-Object -Property @{ Expression = { $_.SnapshotId }; Descending = $true }, @{ Expression = { $_.Key }; Descending = $false })
    $MaxSnap = [long]$OrderedGrp[0].SnapshotId
    $HasStrictlyOlder = $false
    for ($g = 1; $g -lt $OrderedGrp.Count; $g++) {
      if ([long]$OrderedGrp[$g].SnapshotId -lt $MaxSnap) {
        $null = $DeferredCompetingKeys.Add($OrderedGrp[$g].Key)
        $HasStrictlyOlder = $true
      }
    }
    if ($HasStrictlyOlder) {
      $PriorityCompetingKeys.Add($OrderedGrp[0].Key)
    }
  }
  $OrderedPlanKeys = [Collections.Generic.List[string]]::new()
  foreach ($Pk in $PriorityCompetingKeys) { if (-not $OrderedPlanKeys.Contains($Pk)) { $OrderedPlanKeys.Add($Pk) } }
  foreach ($K in $AllKeys) { if (-not $OrderedPlanKeys.Contains($K)) { $OrderedPlanKeys.Add($K) } }

  foreach ($PlanKey in $OrderedPlanKeys) {
    if (-not (Test-WinGetPubKey $Data 'PendingPublicationPlans') -or $Data['PendingPublicationPlans'] -isnot [Collections.IDictionary] -or -not (Test-WinGetPubKey $Data['PendingPublicationPlans'] $PlanKey)) {
      continue
    }
    if ($DeferredCompetingKeys.Contains($PlanKey)) {
      $DeferredPlan = $Data['PendingPublicationPlans'][$PlanKey]
      $ShortDefKey = Format-WinGetDiagnosticToken -Value $PlanKey -MaxLength 12
      $SafeDefId = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $DeferredPlan 'PackageIdentifier') -MaxLength 128
      $SafeDefVer = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $DeferredPlan 'PackageVersion') -MaxLength 64
      $SafeDefSnap = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $DeferredPlan 'SnapshotId') -MaxLength 32
      $null = & $Logger "Deferring older competing Prepared publication plan '$ShortDefKey' for '$SafeDefId' $SafeDefVer (snapshot $SafeDefSnap) while a newer snapshot targeting the same PR head resolves." 'Info'
      continue
    }
    $RawPlan = $Data['PendingPublicationPlans'][$PlanKey]
    if ($RawPlan -isnot [Collections.IDictionary] -or -not $RawPlan['TargetBinding'] -or -not $RawPlan['Actions']) { continue }
    $Plan = Copy-Object $RawPlan
    $PlanValidation = Test-WinGetPendingPlanValid -Plan $Plan
    if (-not [bool]$PlanValidation.IsValid) {
      $SafeInvKey = Format-WinGetDiagnosticToken -Value $PlanKey -MaxLength 12
      $SafeInvId = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Plan 'PackageIdentifier') -MaxLength 128
      $SafeInvVer = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Plan 'PackageVersion') -MaxLength 64
      $SafeInvSnap = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Plan 'SnapshotId') -MaxLength 32
      $SafeInvReason = Format-WinGetDiagnosticToken -Value $PlanValidation.Reason -MaxLength 256
      $null = & $Logger "Skipping malformed pending publication plan '$SafeInvKey' for '$SafeInvId' $SafeInvVer (snapshot $SafeInvSnap): $SafeInvReason; retaining for inspection." 'Warning'
      continue
    }
    $TB = $Plan['TargetBinding']
    $BKey = Get-WinGetPublicationCanonicalBindingKey -Binding $TB
    if ([string]::IsNullOrWhiteSpace($BKey)) { continue }
    if ($AmbiguousKeys.Contains($BKey)) {
      $SafeAmbKey = Format-WinGetDiagnosticToken -Value $PlanKey -MaxLength 12
      $null = & $Logger "Pending publication plan '$SafeAmbKey' matches multiple bound publications; retaining for manual resolution." 'Warning'
      continue
    }
    if (-not $PubByBindingKey.ContainsKey($BKey)) {
      $SafeUnkKey = Format-WinGetDiagnosticToken -Value $PlanKey -MaxLength 12
      $MatchingErrors = @($BindingErrors | Where-Object { Test-WinGetPublicationOfflineBindingCandidate -Publication $_.Publication -TargetBinding $TB })
      if ($MatchingErrors.Count -gt 0) {
        $SafePlanId = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Plan 'PackageIdentifier') -MaxLength 128
        $SafePlanVer = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Plan 'PackageVersion') -MaxLength 64
        $SafePlanSnap = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Plan 'SnapshotId') -MaxLength 32
        $ErrDetails = @($MatchingErrors | ForEach-Object {
            $PidLabel = Format-WinGetDiagnosticToken -Value $_.PublicationId -MaxLength 64 -Fallback 'unknown'
            "$PidLabel ($($_.Reason))"
          }) -join '; '
        $null = & $Logger "Failed to resolve potentially matching bound publication service while resuming pending publication plan '$SafeUnkKey' for '$SafePlanId' $SafePlanVer (snapshot $SafePlanSnap): $ErrDetails; retaining for later recovery." 'Warning'
      } else {
        $null = & $Logger "Pending publication plan '$SafeUnkKey' has no matching bound publication service; retaining for later recovery." 'Warning'
      }
      continue
    }
    $Publication = $PubByBindingKey[$BKey]
    $Writer = $Publication.Writer.GetIdentity()
    $Target = if ($Publication.Config.Mode -ceq 'PullRequest') { $Publication.PullRequest.GetIdentity() } else { $Writer }
    $BaseRef = [string]$TB.BaseRef
    $Identifier = [string]$Plan['PackageIdentifier']

    $Claim = Request-WinGetPublicationClaim -Publication $Publication -Task $Owner -Target $Target -Identifier $Identifier -BaseRef $BaseRef
    if (-not [bool]$Claim['Acquired']) {
      $SafeClaimKey = Format-WinGetDiagnosticToken -Value $PlanKey -MaxLength 12
      $SafeClaimId = Format-WinGetDiagnosticToken -Value $Identifier -MaxLength 128
      $SafeClaimOwner = Format-WinGetDiagnosticToken -Value $Claim.Owner -MaxLength 128
      $null = & $Logger "Deferring pending publication plan '$SafeClaimKey' for '$SafeClaimId'; task '$SafeClaimOwner' owns the destination claim." 'Warning'
      continue
    }

    $Destination = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Writer } else { $Publication.PullRequest }
    $PlanComplete = $true
    $PlanSuperseded = $false
    $LastCommittedSha = $null
    $PlanSnapId = Get-WinGetPositiveSnapshotId (Get-WinGetPubField $Plan 'SnapshotId')
    $PlanActionList = @($Plan['Actions'])
    for ($ActPos = 0; $ActPos -lt $PlanActionList.Count; $ActPos++) {
      $Act = $PlanActionList[$ActPos]
      $RawActKind = Get-WinGetPubField $Act 'Kind'
      $RawActStatus = Get-WinGetPubField $Act 'Status'
      $ActKind = if ($RawActKind -is [string]) { $RawActKind } else { '' }
      $ActStatus = if ($RawActStatus -is [string]) { $RawActStatus } else { '' }
      $IsInPlaceAction = [string]::Equals($ActKind, 'InPlaceUpdate', [StringComparison]::Ordinal)
      $IsBranchAction = [string]::Equals($ActKind, 'BranchAction', [StringComparison]::Ordinal)
      if ($IsBranchAction -and (Test-WinGetBranchActionSettledStatus -Status $RawActStatus)) {
        $RawSettledPr = Get-WinGetPubField $Act 'PullRequestNumber'
        $NormalizedSettledPr = $null
        if ([string]::Equals($ActStatus, 'Submitted', [StringComparison]::Ordinal) -or
          [string]::Equals($ActStatus, 'ExistingPullRequest', [StringComparison]::Ordinal)) {
          $ParsedSettledPr = ConvertTo-WinGetPositivePullRequestNumber -Value $RawSettledPr
          if ($ParsedSettledPr -le 0) {
            $PlanComplete = $false
            $null = & $Logger "Settled BranchAction ($ActStatus) for '$Identifier' has invalid PullRequestNumber; retaining pending plan." 'Warning'
            break
          }
          $NormalizedSettledPr = $ParsedSettledPr
        } elseif ($null -ne $RawSettledPr) {
          $ParsedSettledPr = ConvertTo-WinGetPositivePullRequestNumber -Value $RawSettledPr
          if ($ParsedSettledPr -le 0) {
            $PlanComplete = $false
            $null = & $Logger "Settled BranchAction ($ActStatus) for '$Identifier' has invalid PullRequestNumber; retaining pending plan." 'Warning'
            break
          }
          $NormalizedSettledPr = $ParsedSettledPr
        }
        if ($Publication.Config.Mode -ceq 'Commit' -and -not [string]::IsNullOrWhiteSpace([string]$Act['Commit'])) {
          $LastCommittedSha = [string]$Act['Commit']
        }
        # Crash-safety: ensure a settled BranchAction receipt was persisted before skipping or deleting the plan.
        $RecVerSettled = if ($Act['Shape'] -ceq 'Remove') { [string]$Act['RemoveVersion'] } else { [string]$Plan['PackageVersion'] }
        $Reconstructed = [ordered]@{
          TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = $RecVerSettled
          Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = [string]$Act['ContentHash']
          PlanHash = [string]$Act['PlanHash']; Deletions = [string[]]@($Act['Deletions']); ActionShape = [string]$Act['Shape']
          Branch = [string]$Act['Branch']; BaseCommit = [string]($Act['OriginalHeadSha'] ?? $Act['BaseSha']); Commit = $Act['Commit']
          PullRequestNumber = $NormalizedSettledPr; PullRequestUrl = $Act['PullRequestUrl']
          Status = $ActStatus; SourceVersion = [string]$Plan['SourceVersion']; SnapshotId = $Plan['SnapshotId']
        }
        $ExistingRec = Get-WinGetPublicationReceipt -Task $Owner -Receipt $Reconstructed
        if (-not $ExistingRec -or -not (Test-WinGetBranchActionSettledStatus -Status $ExistingRec['Status'])) {
          Save-WinGetPublicationReceipt -Task $Owner -Receipt $Reconstructed
        }
        continue
      }
      try {
        if (-not $IsInPlaceAction -and -not $IsBranchAction) {
          throw "Pending publication action has unsupported kind '$(Format-WinGetDiagnosticToken -Value $ActKind -MaxLength 64)'."
        }
        if ($IsInPlaceAction) {
          $PrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Act 'PullRequestNumber')
          if ($PrNum -le 0) {
            throw "Pending in-place action has invalid PullRequestNumber '$(Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Act 'PullRequestNumber') -MaxLength 32)'."
          }
          $Branch = [string]$Act['Branch']
          $ExpectedTitle = [string]$Act['ExpectedTitle']
          if (-not [string]::Equals($ActStatus, 'Prepared', [StringComparison]::Ordinal) -and
            -not [string]::Equals($ActStatus, 'AwaitingTitle', [StringComparison]::Ordinal)) {
            throw "Pending in-place action for PR #$PrNum has unsupported status '$(Format-WinGetDiagnosticToken -Value $ActStatus -MaxLength 64)'."
          }
          $Pull = $Publication.PullRequest.GetPullRequest($PrNum)
          $LivePullNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $Pull 'number')
          if ($LivePullNum -le 0 -or $LivePullNum -ne $PrNum -or
            -not [string]::Equals([string]$Pull.head.ref, $Branch, [StringComparison]::Ordinal) -or
            [long]$Pull.head.repo.id -ne [long]$Writer.RepositoryId -or
            [long]$Pull.base.repo.id -ne [long]$Target.RepositoryId -or
            -not [string]::Equals([string]$Pull.base.ref, $BaseRef, [StringComparison]::Ordinal)) {
            throw "Pending in-place PR #$PrNum no longer matches expected repository, PR number, and branch '$Branch'."
          }
          $IsMergedPull = Test-WinGetPullRequestAffirmativeMerged -Pull $Pull
          $IsOpenPull = [string]::Equals([string]$Pull.state, 'open', [StringComparison]::Ordinal)
          $AuthoritativeInPlaceHead = if ($IsOpenPull) {
            [string](Resolve-WinGetOwnedOpenPullRequestHead -Publication $Publication -Pull $Pull -Branch $Branch -PrNumber $PrNum).HeadSha
          } else {
            [string]$Pull.head.sha
          }

          # 1. Evidence-based supersession: if our own Data.Publications already has a strictly newer confirmed
          # UpdatedPullRequest receipt for this exact route/package/PR/branch whose commit matches the authoritative live head,
          # retire this obsolete plan AND its unfinished receipt atomically without mutating GitHub.
          $AllPlanActsInPlace = @($Plan['Actions'] | Where-Object {
              $null -eq $_ -or
              -not [string]::Equals([string](Get-WinGetPubField $_ 'Kind'), 'InPlaceUpdate', [StringComparison]::Ordinal) -or
              (ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $_ 'PullRequestNumber')) -ne $PrNum -or
              -not [string]::Equals([string](Get-WinGetPubField $_ 'Branch'), $Branch, [StringComparison]::Ordinal)
            }).Count -eq 0
          if ($AllPlanActsInPlace -and $IsOpenPull -and $null -ne $PlanSnapId -and -not [string]::IsNullOrWhiteSpace($AuthoritativeInPlaceHead)) {
            $SupersedingReceipt = Find-SupersededWinGetInPlaceReceipt -Data $Data -BindingKey $BKey -Identifier $Identifier -PrNumber $PrNum -Branch $Branch -PlanSnapshotId $PlanSnapId -LiveHeadSha $AuthoritativeInPlaceHead
            if ($null -ne $SupersedingReceipt) {
              $ShortSupKey = Format-WinGetDiagnosticToken -Value $PlanKey -MaxLength 12
              $SafeSupId = Format-WinGetDiagnosticToken -Value $Identifier -MaxLength 128
              $SafeSupPlanVer = Format-WinGetDiagnosticToken -Value $Plan['PackageVersion'] -MaxLength 64
              $SafeSupRecSnap = Format-WinGetDiagnosticToken -Value $SupersedingReceipt['SnapshotId'] -MaxLength 32
              $SafeSupRecVer = Format-WinGetDiagnosticToken -Value $SupersedingReceipt['PackageVersion'] -MaxLength 64
              $SupRetireFilter = [ordered]@{
                BindingKey        = $BKey
                PackageIdentifier = $Identifier
                PackageVersion    = [string]$Plan['PackageVersion']
                SnapshotId        = $PlanSnapId
                PlanHash          = [string]$Act['PlanHash']
                Branch            = $Branch
                PullRequestNumber = $PrNum
                AllowedStatuses   = @('Prepared', 'AwaitingPullRequest', 'AwaitingTitle')
              }
              Save-WinGetPublicationStateAtomically -Task $Owner -PlanKey $PlanKey -RemovePendingPlan -RetireUnfinishedReceiptFilter $SupRetireFilter
              $null = & $Logger "Retiring superseded pending publication plan '$ShortSupKey' for '$SafeSupId' $SafeSupPlanVer (snapshot $PlanSnapId): PR #$PrNum is already at newer confirmed snapshot $SafeSupRecSnap ($SafeSupRecVer)." 'Info'
              $PlanSuperseded = $true
              break
            }
          }

          $CommitSha = [string](Get-WinGetPubField $Act 'Commit')
          $LiveTitle = [string](Get-WinGetPubField $Pull 'title')

          # 2. No-mutation AwaitingTitle reconciliation: when the saved commit is authoritative on an open PR
          # (with satisfied title) or affirmatively merged PR (exact PR head SHA), settle without remote writes.
          if ([string]::Equals($ActStatus, 'AwaitingTitle', [StringComparison]::Ordinal)) {
            if ($CommitSha -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') {
              throw "Pending AwaitingTitle action for PR #$PrNum is missing a valid saved commit SHA."
            }
            if (-not [string]::Equals($AuthoritativeInPlaceHead, $CommitSha, [StringComparison]::Ordinal)) {
              throw "Pending in-place PR #$PrNum head changed from '$CommitSha' to '$AuthoritativeInPlaceHead' before title update."
            }
            $TitleSatisfied = Test-WinGetPullRequestTitleSatisfied -LiveTitle $LiveTitle -ExpectedTitle $ExpectedTitle -Identifier $Identifier -Version ([string]$Plan['PackageVersion'])
            if (($IsOpenPull -and $TitleSatisfied) -or $IsMergedPull) {
              $SettledTitleStatus = if ($IsMergedPull) { 'AlreadyPublished' } else { 'UpdatedPullRequest' }
              $Act['Status'] = $SettledTitleStatus
              $null = $Act.Remove('AdditionsBase64')
              $null = $Act.Remove('Additions')
              $ReconciledReceipt = [ordered]@{
                TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = [string]$Plan['PackageVersion']
                Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = [string]$Act['ContentHash']
                PlanHash = [string]$Act['PlanHash']; Branch = $Branch; BaseCommit = [string]$Act['OriginalHeadSha']; Commit = $CommitSha
                PullRequestNumber = $PrNum; PullRequestUrl = [string]$Pull.html_url; Status = $SettledTitleStatus
                SourceVersion = [string]$Plan['SourceVersion']; SnapshotId = $Plan['SnapshotId']
              }
              $ReconciledTitle = if (-not [string]::IsNullOrWhiteSpace($LiveTitle)) { $LiveTitle.Trim() } elseif (-not [string]::IsNullOrWhiteSpace($ExpectedTitle)) { $ExpectedTitle.Trim() } else { '' }
              if (-not [string]::IsNullOrWhiteSpace($ReconciledTitle)) { $ReconciledReceipt['PullRequestTitle'] = $ReconciledTitle }
              $PlanDone = @($Plan['Actions'] | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0
              $VerifiedHeadForPrune = if ([string]::Equals($SettledTitleStatus, 'UpdatedPullRequest', [StringComparison]::Ordinal)) { $AuthoritativeInPlaceHead } else { $null }
              Save-WinGetPublicationStateAtomically -Task $Owner -Receipt $ReconciledReceipt -PlanKey $PlanKey -PendingPlan $(if (-not $PlanDone) { $Plan }) -RemovePendingPlan:$PlanDone -VerifiedLiveHeadSha $VerifiedHeadForPrune
              $OwnerResults = Get-WinGetPubField $Owner 'PublicationResults'
              if ($null -ne $OwnerResults) {
                $OwnerResults.Add($ReconciledReceipt)
              }
              continue
            }
          }

          # 3. Remaining path performs remote mutations (commit and/or title PATCH): require open PR,
          # fail-closed protected-branch guard, and strict policy authorization.
          if (-not $IsOpenPull) {
            throw "Pending in-place PR #$PrNum is no longer open on expected branch '$Branch'."
          }
          $HeadRepoDefaultBranch = if ($null -ne $Pull.head -and $null -ne $Pull.head.repo) { [string](Get-WinGetPubField $Pull.head.repo 'default_branch') } else { '' }
          if ([string]::IsNullOrWhiteSpace($HeadRepoDefaultBranch)) {
            throw "Pending in-place PR #$PrNum is missing head repository default_branch metadata."
          }
          if ([string]::Equals($Branch, $HeadRepoDefaultBranch, [StringComparison]::Ordinal) -or
            [string]::Equals($Branch, $BaseRef, [StringComparison]::Ordinal) -or
            [string]::Equals($Branch, [string]$Publication.Config['ForkBaseRef'], [StringComparison]::Ordinal) -or
            [string]::Equals($Branch, [string]$Writer['Ref'], [StringComparison]::Ordinal)) {
            throw 'An in-place pending update cannot write a default or configured base branch.'
          }
          $HasActRefPolicy = Test-WinGetPubKey $Act 'ReferencePolicy'
          $ActRefPolicyVal = if ($HasActRefPolicy) { Get-WinGetPubField $Act 'ReferencePolicy' } else { $null }
          $AuthorizedAuthor = Assert-WinGetInPlacePullRequestAuthorized -Publication $Publication -Owner $Owner -Pull $Pull -PrNumber $PrNum -HasReferencePolicy:$HasActRefPolicy -ReferencePolicyValue $ActRefPolicyVal -Identifier $Identifier -BaseRef $BaseRef
          $TitleToken = $null
          $TitleCredentialResolved = $false
          $PostUpdatePull = $null
          $CommittedDuringResume = $false
          try {
            if ([string]::Equals($ActStatus, 'Prepared', [StringComparison]::Ordinal)) {
              $AddMap = ConvertFrom-PublicationAdditionsBase64 -ActionRecord $Act
              $DelList = [string[]]@($Act['Deletions'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
              $InPlaceChanges = @{ Message = $ExpectedTitle; Additions = $AddMap; Deletions = $DelList; BaseSha = [string]$Act['OriginalHeadSha'] }
              if ([string]::Equals($AuthoritativeInPlaceHead, [string]$Act['OriginalHeadSha'], [StringComparison]::Ordinal)) {
                # Require a clean candidate-version PR conflict check before any outstanding mutation (never bypassed by Force/IgnorePRCheck).
                $OpenPrs = Get-WinGetPublicationOpenPullRequests -Publication $Publication -Identifier $Identifier -Logger $Logger -CandidateVersion ([string]$Plan['PackageVersion']) -FailOnSearchError:$true
                $BlockingPrs = @($OpenPrs.BlockingPullRequests | Where-Object { (ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $_ 'number')) -ne $PrNum })
                if ($BlockingPrs.Count -gt 0) {
                  throw "Pending in-place update for '$Identifier/$($Plan['PackageVersion'])' is blocked by open pull request(s): #$($BlockingPrs.number -join ', #')."
                }
                $IpPrefix = (Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -PackageVersion ([string]$Plan['PackageVersion']) -RootPath $Target.ManifestPath) + '/'
                $IpDelSet = [Collections.Generic.HashSet[string]]::new([string[]]@($DelList), [StringComparer]::Ordinal)
                $IpConflictingSelf = @($OpenPrs.SelfPullRequests | Where-Object {
                    (ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $_ 'number')) -ne $PrNum -and (Test-WinGetPullRequestOverlapsPaths -PullRequest $_ -VersionPrefix $IpPrefix -DeletionSet $IpDelSet)
                  })
                if ($IpConflictingSelf.Count -gt 0) {
                  throw "Pending in-place update for '$Identifier/$($Plan['PackageVersion'])' conflicts with open self pull request(s): #$($IpConflictingSelf.number -join ', #')."
                }
                if (-not (Test-WinGetPullRequestTitleSatisfied -LiveTitle $LiveTitle -ExpectedTitle $ExpectedTitle -Identifier $Identifier -Version ([string]$Plan['PackageVersion']))) {
                  $TitleToken = Resolve-WinGetPullRequestTitleCredential -Publication $Publication -Pull $Pull
                  $TitleCredentialResolved = $true
                }
                $CommitSha = [string]($Publication.Writer.Commit($Branch, [string]$Act['OriginalHeadSha'], $InPlaceChanges))
                $CommittedDuringResume = $true
              } else {
                # Lost commit response: verify exact commit landed on writer branch without creating a second commit!
                $Verified = [string]($Publication.Writer.GetPlanCommit($Branch, $InPlaceChanges))
                if ([string]::IsNullOrWhiteSpace($Verified) -or -not [string]::Equals($Verified, $AuthoritativeInPlaceHead, [StringComparison]::Ordinal)) {
                  throw "Pending in-place PR #$PrNum head '$AuthoritativeInPlaceHead' does not match the saved update delta."
                }
                $CommitSha = $Verified
                $PostUpdatePull = $Pull
              }
              if ($CommitSha -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') {
                throw "Pending in-place action for PR #$PrNum did not produce a valid commit SHA."
              }
              $Act['Commit'] = $CommitSha
              $Act['Status'] = 'AwaitingTitle'
              $null = $Act.Remove('AdditionsBase64')
              $null = $Act.Remove('Additions')
              Save-WinGetPendingPublicationPlan -Task $Owner -PlanKey $PlanKey -Plan $Plan
            }
            if (-not (Test-WinGetPullRequestTitleSatisfied -LiveTitle $LiveTitle -ExpectedTitle $ExpectedTitle -Identifier $Identifier -Version ([string]$Plan['PackageVersion']))) {
              # Check candidate-version PR blockers AND overlapping self PRs before any outstanding title write (never bypassed by Force/IgnorePRCheck).
              $OpenPrsTitle = Get-WinGetPublicationOpenPullRequests -Publication $Publication -Identifier $Identifier -Logger $Logger -CandidateVersion ([string]$Plan['PackageVersion']) -FailOnSearchError:$true
              $BlockingPrsTitle = @($OpenPrsTitle.BlockingPullRequests | Where-Object { (ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $_ 'number')) -ne $PrNum })
              if ($BlockingPrsTitle.Count -gt 0) {
                throw "Pending in-place title update for '$Identifier/$($Plan['PackageVersion'])' is blocked by open pull request(s): #$($BlockingPrsTitle.number -join ', #')."
              }
              $TitlePrefix = (Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -PackageVersion ([string]$Plan['PackageVersion']) -RootPath $Target.ManifestPath) + '/'
              $TitleDelSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Act['Deletions'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }), [StringComparer]::Ordinal)
              $TitleConflictingSelf = @($OpenPrsTitle.SelfPullRequests | Where-Object {
                  (ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $_ 'number')) -ne $PrNum -and (Test-WinGetPullRequestOverlapsPaths -PullRequest $_ -VersionPrefix $TitlePrefix -DeletionSet $TitleDelSet)
                })
              if ($TitleConflictingSelf.Count -gt 0) {
                throw "Pending in-place title update for '$Identifier/$($Plan['PackageVersion'])' conflicts with open self pull request(s): #$($TitleConflictingSelf.number -join ', #')."
              }
              $PriorErrCount = if ($null -ne $global:Error) { $global:Error.Count } else { 0 }
              $PriorErrTop = if ($PriorErrCount -gt 0) { $global:Error[0] } else { $null }
              try {
                if (-not $TitleCredentialResolved) {
                  $TitleToken = Resolve-WinGetPullRequestTitleCredential -Publication $Publication -Pull $Pull
                  $TitleCredentialResolved = $true
                }
                $PostUpdatePull = Invoke-WinGetPullRequestTitleUpdate -Publication $Publication -Number $PrNum -Title $ExpectedTitle -ExpectedAuthor $AuthorizedAuthor -Token $TitleToken
              } catch {
                $SafeErr = Format-WinGetSanitizedCredentialError -ErrorRecord $_ -Token $TitleToken
                throw "Manifest commit '$CommitSha' reached PR #$PrNum, but its title could not be updated: $SafeErr"
              } finally {
                Remove-WinGetErrorHistorySince -PriorTopError $PriorErrTop -PriorErrorCount $PriorErrCount
              }
            } elseif (-not $CommittedDuringResume -and $null -eq $PostUpdatePull) {
              $PostUpdatePull = $Pull
            }
          } finally {
            if ($null -ne $TitleToken) { $TitleToken.Dispose() }
          }
          if ($CommitSha -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') {
            throw "Pending in-place action for PR #$PrNum cannot settle without a confirmed commit SHA."
          }
          $LiveVerification = Assert-WinGetInPlacePostUpdateLiveHead `
            -Publication $Publication -UpdatedPull $PostUpdatePull -PrNumber $PrNum `
            -ExpectedHeadSha $CommitSha -ExpectedBranch $Branch `
            -ExpectedHeadRepoId ([long]$Writer.RepositoryId) -ExpectedBaseRepoId ([long]$Target.RepositoryId) -ExpectedBaseRef $BaseRef `
            -ExpectedTitle $ExpectedTitle -Identifier $Identifier -Version ([string]$Plan['PackageVersion']) `
            -PreviousHeadSha $(if ($CommittedDuringResume) { [string]$Act['OriginalHeadSha'] })
          $FinalInPlaceStatus = if ($LiveVerification.IsMerged) { 'AlreadyPublished' } else { 'UpdatedPullRequest' }
          $Act['Status'] = $FinalInPlaceStatus
          $null = $Act.Remove('AdditionsBase64')
          $null = $Act.Remove('Additions')
          $ResReceipt = [ordered]@{
            TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = [string]$Plan['PackageVersion']
            Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = [string]$Act['ContentHash']
            PlanHash = [string]$Act['PlanHash']; Branch = $Branch; BaseCommit = [string]$Act['OriginalHeadSha']; Commit = $CommitSha
            PullRequestNumber = $PrNum; PullRequestUrl = [string]$Pull.html_url; Status = $FinalInPlaceStatus
            SourceVersion = [string]$Plan['SourceVersion']; SnapshotId = $Plan['SnapshotId']
          }
          $ResTitle = if (-not [string]::IsNullOrWhiteSpace([string]$LiveVerification.LiveTitle)) { ([string]$LiveVerification.LiveTitle).Trim() } elseif (-not [string]::IsNullOrWhiteSpace($ExpectedTitle)) { $ExpectedTitle.Trim() } else { '' }
          if (-not [string]::IsNullOrWhiteSpace($ResTitle)) { $ResReceipt['PullRequestTitle'] = $ResTitle }
          $PlanDone = @($Plan['Actions'] | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0
          $VerifiedHeadForPrune = if ($LiveVerification.IsMerged) { $null } else { [string]$LiveVerification.LiveHeadSha }
          Save-WinGetPublicationStateAtomically -Task $Owner -Receipt $ResReceipt -PlanKey $PlanKey -PendingPlan $(if (-not $PlanDone) { $Plan }) -RemovePendingPlan:$PlanDone -VerifiedLiveHeadSha $VerifiedHeadForPrune
          $OwnerResults = Get-WinGetPubField $Owner 'PublicationResults'
          if ($null -ne $OwnerResults) {
            $OwnerResults.Add($ResReceipt)
          }
        } else {
          # BranchAction (primary or standalone Remove): only Prepared and AwaitingPullRequest are valid unsettled statuses!
          if (-not [string]::Equals($ActStatus, 'Prepared', [StringComparison]::Ordinal) -and
            -not [string]::Equals($ActStatus, 'AwaitingPullRequest', [StringComparison]::Ordinal)) {
            throw "Pending branch action has unsupported status '$(Format-WinGetDiagnosticToken -Value $ActStatus -MaxLength 64)'."
          }
          if ($Publication.Config.Mode -ceq 'Commit' -and [string]::Equals($ActStatus, 'AwaitingPullRequest', [StringComparison]::Ordinal)) {
            throw 'Pending AwaitingPullRequest branch action is invalid for a Commit publication target.'
          }
          $RecVer = if ($Act['Shape'] -ceq 'Remove') { [string]$Act['RemoveVersion'] } else { [string]$Plan['PackageVersion'] }
          if ($Publication.Config.Mode -ceq 'Commit') {
            if (-not [string]::Equals([string]$Act['Branch'], $BaseRef, [StringComparison]::Ordinal)) {
              throw "Pending Commit-mode branch action for '$Identifier/$RecVer' has unexpected branch '$(Format-WinGetDiagnosticToken -Value $Act['Branch'] -MaxLength 128)' (expected '$BaseRef')."
            }
          } elseif (-not (Test-WinGetPublicationBranchNameValid -Branch ([string]$Act['Branch']))) {
            $OldBranch = [string]$Act['Branch']
            $ActPlanHash = [string](Get-WinGetPubField $Act 'PlanHash')
            $CanRepairAction = (
              [string]::Equals($ActStatus, 'Prepared', [StringComparison]::Ordinal) -and
              [string]::IsNullOrWhiteSpace([string](Get-WinGetPubField $Act 'Commit')) -and
              (Test-WinGetPublicationUnsetPullRequestNumber -Value (Get-WinGetPubField $Act 'PullRequestNumber')) -and
              ($ActPlanHash -cmatch '\A[0-9a-f]{16,}\z')
            )
            if (-not $CanRepairAction) {
              throw "Pending branch action for '$Identifier/$RecVer' has invalid Git branch name '$(Format-WinGetDiagnosticToken -Value $OldBranch -MaxLength 128)' and cannot be safely normalized (status '$ActStatus')."
            }
            $RepairedBranch = New-WinGetPublicationBranchName -Identifier $Identifier -Version $RecVer -PlanHash $ActPlanHash -Remove:($Act['Shape'] -ceq 'Remove')
            $LookupContentHash = if ($Act['Shape'] -ceq 'Remove') { '' } else { [string](Get-WinGetPubField $Act 'ContentHash') }
            $LookupReceipt = [ordered]@{
              Mode              = $Publication.Config.Mode
              Writer            = $Writer
              Destination       = $Target
              BaseRef           = $BaseRef
              PackageIdentifier = $Identifier
              PackageVersion    = $RecVer
              ContentHash       = $LookupContentHash
              PlanHash          = $ActPlanHash
              SnapshotId        = $Plan['SnapshotId']
            }
            $ExactReceipt = Get-WinGetPublicationReceipt -Task $Owner -Receipt $LookupReceipt
            $UpdatedReceipt = $null
            if ($null -ne $ExactReceipt) {
              $RecStatus = [string](Get-WinGetPubField $ExactReceipt 'Status')
              $RecBranch = [string](Get-WinGetPubField $ExactReceipt 'Branch')
              $RecCommit = [string](Get-WinGetPubField $ExactReceipt 'Commit')
              $RecPrUnset = Test-WinGetPublicationUnsetPullRequestNumber -Value (Get-WinGetPubField $ExactReceipt 'PullRequestNumber')
              if (-not [string]::Equals($RecStatus, 'Prepared', [StringComparison]::Ordinal) -or
                -not [string]::IsNullOrWhiteSpace($RecCommit) -or
                -not $RecPrUnset -or
                -not [string]::Equals($RecBranch, $OldBranch, [StringComparison]::Ordinal)) {
                throw "Pending branch action for '$Identifier/$RecVer' with invalid branch '$(Format-WinGetDiagnosticToken -Value $OldBranch -MaxLength 128)' disagrees with its recorded publication receipt (status '$RecStatus', branch '$(Format-WinGetDiagnosticToken -Value $RecBranch -MaxLength 128)'); retaining pending plan."
              }
              $UpdatedReceipt = Copy-Object $ExactReceipt
              $UpdatedReceipt['Branch'] = $RepairedBranch
            }
            $UpdatedPlan = Copy-Object $Plan
            $UpdatedActions = @($UpdatedPlan['Actions'])
            $UpdatedActions[$ActPos]['Branch'] = $RepairedBranch
            $UpdatedPlan['Actions'] = $UpdatedActions
            Save-WinGetPublicationStateAtomically -Task $Owner -Receipt $UpdatedReceipt -PlanKey $PlanKey -PendingPlan $UpdatedPlan
            $Act['Branch'] = $RepairedBranch
            $null = & $Logger "Normalized invalid pending branch name for '$Identifier' $RecVer from '$(Format-WinGetDiagnosticToken -Value $OldBranch -MaxLength 128)' to '$RepairedBranch'." 'Info'
          }
          if ($Publication.Config.Mode -ceq 'Commit' -and -not [string]::IsNullOrWhiteSpace($LastCommittedSha) -and $Act['Status'] -ceq 'Prepared' -and [string]::IsNullOrWhiteSpace([string]$Act['Commit'])) {
            $Act['BaseSha'] = $LastCommittedSha
            Save-WinGetPendingPublicationPlan -Task $Owner -PlanKey $PlanKey -Plan $Plan
          }
          $SavedAdditions = ConvertFrom-PublicationAdditionsBase64 -ActionRecord $Act
          $SavedDeletions = [string[]]@($Act['Deletions'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
          $SavedChanges = @{ Message = [string]$Act['Message']; Additions = $SavedAdditions; Deletions = $SavedDeletions; BaseSha = [string]$Act['BaseSha'] }

          # Reconcile our own already-committed branch or already-opened/merged PR FIRST without overwriting a recorded commit SHA.
          $RecordedCommitSha = if (-not [string]::IsNullOrWhiteSpace([string]$Act['Commit'])) { [string]$Act['Commit'] } else { $null }
          $LiveMatchedSha = $null
          if ($Publication.Writer.PSObject.Methods['GetPlanCommit']) {
            try {
              $CandidateSha = $Publication.Writer.GetPlanCommit([string]$Act['Branch'], $SavedChanges)
              if (-not [string]::IsNullOrWhiteSpace($CandidateSha) -and -not [string]::Equals([string]$CandidateSha, [string]$Act['BaseSha'], [StringComparison]::Ordinal)) {
                $LiveMatchedSha = [string]$CandidateSha
              }
            } catch { $null = $_ }
          }
          if ($RecordedCommitSha -and $LiveMatchedSha -and -not [string]::Equals($LiveMatchedSha, $RecordedCommitSha, [StringComparison]::Ordinal)) {
            throw "Saved publication branch '$($Act['Branch'])' head '$LiveMatchedSha' conflicts with recorded commit '$RecordedCommitSha'."
          }
          $EffectiveCommitSha = if ($RecordedCommitSha) { $RecordedCommitSha } else { $LiveMatchedSha }
          if (-not $RecordedCommitSha -and $LiveMatchedSha) {
            $Act['Commit'] = $LiveMatchedSha
          }
          $ExistingOwnPr = $null
          $ScopedBranchPrs = @()
          if ($Publication.Config.Mode -ceq 'PullRequest' -and -not [string]::IsNullOrWhiteSpace([string]$Act['Branch']) -and $Publication.PullRequest.PSObject.Methods['FindPullRequests']) {
            # Propagate transient FindPullRequests failures so we never falsely settle Unchanged and drop a merged PR receipt!
            # Require matching writer RepositoryId (and branch/base coordinates when present) so another fork's branch is never mistaken for ours.
            $BranchNameStr = [string]$Act['Branch']
            $ScopedBranchPrs = @($Publication.PullRequest.FindPullRequests($Writer.Owner, $BranchNameStr, $BaseRef) | Where-Object {
                if ($null -eq $_) { return $false }
                $PrHeadObj = Get-WinGetPubField $_ 'head'
                $PrHeadRepoObj = Get-WinGetPubField $PrHeadObj 'repo'
                if ([long]((Get-WinGetPubField $PrHeadRepoObj 'id') ?? 0L) -ne [long]$Writer.RepositoryId) { return $false }
                $PrHeadRefVal = [string](Get-WinGetPubField $PrHeadObj 'ref')
                if (-not [string]::IsNullOrWhiteSpace($PrHeadRefVal) -and -not [string]::Equals($PrHeadRefVal, $BranchNameStr, [StringComparison]::Ordinal)) { return $false }
                $PrBaseObj = Get-WinGetPubField $_ 'base'
                $PrBaseRefVal = [string](Get-WinGetPubField $PrBaseObj 'ref')
                if (-not [string]::IsNullOrWhiteSpace($PrBaseRefVal) -and -not [string]::Equals($PrBaseRefVal, $BaseRef, [StringComparison]::Ordinal)) { return $false }
                $PrBaseRepoObj = Get-WinGetPubField $PrBaseObj 'repo'
                $PrBaseRepoIdVal = [long]((Get-WinGetPubField $PrBaseRepoObj 'id') ?? 0L)
                if ($PrBaseRepoIdVal -gt 0 -and $PrBaseRepoIdVal -ne [long]$Target.RepositoryId) { return $false }
                return $true
              })
            if ($EffectiveCommitSha) {
              $OwnPrs = @($ScopedBranchPrs | Where-Object {
                  [string]::Equals([string](Get-WinGetPubField (Get-WinGetPubField $_ 'head') 'sha'), $EffectiveCommitSha, [StringComparison]::Ordinal) -and
                  ([string]::Equals([string](Get-WinGetPubField $_ 'state'), 'open', [StringComparison]::Ordinal) -or (Test-WinGetPullRequestAffirmativeMerged -Pull $_))
                })
              if ($OwnPrs.Count -gt 0) { $ExistingOwnPr = $OwnPrs[0] }
            }
          }

          if ($ExistingOwnPr) {
            $OwnPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $ExistingOwnPr 'number')
            if ($OwnPrNum -le 0) {
              throw "Reconciled pull request for branch '$($Act['Branch'])' returned an invalid pull request number."
            }
            $OwnStatus = if (Test-WinGetPullRequestAffirmativeMerged -Pull $ExistingOwnPr) { 'AlreadyPublished' } else { 'Submitted' }
            $Act['Status'] = $OwnStatus
            $Act['PullRequestNumber'] = $OwnPrNum
            $Act['PullRequestUrl'] = [string]$ExistingOwnPr.html_url
            $null = $Act.Remove('AdditionsBase64')
            $null = $Act.Remove('Additions')
            $OwnReceipt = [ordered]@{
              TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = $RecVer
              Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = [string]$Act['ContentHash']
              PlanHash = [string]$Act['PlanHash']; Deletions = $SavedDeletions; ActionShape = [string]$Act['Shape']
              Branch = [string]$Act['Branch']; BaseCommit = [string]$Act['BaseSha']; Commit = $EffectiveCommitSha
              PullRequestNumber = $OwnPrNum; PullRequestUrl = [string]$ExistingOwnPr.html_url
              Status = $OwnStatus; SourceVersion = [string]$Plan['SourceVersion']; SnapshotId = $Plan['SnapshotId']
            }
            $OwnLiveTitle = [string](Get-WinGetPubField $ExistingOwnPr 'title')
            $OwnTitle = if (-not [string]::IsNullOrWhiteSpace($OwnLiveTitle)) { $OwnLiveTitle.Trim() } elseif (-not [string]::IsNullOrWhiteSpace([string]$Act['Message'])) { ([string]$Act['Message']).Trim() } else { '' }
            if (-not [string]::IsNullOrWhiteSpace($OwnTitle)) { $OwnReceipt['PullRequestTitle'] = $OwnTitle }
            $CanRemovePlan = (@($Plan['Actions'] | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0) -and (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $Plan))
            Save-WinGetPublicationStateAtomically -Task $Owner -Receipt $OwnReceipt -PlanKey $PlanKey -PendingPlan $(if (-not $CanRemovePlan) { $Plan }) -RemovePendingPlan:$CanRemovePlan
            $OwnerResults = Get-WinGetPubField $Owner 'PublicationResults'
            if ($null -ne $OwnerResults -and $Act['Shape'] -cne 'Remove') {
              $OwnerResults.Add($OwnReceipt)
            }
            continue
          }

          if ($ScopedBranchPrs.Count -gt 0) {
            # Precedence 2: any other open PR on the same writer+branch+baseRef must fail closed (never retire or duplicate active PR work).
            $OtherOpenBranchPrs = @($ScopedBranchPrs | Where-Object {
                [string]::Equals([string](Get-WinGetPubField $_ 'state'), 'open', [StringComparison]::Ordinal)
              })
            if ($OtherOpenBranchPrs.Count -gt 0) {
              $FirstOpenPr = $OtherOpenBranchPrs[0]
              $FirstOpenNum = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $FirstOpenPr 'number') -MaxLength 16
              $FirstOpenSha = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField (Get-WinGetPubField $FirstOpenPr 'head') 'sha') -MaxLength 64
              throw "Branch '$($Act['Branch'])' has open pull request #$FirstOpenNum at head '$FirstOpenSha' that differs from the planned commit; retaining pending plan."
            }

            # Precedence 3: single unambiguous affirmatively merged PR on the exact writer+branch+baseRef with advanced head (e.g., fixup commit before merge).
            $MergedBranchPrs = @($ScopedBranchPrs | Where-Object { Test-WinGetPullRequestAffirmativeMerged -Pull $_ })
            if ($MergedBranchPrs.Count -gt 1) {
              throw "Branch '$($Act['Branch'])' has multiple merged pull requests; retaining pending plan to avoid ambiguous attribution."
            }
            if ($MergedBranchPrs.Count -eq 1) {
              $MergedPr = $MergedBranchPrs[0]
              $MergedPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $MergedPr 'number')
              if ($MergedPrNum -le 0) {
                throw "Merged pull request for branch '$($Act['Branch'])' returned an invalid pull request number."
              }
              $MergedHeadObj = Get-WinGetPubField $MergedPr 'head'
              $MergedHeadSha = [string](Get-WinGetPubField $MergedHeadObj 'sha')
              $MergedHeadRef = [string](Get-WinGetPubField $MergedHeadObj 'ref')
              $MergedBaseObj = Get-WinGetPubField $MergedPr 'base'
              $MergedBaseRef = [string](Get-WinGetPubField $MergedBaseObj 'ref')
              $MergedBaseRepoId = [long]((Get-WinGetPubField (Get-WinGetPubField $MergedBaseObj 'repo') 'id') ?? 0L)
              if ($MergedHeadSha -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z' -or
                -not [string]::Equals($MergedHeadRef, [string]$Act['Branch'], [StringComparison]::Ordinal) -or
                -not [string]::Equals($MergedBaseRef, $BaseRef, [StringComparison]::Ordinal) -or
                $MergedBaseRepoId -ne [long]$Target.RepositoryId) {
                throw "Merged pull request #$MergedPrNum for branch '$($Act['Branch'])' has incomplete or mismatched coordinates; retaining pending plan."
              }
              $IntentSatisfied = Test-WinGetBranchMergedIntentSatisfied `
                -Publication $Publication -Destination $Destination -BaseRef $BaseRef -ManifestRoot ([string]$Target.ManifestPath) `
                -Identifier $Identifier -TargetVersion $RecVer -ActionRecord $Act -SavedChanges $SavedChanges -SavedDeletions $SavedDeletions
              if (-not $IntentSatisfied) {
                throw "Merged pull request #$MergedPrNum for branch '$($Act['Branch'])' (head '$MergedHeadSha') could not be verified against current destination state for '$Identifier/$RecVer'; retaining pending plan."
              }
              $Act['Commit'] = $MergedHeadSha
              $Act['Status'] = 'AlreadyPublished'
              $Act['PullRequestNumber'] = $MergedPrNum
              $Act['PullRequestUrl'] = [string]$MergedPr.html_url
              $null = $Act.Remove('AdditionsBase64')
              $null = $Act.Remove('Additions')
              $MergedReceipt = [ordered]@{
                TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = $RecVer
                Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = [string]$Act['ContentHash']
                PlanHash = [string]$Act['PlanHash']; Deletions = $SavedDeletions; ActionShape = [string]$Act['Shape']
                Branch = [string]$Act['Branch']; BaseCommit = [string]$Act['BaseSha']; Commit = $MergedHeadSha
                PullRequestNumber = $MergedPrNum; PullRequestUrl = [string]$MergedPr.html_url
                Status = 'AlreadyPublished'; SourceVersion = [string]$Plan['SourceVersion']; SnapshotId = $Plan['SnapshotId']
              }
              $MergedLiveTitle = [string](Get-WinGetPubField $MergedPr 'title')
              $MergedTitle = if (-not [string]::IsNullOrWhiteSpace($MergedLiveTitle)) { $MergedLiveTitle.Trim() } elseif (-not [string]::IsNullOrWhiteSpace([string]$Act['Message'])) { ([string]$Act['Message']).Trim() } else { '' }
              if (-not [string]::IsNullOrWhiteSpace($MergedTitle)) { $MergedReceipt['PullRequestTitle'] = $MergedTitle }
              $CanRemovePlan = (@($Plan['Actions'] | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0) -and (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $Plan))
              Save-WinGetPublicationStateAtomically -Task $Owner -Receipt $MergedReceipt -PlanKey $PlanKey -PendingPlan $(if (-not $CanRemovePlan) { $Plan }) -RemovePendingPlan:$CanRemovePlan
              $OwnerResults = Get-WinGetPubField $Owner 'PublicationResults'
              if ($null -ne $OwnerResults -and $Act['Shape'] -cne 'Remove') {
                $OwnerResults.Add($MergedReceipt)
              }
              continue
            }

            # Precedence 4: exact-commit PR closed affirmatively without merge (never re-open a closed PR for the same commit).
            if ($EffectiveCommitSha) {
              $ExactClosedPrs = @($ScopedBranchPrs | Where-Object {
                  [string]::Equals([string](Get-WinGetPubField (Get-WinGetPubField $_ 'head') 'sha'), $EffectiveCommitSha, [StringComparison]::Ordinal) -and
                  [string]::Equals([string](Get-WinGetPubField $_ 'state'), 'closed', [StringComparison]::Ordinal)
                })
              if ($ExactClosedPrs.Count -gt 0) {
                $VerifiedClosedNum = 0
                foreach ($ClosedCandidate in $ExactClosedPrs) {
                  $CandNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $ClosedCandidate 'number')
                  if ($CandNum -le 0) {
                    throw "Closed pull request for branch '$($Act['Branch'])' returned an invalid pull request number."
                  }
                  if (-not $Publication.PullRequest.PSObject.Methods['GetPullRequest']) {
                    throw "Could not verify authoritative closure state for pull request #$CandNum on branch '$($Act['Branch'])': GetPullRequest is unavailable; retaining pending plan."
                  }
                  $AuthoritativeClosed = $Publication.PullRequest.GetPullRequest($CandNum)
                  if ($null -eq $AuthoritativeClosed) {
                    throw "Could not verify authoritative closure state for pull request #$CandNum on branch '$($Act['Branch'])'; retaining pending plan."
                  }
                  $AuthNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $AuthoritativeClosed 'number')
                  $AuthHead = Get-WinGetPubField $AuthoritativeClosed 'head'
                  $AuthHeadRepo = Get-WinGetPubField $AuthHead 'repo'
                  $AuthBase = Get-WinGetPubField $AuthoritativeClosed 'base'
                  $AuthBaseRepo = Get-WinGetPubField $AuthBase 'repo'
                  $AuthBaseRepoId = [long]((Get-WinGetPubField $AuthBaseRepo 'id') ?? 0L)
                  $AuthHeadRef = [string](Get-WinGetPubField $AuthHead 'ref')
                  $AuthBaseRef = [string](Get-WinGetPubField $AuthBase 'ref')
                  $AuthCoordsOk = (
                    $AuthNum -eq $CandNum -and
                    [long]((Get-WinGetPubField $AuthHeadRepo 'id') ?? 0L) -eq [long]$Writer.RepositoryId -and
                    [string]::Equals([string](Get-WinGetPubField $AuthHead 'sha'), $EffectiveCommitSha, [StringComparison]::Ordinal) -and
                    [string]::Equals($AuthHeadRef, [string]$Act['Branch'], [StringComparison]::Ordinal) -and
                    [string]::Equals($AuthBaseRef, $BaseRef, [StringComparison]::Ordinal) -and
                    $AuthBaseRepoId -eq [long]$Target.RepositoryId
                  )
                  if (-not $AuthCoordsOk -or -not (Test-WinGetPullRequestAffirmativeUnmergedClosed -Pull $AuthoritativeClosed)) {
                    throw "Closed pull request #$CandNum for branch '$($Act['Branch'])' lacks authoritative unmerged closure evidence; retaining pending plan."
                  }
                  $VerifiedClosedNum = $CandNum
                }
                if ($VerifiedClosedNum -gt 0) {
                  $RemainingUnsettledCount = @($Plan['Actions'] | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count
                  if ($Act['Shape'] -ceq 'Remove' -and $RemainingUnsettledCount -gt 1) {
                    throw "Standalone removal pull request #$VerifiedClosedNum for '$Identifier/$RecVer' was closed without merge while other removal actions remain; retaining pending plan."
                  }
                  $RetireFilter = [ordered]@{
                    BindingKey        = $BKey
                    PackageIdentifier = $Identifier
                    PackageVersion    = $RecVer
                    SnapshotId        = $Plan['SnapshotId']
                    PlanHash          = [string]$Act['PlanHash']
                    Branch            = [string]$Act['Branch']
                  }
                  Save-WinGetPublicationStateAtomically -Task $Owner -PlanKey $PlanKey -RemovePendingPlan -RetireUnfinishedReceiptFilter $RetireFilter
                  $ShortRetKey = Format-WinGetDiagnosticToken -Value $PlanKey -MaxLength 12
                  $SafeRetId = Format-WinGetDiagnosticToken -Value $Identifier -MaxLength 128
                  $SafeRetVer = Format-WinGetDiagnosticToken -Value $RecVer -MaxLength 64
                  $SafeRetSnap = Format-WinGetDiagnosticToken -Value $Plan['SnapshotId'] -MaxLength 32
                  $null = & $Logger "Retiring pending publication plan '$ShortRetKey' for '$SafeRetId' $SafeRetVer (snapshot $SafeRetSnap): pull request #$VerifiedClosedNum for commit '$EffectiveCommitSha' on branch '$($Act['Branch'])' was closed without merge." 'Info'
                  $PlanSuperseded = $true
                  break
                }
              }
            }
          }

          # Standalone Remove with an already-committed branch awaiting its PR: verify the saved deletion set
          # still matches current upstream files so merging the PR can never leave an orphan locale behind!
          if ($Act['Shape'] -ceq 'Remove' -and $EffectiveCommitSha -and $Publication.Config.Mode -ceq 'PullRequest') {
            $CurCheckHead = $Destination.GetHead($BaseRef)
            $LiveRemFiles = [string[]]@($Destination.ReadVersionFiles($Identifier, [string]$Act['RemoveVersion'], $CurCheckHead.Sha))
            if ($LiveRemFiles.Count -eq 0) {
              $Act['Status'] = 'Unchanged'
              $UnchangedRec = [ordered]@{
                TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = [string]$Act['RemoveVersion']
                Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = ''
                PlanHash = [string]$Act['PlanHash']; Deletions = [string[]]@($Act['Deletions']); ActionShape = 'Remove'
                Status = 'Unchanged'; SourceVersion = [string]$Plan['SourceVersion']; SnapshotId = $Plan['SnapshotId']
              }
              $CanRemovePlan = (@($Plan['Actions'] | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0) -and (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $Plan))
              Save-WinGetPublicationStateAtomically -Task $Owner -Receipt $UnchangedRec -PlanKey $PlanKey -PendingPlan $(if (-not $CanRemovePlan) { $Plan }) -RemovePendingPlan:$CanRemovePlan
              continue
            }
            $SavedRemSet = [Collections.Generic.HashSet[string]]::new([string[]]@($SavedDeletions), [StringComparer]::Ordinal)
            $LiveRemSet = [Collections.Generic.HashSet[string]]::new([string[]]@($LiveRemFiles), [StringComparer]::Ordinal)
            if (-not $SavedRemSet.SetEquals($LiveRemSet)) {
              throw "Committed removal branch '$($Act['Branch'])' deletion set no longer matches current upstream files for '$Identifier/$($Act['RemoveVersion'])'; retaining pending plan for reconciliation."
            }
          }

          # Standalone Remove in Prepared without an already-landed commit: propagate ReadVersionFiles failures!
          if ($Act['Shape'] -ceq 'Remove' -and $Act['Status'] -ceq 'Prepared' -and -not $EffectiveCommitSha) {
            $CheckSha = if ($Publication.Config.Mode -ceq 'Commit') { [string]$Act['BaseSha'] } else { ($Destination.GetHead($BaseRef)).Sha }
            $CurrentRemFiles = [string[]]@($Destination.ReadVersionFiles($Identifier, [string]$Act['RemoveVersion'], $CheckSha))
            if ($CurrentRemFiles.Count -eq 0) {
              $Act['Status'] = 'Unchanged'
              $UnchangedRec = [ordered]@{
                TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = [string]$Act['RemoveVersion']
                Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = ''
                PlanHash = [string]$Act['PlanHash']; Deletions = [string[]]@($Act['Deletions']); ActionShape = 'Remove'
                Status = 'Unchanged'; SourceVersion = [string]$Plan['SourceVersion']; SnapshotId = $Plan['SnapshotId']
              }
              $CanRemovePlan = (@($Plan['Actions'] | Where-Object { -not (Test-WinGetPublicationSettledStatus -Status $_['Status']) }).Count -eq 0) -and (-not (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $Plan))
              Save-WinGetPublicationStateAtomically -Task $Owner -Receipt $UnchangedRec -PlanKey $PlanKey -PendingPlan $(if (-not $CanRemovePlan) { $Plan }) -RemovePendingPlan:$CanRemovePlan
              continue
            }
            # In PullRequest mode only, refresh BaseSha/Deletions ONLY when branch absence is confirmed via
            # structured HTTP 404 or explicit ref-not-found text (never matching a version number like 2.0.404.0!).
            # Keep divergence check outside the lookup catch, and if the existing branch's deletion set is stale
            # (e.g., upstream added a locale), reject instead of leaving an orphan locale!
            if ($Publication.Config.Mode -ceq 'PullRequest' -and $Publication.Writer.PSObject.Methods['GetHead']) {
              $BranchConfirmedAbsent = $false
              $BranchHead = $null
              try {
                $BranchHead = $Publication.Writer.GetHead([string]$Act['Branch'])
              } catch {
                $LookupErr = $_
                if (Test-WinGetHttpNotFoundError -ErrorRecord $LookupErr) {
                  $BranchConfirmedAbsent = $true
                } else {
                  throw $LookupErr
                }
              }
              if (-not $BranchConfirmedAbsent) {
                if ($BranchHead -and -not [string]::Equals([string]$BranchHead.Sha, [string]$Act['BaseSha'], [StringComparison]::Ordinal)) {
                  throw "Removal branch '$($Act['Branch'])' already exists at unexpected commit '$($BranchHead.Sha)'."
                }
                $SavedSet = [Collections.Generic.HashSet[string]]::new([string[]]@($SavedDeletions), [StringComparer]::Ordinal)
                $CurrentSet = [Collections.Generic.HashSet[string]]::new([string[]]@($CurrentRemFiles), [StringComparer]::Ordinal)
                if (-not $SavedSet.SetEquals($CurrentSet)) {
                  throw "Removal branch '$($Act['Branch'])' deletion set no longer matches current upstream files for '$Identifier/$($Act['RemoveVersion'])'; retaining pending plan for reconciliation."
                }
              } else {
                $NewRemPlanHash = Get-WinGetPublicationPlanHash -ContentHash '' -Deletions $CurrentRemFiles
                $Act['BaseSha'] = $CheckSha
                $Act['Deletions'] = $CurrentRemFiles
                $Act['PlanHash'] = $NewRemPlanHash
                Save-WinGetPendingPublicationPlan -Task $Owner -PlanKey $PlanKey -Plan $Plan
              }
            } elseif ($Publication.Config.Mode -ceq 'Commit' -and -not (Test-ObjectValueEqual $CurrentRemFiles $SavedDeletions)) {
              $Act['Deletions'] = $CurrentRemFiles
              $Act['PlanHash'] = Get-WinGetPublicationPlanHash -ContentHash '' -Deletions $CurrentRemFiles
              Save-WinGetPendingPublicationPlan -Task $Owner -PlanKey $PlanKey -Plan $Plan
            }
          }

          # Require a clean candidate-version PR conflict check (blocking AND ALL overlapping self PRs, including across rename reference deletions!)
          # Any positively reconciled PR for our own writer+branch+SHA already settled and continued above, so do NOT exclude by branch name here.
          if ($Publication.Config.Mode -ceq 'PullRequest') {
            $OpenPrs = Get-WinGetPublicationOpenPullRequests -Publication $Publication -Identifier $Identifier -Logger $Logger -CandidateVersion $RecVer -FailOnSearchError:$true
            $ActPrefix = (Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -PackageVersion $RecVer -RootPath $Target.ManifestPath) + '/'
            $ActDelSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Act['Deletions'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }), [StringComparer]::Ordinal)
            $CombinedBlockers = [Collections.Generic.List[object]]::new()
            $CombinedSelf = [Collections.Generic.List[object]]::new()
            $SeenPrNums = [Collections.Generic.HashSet[int]]::new()
            foreach ($P in @($OpenPrs.BlockingPullRequests)) {
              $PNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $P 'number')
              if ($PNum -le 0) { throw "Pending publication recovery for '$Identifier/$RecVer' encountered a blocking pull request with invalid number." }
              if ($SeenPrNums.Add($PNum)) { $CombinedBlockers.Add($P) }
            }
            foreach ($P in @($OpenPrs.SelfPullRequests)) {
              $PNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $P 'number')
              if ($PNum -le 0) { throw "Pending publication recovery for '$Identifier/$RecVer' encountered a self pull request with invalid number." }
              if ($SeenPrNums.Add($PNum)) { $CombinedSelf.Add($P) }
            }
            $ExtraSearchIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $PlanRefId = [string]$Plan['ReferenceIdentifier']
            if (-not [string]::IsNullOrWhiteSpace($PlanRefId) -and $PlanRefId -cne $Identifier -and $ActDelSet.Count -gt 0) {
              $null = $ExtraSearchIds.Add($PlanRefId)
            }
            if ($ActDelSet.Count -gt 0) {
              $TargetRootNorm = ([string]$Target.ManifestPath).Replace('\', '/').Trim('/')
              foreach ($DelPath in $ActDelSet) {
                $RelPath = $DelPath.Replace('\', '/').TrimStart('/')
                if (-not [string]::IsNullOrWhiteSpace($TargetRootNorm)) {
                  if (-not $RelPath.StartsWith("$TargetRootNorm/", [StringComparison]::Ordinal)) {
                    throw "Pending publication recovery for '$Identifier/$RecVer' deletes path '$DelPath' outside manifest root '$TargetRootNorm'; retaining plan."
                  }
                  $RelPath = $RelPath.Substring($TargetRootNorm.Length + 1)
                }
                $Segs = $RelPath.Split('/')
                # Layout: <initial>/<Publisher>/<PkgPart...>/<Version>/<Filename> -> minimum 5 segments (at least 2 ID parts)
                $DerivedId = $null
                if ($Segs.Count -ge 5) {
                  $CandId = ($Segs[1..($Segs.Count - 3)] -join '.')
                  $CandVer = $Segs[$Segs.Count - 2]
                  $CandFile = $Segs[$Segs.Count - 1]
                  try {
                    $ExpectedDir = Get-WinGetGitHubPackagePath -PackageIdentifier $CandId -PackageVersion $CandVer -RootPath $TargetRootNorm
                    $ExpectedFileRe = '\A' + [regex]::Escape($CandId) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z'
                    if ($DelPath -ceq "$ExpectedDir/$CandFile" -and $CandFile -cmatch $ExpectedFileRe) {
                      $DerivedId = $CandId
                    }
                  } catch { $DerivedId = $null }
                }
                if ([string]::IsNullOrWhiteSpace($DerivedId)) {
                  throw "Pending publication recovery for '$Identifier/$RecVer' deletes path '$DelPath' whose owning package identifier cannot be verified; retaining plan."
                }
                if ($DerivedId -cne $Identifier) {
                  $null = $ExtraSearchIds.Add($DerivedId)
                }
              }
            }
            foreach ($ExtraId in $ExtraSearchIds) {
              $RefOpenPrs = Get-WinGetPublicationOpenPullRequests -Publication $Publication -Identifier $ExtraId -Logger $Logger -FailOnSearchError:$true
              foreach ($P in @($RefOpenPrs.BlockingPullRequests)) {
                $PNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $P 'number')
                if ($PNum -le 0) { throw "Pending publication recovery for '$Identifier/$RecVer' encountered a reference blocking pull request with invalid number." }
                if (-not $SeenPrNums.Add($PNum)) { continue }
                if (@($P.Files | Where-Object {
                      $Fn = [string](Get-WinGetPubField $_ 'filename')
                      $Pn = [string](Get-WinGetPubField $_ 'previous_filename')
                      (-not [string]::IsNullOrWhiteSpace($Fn) -and $ActDelSet.Contains($Fn)) -or
                      (-not [string]::IsNullOrWhiteSpace($Pn) -and $ActDelSet.Contains($Pn))
                    }).Count -gt 0) {
                  $CombinedBlockers.Add($P)
                }
              }
              foreach ($P in @($RefOpenPrs.SelfPullRequests)) {
                $PNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $P 'number')
                if ($PNum -le 0) { throw "Pending publication recovery for '$Identifier/$RecVer' encountered a reference self pull request with invalid number." }
                if ($SeenPrNums.Add($PNum)) { $CombinedSelf.Add($P) }
              }
            }
            $SavedRefPr = if ($Act['Shape'] -cne 'Remove' -and (Test-WinGetPubKey $Plan 'ReferencePullRequest')) { $Plan['ReferencePullRequest'] } else { $null }
            $VerifiedRefNum = 0
            if ($null -ne $SavedRefPr) {
              $SavedRefNum = if ($SavedRefPr -is [Collections.IDictionary]) { ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $SavedRefPr 'Number') } else { 0 }
              $SavedRefSha = if ($SavedRefPr -is [Collections.IDictionary]) { [string](Get-WinGetPubField $SavedRefPr 'HeadSha') } else { '' }
              if ($SavedRefNum -le 0 -or [string]::IsNullOrWhiteSpace($SavedRefSha)) {
                throw "Saved reference pull request metadata for '$Identifier/$RecVer' is incomplete; retaining pending plan."
              }
              $LiveSavedRef = $Publication.PullRequest.GetPullRequest($SavedRefNum)
              $LiveSavedRefNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $LiveSavedRef 'number')
              $SavedRefKind = if ($SavedRefPr -is [Collections.IDictionary]) { [string](Get-WinGetPubField $SavedRefPr 'SourceKind') } else { '' }
              $SavedRefHeadBranch = if ($SavedRefPr -is [Collections.IDictionary]) { [string](Get-WinGetPubField $SavedRefPr 'HeadBranch') } else { '' }
              $SavedRefHeadRepoId = if ($SavedRefPr -is [Collections.IDictionary]) { [long]((Get-WinGetPubField $SavedRefPr 'HeadRepositoryId') ?? 0L) } else { 0L }
              $RefCoordsOk = (
                $null -ne $LiveSavedRef -and
                $LiveSavedRefNum -gt 0 -and
                $LiveSavedRefNum -eq $SavedRefNum -and
                $LiveSavedRef.state -ceq 'open' -and
                $null -ne $LiveSavedRef.base -and [string]::Equals([string]$LiveSavedRef.base.ref, $BaseRef, [StringComparison]::Ordinal) -and
                $null -ne $LiveSavedRef.base.repo -and [long]$LiveSavedRef.base.repo.id -eq [long]$Target.RepositoryId
              )
              $RefValid = $false
              if ($RefCoordsOk -and [string]::Equals($SavedRefKind, 'WriterBranch', [StringComparison]::Ordinal)) {
                $RefBranchOk = (
                  -not [string]::IsNullOrWhiteSpace($SavedRefHeadBranch) -and
                  $SavedRefHeadRepoId -eq [long]$Writer.RepositoryId -and
                  $null -ne $LiveSavedRef.head -and
                  [string]::Equals([string]$LiveSavedRef.head.ref, $SavedRefHeadBranch, [StringComparison]::Ordinal) -and
                  $null -ne $LiveSavedRef.head.repo -and
                  [long]$LiveSavedRef.head.repo.id -eq [long]$Writer.RepositoryId
                )
                if ($RefBranchOk) {
                  $LiveSavedBranchHead = Resolve-WinGetOwnedOpenPullRequestHead -Publication $Publication -Pull $LiveSavedRef -Branch $SavedRefHeadBranch -PrNumber $SavedRefNum
                  $RefValid = [string]::Equals([string]$LiveSavedBranchHead.HeadSha, $SavedRefSha, [StringComparison]::Ordinal)
                }
              } elseif ($RefCoordsOk) {
                $RefValid = ($null -ne $LiveSavedRef.head -and [string]::Equals([string]$LiveSavedRef.head.sha, $SavedRefSha, [StringComparison]::Ordinal))
              }
              if (-not $RefValid) {
                throw "Saved reference pull request #$SavedRefNum is no longer open at expected head '$SavedRefSha' and base '$BaseRef' for '$Identifier/$RecVer'; retaining pending plan."
              }
              $VerifiedRefNum = $SavedRefNum
            }
            $EffectiveBlockers = @($CombinedBlockers | Where-Object { $VerifiedRefNum -le 0 -or (ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $_ 'number')) -ne $VerifiedRefNum })
            if ($EffectiveBlockers.Count -gt 0) {
              throw "Pending publication recovery for '$Identifier/$RecVer' is blocked by open pull request(s): #$($EffectiveBlockers.number -join ', #')."
            }
            $ConflictingSelfPrs = [Collections.Generic.List[object]]::new()
            foreach ($SelfPr in @($CombinedSelf)) {
              $SelfPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $SelfPr 'number')
              if ($VerifiedRefNum -gt 0 -and $SelfPrNum -eq $VerifiedRefNum) { continue }
              $SelfHead = Get-WinGetPubField $SelfPr 'head'
              $SelfHeadRepo = if ($null -ne $SelfHead) { Get-WinGetPubField $SelfHead 'repo' } else { $null }
              $SelfMatchesWriter = ($null -ne $SelfHeadRepo -and [string](Get-WinGetPubField $SelfHeadRepo 'id') -ceq [string]$Writer.RepositoryId)
              if ($SelfMatchesWriter -and $null -ne $Publication.Writer -and $Publication.Writer.PSObject.Methods['GetHead']) {
                $SelfBranch = [string](Get-WinGetPubField $SelfHead 'ref')
                $LiveSelfPrHead = Resolve-WinGetOwnedOpenPullRequestHead -Publication $Publication -Pull $SelfPr -Branch $SelfBranch -PrNumber $SelfPrNum
                if (-not [string]::Equals([string]$LiveSelfPrHead.HeadSha, [string]$LiveSelfPrHead.PullHeadSha, [StringComparison]::Ordinal)) {
                  throw "Open self pull request #$SelfPrNum view head '$($LiveSelfPrHead.PullHeadSha)' lags behind live writer branch '$SelfBranch' head '$($LiveSelfPrHead.HeadSha)'; cannot verify conflicts for '$Identifier/$RecVer'."
                }
              }
              if (Test-WinGetPullRequestOverlapsPaths -PullRequest $SelfPr -VersionPrefix $ActPrefix -DeletionSet $ActDelSet) {
                $ConflictingSelfPrs.Add($SelfPr)
              }
            }
            if ($ConflictingSelfPrs.Count -gt 0) {
              throw "Pending publication recovery for '$Identifier/$RecVer' conflicts with open self pull request(s): #$($ConflictingSelfPrs.number -join ', #')."
            }
          }

          $ActReceipt = [ordered]@{
            TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = $RecVer
            Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = [string]$Act['ContentHash']
            PlanHash = [string]$Act['PlanHash']; Deletions = [string[]]@($Act['Deletions']); ActionShape = [string]$Act['Shape']
            Branch = [string]$Act['Branch']; BaseCommit = [string]$Act['BaseSha']; Commit = $Act['Commit']
            Status = [string]$Act['Status']; SourceVersion = [string]$Plan['SourceVersion']; SnapshotId = $Plan['SnapshotId']
          }
          $Settled = Invoke-WinGetBranchPlanAction `
            -Publication $Publication -Task $Owner -Writer $Writer -Target $Target -BaseRef $BaseRef `
            -ActionRecord $Act -Receipt $ActReceipt -PlanKey $PlanKey -PendingPlan $Plan `
            -Logger $Logger -PersistReceipt
          if ($Publication.Config.Mode -ceq 'Commit' -and -not [string]::IsNullOrWhiteSpace([string]$Settled.Commit)) {
            $LastCommittedSha = [string]$Settled.Commit
          }
          $OwnerResults = Get-WinGetPubField $Owner 'PublicationResults'
          if ($null -ne $OwnerResults -and $Act['Shape'] -cne 'Remove') {
            $OwnerResults.Add($Settled)
          }
        }
      } catch {
        $PlanComplete = $false
        $ShortKey = Format-WinGetDiagnosticToken -Value $PlanKey -MaxLength 12
        $SafeId = Format-WinGetDiagnosticToken -Value $Identifier -MaxLength 128
        $PlanVer = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Plan 'PackageVersion') -MaxLength 64
        $SnapLabel = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Plan 'SnapshotId') -MaxLength 32
        $ActIdxLabel = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Act 'ActionIndex') -MaxLength 16 -Fallback '?'
        $ActStatusLabel = Format-WinGetDiagnosticToken -Value (Get-WinGetPubField $Act 'Status') -MaxLength 32
        $RawLogPr = Get-WinGetPubField $Act 'PullRequestNumber'
        $PrSuffix = if ($null -ne $RawLogPr -and -not [string]::IsNullOrWhiteSpace([string]$RawLogPr)) { ", PR #$(Format-WinGetDiagnosticToken -Value $RawLogPr -MaxLength 16)" } else { '' }
        $SafeReason = Format-WinGetDiagnosticToken -Value (Format-WinGetSanitizedCredentialError -ErrorRecord $_ -Token $null) -MaxLength 320
        $null = & $Logger "Failed to resume publication for '$SafeId' $PlanVer (plan $ShortKey, snapshot $SnapLabel, action #$ActIdxLabel$PrSuffix, $ActStatusLabel): $SafeReason" 'Warning'
        break
      }
    }
    if ($PlanComplete -and -not $PlanSuperseded) {
      $CrossLinkFinished = $true
      if (Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $Publication -PendingPlan $Plan) {
        $CrossLinkFinished = [bool](Update-WinGetRollbackPullRequestCrossLink -Publication $Publication -PendingPlan $Plan -Logger $Logger)
      }
      if ($CrossLinkFinished) {
        Remove-WinGetPendingPublicationPlan -Task $Owner -PlanKey $PlanKey
      } else {
        Save-WinGetPendingPublicationPlan -Task $Owner -PlanKey $PlanKey -Plan $Plan
      }
    }
  }
}

function Get-WinGetPublicationBinding {
  <#
  .SYNOPSIS
    Capture an immutable publication route for deferred task metadata.
  .PARAMETER Publication
    Bound service. Credentials and local filesystem paths are never persisted.
  .OUTPUTS
    Detached publication identity, writer, destination and base ref.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param ([Parameter(Mandatory)]$Publication)
  $Writer = $Publication.Writer.GetIdentity()
  $Target = if ($Publication.Config.Mode -ceq 'PullRequest') { $Publication.PullRequest.GetIdentity() } else { $Writer }
  [ordered]@{
    TargetId = $Publication.Id; Mode = $Publication.Config.Mode
    Writer      = ConvertTo-PublicationReceiptIdentity $Writer
    Destination = ConvertTo-PublicationReceiptIdentity $Target
    BaseRef     = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Config.Branch } else { $Publication.Config.BaseRef }
  }
}

function Complete-WinGetPublicationPullRequest {
  param (
    $Publication,
    [Collections.IDictionary]$Receipt,
    [string]$Title = "$($Receipt.PackageIdentifier) version $($Receipt.PackageVersion)",
    [AllowEmptyString()][string]$Body = "Update $($Receipt.PackageIdentifier) to $($Receipt.PackageVersion).",
    [switch]$VerbatimSaved
  )

  Assert-WinGetPublicationPullRequestBodyLength -Body $Body -Publication $Publication -VerbatimSaved:$VerbatimSaved
  $Writer = $Receipt.Writer
  # Keep the branch on ambiguous PR failures so the next attempt can reconcile it.
  $PullRequest = $Publication.PullRequest.OpenPullRequest(@{
      Title = $Title; Body = $Body
      HeadOwner = $Writer.Owner; HeadRepository = $Writer.Repository; HeadBranch = $Receipt.Branch; HeadSha = $Receipt.Commit; BaseRef = $Receipt.BaseRef
    })
  $OpenedPrNum = ConvertTo-WinGetPositivePullRequestNumber -Value (Get-WinGetPubField $PullRequest 'number')
  if ($OpenedPrNum -le 0) {
    throw "Opened pull request for '$($Receipt.PackageIdentifier)/$($Receipt.PackageVersion)' returned an invalid pull request number."
  }
  $Receipt.PullRequestNumber = $OpenedPrNum
  $Receipt.PullRequestUrl = $PullRequest.html_url
  $OpenedLiveTitle = [string](Get-WinGetPubField $PullRequest 'title')
  $OpenedTitle = if (-not [string]::IsNullOrWhiteSpace($OpenedLiveTitle)) { $OpenedLiveTitle.Trim() } elseif (-not [string]::IsNullOrWhiteSpace($Title)) { $Title.Trim() } else { '' }
  if (-not [string]::IsNullOrWhiteSpace($OpenedTitle)) { $Receipt.PullRequestTitle = $OpenedTitle }
  $Receipt.Status = if (Test-WinGetPullRequestAffirmativeMerged -Pull $PullRequest) { 'AlreadyPublished' } else { 'Submitted' }
  return $Receipt
}

function Get-WinGetPublicationReceiptKey {
  param ([Collections.IDictionary]$Receipt)
  $Identity = ConvertTo-Json -InputObject @($Receipt.Mode, $Receipt.Writer.Kind, $Receipt.Writer.RepositoryId, $Receipt.Writer.ManifestPath, $Receipt.Destination.Kind, $Receipt.Destination.RepositoryId, $Receipt.Destination.ManifestPath, $Receipt.BaseRef, $Receipt.PackageIdentifier, $Receipt.PackageVersion, $Receipt.ContentHash, $Receipt['PlanHash'], $Receipt['SnapshotId']) -Compress
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Identity))).ToLowerInvariant()
}

function Get-WinGetPublicationReceipt {
  param ($Task, [Collections.IDictionary]$Receipt)
  $Owner = Resolve-WinGetPublicationStateOwner -Task $Task
  if ($null -eq $Owner) { return }
  $Data = Get-DumplingsTaskData -Context $Owner
  if ((Test-WinGetPubKey $Data 'Publications') -and $Data['Publications'] -is [Collections.IDictionary]) {
    $Key = Get-WinGetPublicationReceiptKey $Receipt
    if (Test-WinGetPubKey $Data['Publications'] $Key) { return $Data['Publications'][$Key] }
  }
}

function ConvertTo-PublicationReceiptIdentity {
  param ([Collections.IDictionary]$Identity)
  $Saved = [ordered]@{}
  foreach ($Key in 'Kind', 'RepositoryId', 'Owner', 'Repository', 'Ref', 'ManifestPath') {
    if (Test-WinGetPubKey $Identity $Key) { $Saved[$Key] = $Identity[$Key] }
  }
  if ($Saved.Kind -ceq 'Local' -and [string]$Saved.RepositoryId -cnotmatch '\Asha256:[0-9a-f]{64}\z') {
    # A local path identifies a reader in memory, but must not become a host path
    # in committed task data. Keep an opaque fingerprint alongside file hashes.
    $Saved.RepositoryId = 'sha256:' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string]$Saved.RepositoryId))).ToLowerInvariant()
  }
  return $Saved
}

function Save-WinGetPublicationReceipt {
  <#
  .SYNOPSIS
    Persist a target-scoped receipt without embedding manifest content or providers.
  .PARAMETER Task
    The owning StateFormat 2 context (or view referencing StateOwner). Diskless children and
    explicit-state views without a disk-backed owner do not persist.
  .PARAMETER Receipt
    Detached outcome from Invoke-WinGetManifestPublication.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)]$Task, [Parameter(Mandatory)][Collections.IDictionary]$Receipt)

  Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt
}

if (Get-Command -Name Register-DumplingsTaskDeliveryProvider -CommandType Function, Alias -ErrorAction Ignore) {
  Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers @{
    SelectPublications     = {
      param($Publications, $Config)
      Select-WinGetTaskPublications -Publications $Publications -Config $Config
    }
    InvokePublication      = {
      param($Publication, $Task, [bool]$Dry, [string]$OutputPath, [bool]$SkipInstallerAnalysis, $Logger, [bool]$IsRecovery = $false)
      Invoke-WinGetManifestPublication -Publication $Publication -Task $Task -Dry:$Dry -OutputPath $OutputPath -SkipInstallerAnalysis:$SkipInstallerAnalysis -IsRecovery:$IsRecovery -Logger $Logger
    }
    SaveReceipt            = { param($Task, $Receipt) Save-WinGetPublicationReceipt -Task $Task -Receipt $Receipt }
    ResumePublicationPlan  = { param($Context) Resume-DumplingsTaskPublicationPlan -Context $Context }
    GetDestinationClaimKey = {
      param($Kind, $Owner, $Repository, $RepositoryId, $ManifestPath, $PackageIdentifier, $Mode, $Branch)
      Get-WinGetDestinationClaimKey -Kind $Kind -Owner $Owner -Repository $Repository -RepositoryId $RepositoryId -ManifestPath $ManifestPath -PackageIdentifier $PackageIdentifier -Mode $Mode -Branch $Branch
    }
  }
}

Export-ModuleMember -Function Get-WinGetPublicationContentHash, New-WinGetManifestPublicationDefinition, Invoke-WinGetManifestPublication, Resume-DumplingsTaskPublicationPlan, Save-WinGetPublicationReceipt, Get-WinGetPublicationBinding, Update-WinGetPublicationPullRequestBody
