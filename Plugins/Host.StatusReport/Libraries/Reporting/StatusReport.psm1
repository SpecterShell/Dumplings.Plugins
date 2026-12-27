#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

# Collect sanitized per-task outcome details from lifecycle hooks and write a static
# status dashboard (status.json plus a JavaScript-rendered index.html) for the
# whole runner invocation.

Import-Module (Join-Path $PSScriptRoot 'StatusHistory.psm1') -Scope Local -ErrorAction Stop

$Script:StatusReportDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')
$Script:TaskStatusStoreKey = '__DumplingsTaskStatusRecords'
$Script:TaskStatusTerminalKey = '__DumplingsTaskTerminalOutcomes'
$Script:TaskStatusRunKeyKey = '__DumplingsTaskStatusRunKey'
$Script:TaskStatusDefaultLogLimit = [int]$Script:StatusReportDefaults.TaskStatusLogLimit
$Script:TaskStatusDefaultTextLimit = [int]$Script:StatusReportDefaults.TaskStatusTextLimit
$Script:TaskStatusDefaultErrorLimit = [int]$Script:StatusReportDefaults.TaskStatusErrorLimit
$Script:TaskStatusDefaultMaxRecordBytes = [int]$Script:StatusReportDefaults.TaskStatusMaxRecordBytes
$Script:TaskStatusDefaultOutputSubdir = [string]$Script:StatusReportDefaults.OutputSubdirectory

function Get-DumplingsTaskStatusStore {
  <#
  .SYNOPSIS
    Get the process-wide per-task status record store, creating it on first use.
  .PARAMETER Storage
    The process-wide storage shared across worker runspaces. A synchronized
    hashtable is locked while the store is created; plain dictionaries are
    accepted for standalone and test use.
  .OUTPUTS
    A ConcurrentDictionary keyed by task name holding ordered-dictionary records.
  #>
  [CmdletBinding()]
  [OutputType([System.Collections.Concurrent.ConcurrentDictionary[string, System.Collections.IDictionary]])]
  param (
    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$Storage
  )

  if ($Storage -is [hashtable] -and $Storage.IsSynchronized) {
    [System.Threading.Monitor]::Enter($Storage.SyncRoot)
    try {
      if (-not $Storage.ContainsKey($Script:TaskStatusStoreKey)) {
        $Storage[$Script:TaskStatusStoreKey] = [System.Collections.Concurrent.ConcurrentDictionary[string, System.Collections.IDictionary]]::new([System.StringComparer]::OrdinalIgnoreCase)
      }
      return $Storage[$Script:TaskStatusStoreKey]
    } finally {
      [System.Threading.Monitor]::Exit($Storage.SyncRoot)
    }
  }

  if (-not $Storage.Contains($Script:TaskStatusStoreKey)) {
    $Storage[$Script:TaskStatusStoreKey] = [System.Collections.Concurrent.ConcurrentDictionary[string, System.Collections.IDictionary]]::new([System.StringComparer]::OrdinalIgnoreCase)
  }
  return $Storage[$Script:TaskStatusStoreKey]
}

function Get-DumplingsTaskTerminalOutcomeStore {
  param ([Parameter(Mandatory)][System.Collections.IDictionary]$Storage)

  if ($Storage -is [hashtable] -and $Storage.IsSynchronized) {
    [System.Threading.Monitor]::Enter($Storage.SyncRoot)
    try {
      if (-not $Storage.ContainsKey($Script:TaskStatusTerminalKey)) {
        $Storage[$Script:TaskStatusTerminalKey] = [System.Collections.Concurrent.ConcurrentDictionary[string, System.Collections.IDictionary]]::new([System.StringComparer]::OrdinalIgnoreCase)
      }
      return $Storage[$Script:TaskStatusTerminalKey]
    } finally {
      [System.Threading.Monitor]::Exit($Storage.SyncRoot)
    }
  }
  if (-not $Storage.Contains($Script:TaskStatusTerminalKey)) {
    $Storage[$Script:TaskStatusTerminalKey] = [System.Collections.Concurrent.ConcurrentDictionary[string, System.Collections.IDictionary]]::new([System.StringComparer]::OrdinalIgnoreCase)
  }
  return $Storage[$Script:TaskStatusTerminalKey]
}

function Get-TaskPropertyValue {
  [CmdletBinding()]
  [OutputType([object])]
  param (
    [object]$Task,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Name
  )

  if ($null -eq $Task) { return $null }
  $Property = $Task.PSObject.Properties[$Name]
  return $null -ne $Property ? $Property.Value : $null
}

function Get-DumplingsTaskErrorCategory {
  <#
  .SYNOPSIS
    Classify a task failure message into a structured category for reporting and triage.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [AllowNull()][string]$ErrorText,
    [AllowNull()][string]$ExplicitCategory
  )

  $AllowedCategories = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($Cat in 'rate-limit', 'timeout', 'network', 'validation', 'source', 'task') { $AllowedCategories[$Cat] = $Cat }
  if (-not [string]::IsNullOrWhiteSpace($ExplicitCategory)) {
    [string]$CanonicalCat = $null
    if ($AllowedCategories.TryGetValue($ExplicitCategory, [ref]$CanonicalCat)) {
      return $CanonicalCat
    }
  }
  if ([string]::IsNullOrWhiteSpace($ErrorText)) { return $null }
  if ($ErrorText -match '(?i)secondary rate limit|rate[- ]limit|cooldown\b.*\bexceeded|exceeded configured wait limit|Too Many Requests|Retry-After|\b(?:HTTP\s+|status code[^0-9]*)429\b') {
    return 'rate-limit'
  }
  if ($ErrorText -match '(?i)\btimed? ?out\b|\btimeout\b|deadline exceeded|TaskCanceledException|operation was canceled due to timeout') {
    return 'timeout'
  }
  if ($ErrorText -match '(?i)connection attempt failed|name or service not known|no such host|host is unknown|\bssl\b|\btls\b|forcibly closed|network|socket|HttpRequestException|\b(?:HTTP\s+|status code[^0-9]*)5\d\d\b|Service Unavailable|Bad Gateway|Gateway Timeout|temporarily unavailable|reset by peer') {
    return 'network'
  }
  if ($ErrorText -match '(?i)without embedded credentials|absolute HTTP\(S\) URL|hash mismatch|signature|manifest|schema|invalid version|rollback|PR check|submission claim|does not match') {
    return 'validation'
  }
  if ($ErrorText -match '(?i)\b(?:HTTP\s+|status code[^0-9]*)(403|404|410|423|451)\b|Not Found|Forbidden|Locked|empty Version|empty InstallerUrl|does not contain Version|does not contain InstallerUrl|non-empty InstallerUrl|ChildUri|no matching|not found in|no releases|no assets') {
    return 'source'
  }
  return 'task'
}

function Get-ReceiptField {
  param (
    [object]$Receipt,
    [string]$Name
  )
  if ($null -eq $Receipt) { return $null }
  if ($Receipt -is [Collections.IDictionary]) {
    if (([Collections.IDictionary]$Receipt).Contains($Name)) { return , ([Collections.IDictionary]$Receipt)[$Name] }
    return $null
  }
  $Prop = $Receipt.PSObject.Properties[$Name]
  if ($null -ne $Prop) { return , $Prop.Value }
  return $null
}

function Test-StatusDictKey {
  param (
    [AllowNull()][object]$Dict,
    [Parameter(Mandatory)][string]$Key
  )
  if ($Dict -isnot [Collections.IDictionary]) { return $false }
  return ([Collections.IDictionary]$Dict).Contains($Key)
}

function Get-StatusDictValue {
  param (
    [AllowNull()][object]$Dict,
    [Parameter(Mandatory)][string]$Key
  )
  if ($Dict -isnot [Collections.IDictionary]) { return $null }
  if (([Collections.IDictionary]$Dict).Contains($Key)) { return , ([Collections.IDictionary]$Dict)[$Key] }
  return $null
}

function Resolve-TaskSubmissionEvidence {
  <#
  .SYNOPSIS
    Extract confirmed submission evidence from WinGet.Publication receipts without guessing from Status flags.
  #>
  param (
    [object]$Task,
    [AllowNull()][string]$Identifier,
    [AllowNull()][string]$PackageVersion
  )

  if ($null -eq $Task) {
    return @{ Submitted = $null; SubmissionStatus = $null }
  }

  $SubmittedStatusSet = [Collections.Generic.HashSet[string]]::new([string[]]@('Submitted', 'UpdatedPullRequest', 'Committed'), [StringComparer]::Ordinal)
  $NotSubmittedStatusSet = [Collections.Generic.HashSet[string]]::new([string[]]@(
      'DryRun', 'Planned', 'Prepared', 'Unchanged', 'AlreadyPublished', 'NoChanges',
      'BlockedByPullRequest', 'ExistingPullRequest', 'ClaimedByAnotherTask',
      'AwaitingTitle', 'AwaitingPullRequest', 'Skipped', 'Failed', 'Missing'
    ), [StringComparer]::Ordinal)

  # Collect declared bound publication target IDs from $Task.Services['publish']
  # (the real ReadOnlyDictionary/IDictionary exposed by Task.Base and TaskEffects)
  # so failed/missing targets are never masked by a partial subset of successful receipts,
  # and explicit publish bindings (including empty arrays) never fall back to stale legacy receipts.
  $ExpectedTargets = [Collections.Generic.List[string]]::new()
  $HasPublishBinding = $false
  $Services = Get-TaskPropertyValue -Task $Task -Name 'Services'
  $PublishBindings = $null
  if ($Services -is [Collections.Generic.IReadOnlyDictionary[string, object]]) {
    [object]$FoundPub = $null
    if ($Services.TryGetValue('publish', [ref]$FoundPub)) {
      $HasPublishBinding = $true
      $PublishBindings = $FoundPub
    }
  } elseif ($Services -is [Collections.IDictionary] -and $Services.Contains('publish')) {
    $HasPublishBinding = $true
    $PublishBindings = $Services['publish']
  }
  if ($null -ne $PublishBindings) {
    $AllBindings = @($PublishBindings | Where-Object { $null -ne $_ })
    $SelectedBindings = [Collections.Generic.List[object]]::new()
    $MissingRootMetadata = $false
    if ($AllBindings.Count -gt 0) {
      $TaskConfig = Get-TaskPropertyValue -Task $Task -Name 'Config'
      $TargetRoot = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('WinGetRootPath') -and -not [string]::IsNullOrWhiteSpace([string]$TaskConfig['WinGetRootPath'])) {
        ([string]$TaskConfig['WinGetRootPath']).Replace('\', '/').Trim('/')
      } else {
        'manifests'
      }
      foreach ($PubBinding in $AllBindings) {
        $PubRoot = $null
        if ($PubBinding.PSObject.Properties['ManifestPath'] -and $null -ne $PubBinding.ManifestPath) {
          $PubRoot = ([string]$PubBinding.ManifestPath).Replace('\', '/').Trim('/')
        } elseif ($PubBinding.PSObject.Properties['Descriptor'] -and $PubBinding.Descriptor -is [Collections.IDictionary] -and $PubBinding.Descriptor.Contains('ManifestPath')) {
          $PubRoot = ([string]$PubBinding.Descriptor['ManifestPath']).Replace('\', '/').Trim('/')
        } elseif ($PubBinding.PSObject.Properties['Writer'] -and $PubBinding.Writer -and $PubBinding.Writer.PSObject.Methods['GetDescriptor']) {
          $Desc = $PubBinding.Writer.GetDescriptor()
          if ($Desc -is [Collections.IDictionary] -and $Desc.Contains('ManifestPath')) {
            $PubRoot = ([string]$Desc['ManifestPath']).Replace('\', '/').Trim('/')
          }
        }
        if ($null -eq $PubRoot) {
          # Fail closed: never disable root filtering for all bindings when one lacks offline metadata.
          $MissingRootMetadata = $true
          continue
        }
        if ($PubRoot -ceq $TargetRoot) {
          $SelectedBindings.Add($PubBinding)
        }
      }
    }
    foreach ($PubBinding in $SelectedBindings) {
      $Tid = [string](Get-ReceiptField -Receipt $PubBinding -Name 'Id')
      if (-not [string]::IsNullOrWhiteSpace($Tid) -and -not $ExpectedTargets.Contains($Tid)) {
        $ExpectedTargets.Add($Tid)
      }
    }
    if ($MissingRootMetadata -and -not $ExpectedTargets.Contains('__invalid_metadata')) {
      $ExpectedTargets.Add('__invalid_metadata')
    }
  }

  # Modern WinGet.Publication receipts stored on $Task.PublicationResults
  $PubResults = Get-TaskPropertyValue -Task $Task -Name 'PublicationResults'
  if ($HasPublishBinding -or ($null -ne $PubResults -and @($PubResults).Count -gt 0)) {
    $ByOutcomeKey = [ordered]@{}
    $SeenTargetIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $AnonIndex = 0
    foreach ($Receipt in @($PubResults)) {
      if ($null -eq $Receipt) { continue }
      $ReceiptId = [string](Get-ReceiptField -Receipt $Receipt -Name 'PackageIdentifier')
      $ReceiptRefId = [string](Get-ReceiptField -Receipt $Receipt -Name 'ReferenceIdentifier')
      $ReceiptTaskId = [string](Get-ReceiptField -Receipt $Receipt -Name 'TaskPackageIdentifier')
      $ReceiptVer = [string](Get-ReceiptField -Receipt $Receipt -Name 'PackageVersion')
      $ReceiptSourceVer = [string](Get-ReceiptField -Receipt $Receipt -Name 'SourceVersion')
      $RawReceiptStatus = Get-ReceiptField -Receipt $Receipt -Name 'Status'
      if ($RawReceiptStatus -isnot [string] -or [string]::IsNullOrWhiteSpace($RawReceiptStatus)) { continue }
      $ReceiptStatus = $RawReceiptStatus
      # Require explicit package identifier and version identity before confirming submission.
      if ([string]::IsNullOrWhiteSpace($ReceiptId)) { continue }
      $EffectiveReceiptVer = if (-not [string]::IsNullOrWhiteSpace($ReceiptVer)) { $ReceiptVer } else { $ReceiptSourceVer }
      if ([string]::IsNullOrWhiteSpace($EffectiveReceiptVer)) { continue }
      $ReceiptIsSecondary = [bool](Get-ReceiptField -Receipt $Receipt -Name 'IsSecondarySubmission')
      $IsAssociatedSecondary = $ReceiptIsSecondary -and -not [string]::IsNullOrWhiteSpace($Identifier) -and -not [string]::IsNullOrWhiteSpace($ReceiptTaskId) -and ($ReceiptTaskId -ieq $Identifier)
      if (-not [string]::IsNullOrWhiteSpace($Identifier)) {
        $IdMatches = ($ReceiptId -ieq $Identifier) -or
          (-not [string]::IsNullOrWhiteSpace($ReceiptRefId) -and $ReceiptRefId -ieq $Identifier) -or
          (-not [string]::IsNullOrWhiteSpace($ReceiptTaskId) -and $ReceiptTaskId -ieq $Identifier)
        if (-not $IdMatches) { continue }
      }
      # Secondary submissions (e.g., Bluebeam OCR MSI) carry their own independent version.
      if (-not $IsAssociatedSecondary -and -not [string]::IsNullOrWhiteSpace($PackageVersion) -and $EffectiveReceiptVer -cne $PackageVersion) {
        continue
      }
      $TargetKey = [string](Get-ReceiptField -Receipt $Receipt -Name 'TargetId')
      if ([string]::IsNullOrWhiteSpace($TargetKey)) {
        $TargetKey = "__anon_$AnonIndex"
        $AnonIndex++
      }
      $null = $SeenTargetIds.Add($TargetKey)
      $OutcomeKey = "$TargetKey|$ReceiptId|$EffectiveReceiptVer"
      $ByOutcomeKey[$OutcomeKey] = $ReceiptStatus
    }

    # Account for every selected publication target when at least one receipt was produced.
    if ($ByOutcomeKey.Count -gt 0 -and $ExpectedTargets.Count -gt 0) {
      foreach ($Tid in $ExpectedTargets) {
        if (-not $SeenTargetIds.Contains($Tid)) {
          $ByOutcomeKey["$Tid|missing"] = 'Missing'
        }
      }
    }

    if ($ByOutcomeKey.Count -gt 0) {
      $FinalStatuses = [string[]]@($ByOutcomeKey.Values)
      if ($FinalStatuses.Count -eq 1) {
        $Single = $FinalStatuses[0]
        $IsSubmitted = if ($SubmittedStatusSet.Contains($Single)) { $true }
        elseif ($NotSubmittedStatusSet.Contains($Single)) { $false }
        else { $null }
        return @{ Submitted = $IsSubmitted; SubmissionStatus = $Single }
      }
      $SubmittedCount = @($FinalStatuses | Where-Object { $SubmittedStatusSet.Contains($_) }).Count
      $KnownNotSubmittedCount = @($FinalStatuses | Where-Object { $NotSubmittedStatusSet.Contains($_) }).Count
      $Distinct = [string[]]@($FinalStatuses | Select-Object -Unique)
      if ($SubmittedCount -eq $FinalStatuses.Count) {
        return @{ Submitted = $true; SubmissionStatus = ($Distinct.Count -eq 1 ? $Distinct[0] : 'Submitted') }
      }
      if ($SubmittedCount -gt 0) {
        return @{ Submitted = $false; SubmissionStatus = "Partial:${SubmittedCount}/$($FinalStatuses.Count)" }
      }
      if ($KnownNotSubmittedCount -eq $FinalStatuses.Count) {
        return @{ Submitted = $false; SubmissionStatus = ($Distinct.Count -eq 1 ? $Distinct[0] : ($Distinct -join ',')) }
      }
      return @{ Submitted = $null; SubmissionStatus = ($Distinct -join ',') }
    }
    if ($HasPublishBinding) {
      return @{ Submitted = $null; SubmissionStatus = $null }
    }
  }

  return @{ Submitted = $null; SubmissionStatus = $null }
}

function ConvertTo-SanitizedPendingPublications {
  param (
    [AllowNull()][object]$RawPlans,
    [int]$MaxPlans = 16
  )

  $AllowedKinds = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($K in 'InPlaceUpdate', 'BranchAction', 'Commit', 'Remove', 'Unknown') { $AllowedKinds[$K] = $K }
  $AllowedStatuses = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($S in 'Prepared', 'AwaitingTitle', 'AwaitingPullRequest', 'UpdatedPullRequest', 'Submitted', 'AlreadyPublished', 'Committed', 'Unchanged', 'ExistingPullRequest', 'Failed', 'Unknown') {
    $AllowedStatuses[$S] = $S
  }
  $Out = [Collections.Generic.List[object]]::new()
  if ($null -eq $RawPlans) { return [object[]]@() }
  foreach ($Item in @($RawPlans)) {
    if ($Out.Count -ge $MaxPlans) { break }
    if ($Item -isnot [Collections.IDictionary]) { continue }
    $RawPlanKey = if (Test-StatusDictKey $Item 'planKey') { [string](Get-StatusDictValue $Item 'planKey') } elseif (Test-StatusDictKey $Item 'PlanKey') { [string](Get-StatusDictValue $Item 'PlanKey') } else { $null }
    $CleanPlanKey = if (-not [string]::IsNullOrWhiteSpace($RawPlanKey) -and $RawPlanKey -cmatch '\A[0-9a-fA-F]{6,64}\z') {
      $RawPlanKey.Substring(0, [Math]::Min(12, $RawPlanKey.Length)).ToLowerInvariant()
    } else { $null }

    $RawPkgId = if (Test-StatusDictKey $Item 'packageIdentifier') { Get-StatusDictValue $Item 'packageIdentifier' } elseif (Test-StatusDictKey $Item 'PackageIdentifier') { Get-StatusDictValue $Item 'PackageIdentifier' } else { $null }
    $CleanPkgId = if ($null -ne $RawPkgId -and -not [string]::IsNullOrWhiteSpace([string]$RawPkgId)) {
      Protect-DumplingsStatusText -Text ([string]$RawPkgId) -MaximumLength 256
    } else { $null }

    $RawVer = if (Test-StatusDictKey $Item 'version') { Get-StatusDictValue $Item 'version' } elseif (Test-StatusDictKey $Item 'Version') { Get-StatusDictValue $Item 'Version' } else { $null }
    $CleanVer = if ($null -ne $RawVer -and -not [string]::IsNullOrWhiteSpace([string]$RawVer)) {
      Protect-DumplingsStatusText -Text ([string]$RawVer) -MaximumLength 256
    } else { $null }

    $RawSnap = if (Test-StatusDictKey $Item 'snapshotId') { Get-StatusDictValue $Item 'snapshotId' } elseif (Test-StatusDictKey $Item 'SnapshotId') { Get-StatusDictValue $Item 'SnapshotId' } else { $null }
    $SnapVal = $null
    if ($null -ne $RawSnap) {
      [long]$ParsedSnap = 0L
      if ([long]::TryParse([string]$RawSnap, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedSnap) -and $ParsedSnap -gt 0) {
        $SnapVal = $ParsedSnap
      }
    }

    $RawKindObj = if (Test-StatusDictKey $Item 'kind') { Get-StatusDictValue $Item 'kind' } elseif (Test-StatusDictKey $Item 'Kind') { Get-StatusDictValue $Item 'Kind' } else { $null }
    $RawKind = if ($RawKindObj -is [string]) { $RawKindObj } else { '' }
    [string]$CleanKind = $null
    if (-not $AllowedKinds.TryGetValue($RawKind, [ref]$CleanKind)) { $CleanKind = 'Unknown' }

    $RawStatusObj = if (Test-StatusDictKey $Item 'status') { Get-StatusDictValue $Item 'status' } elseif (Test-StatusDictKey $Item 'Status') { Get-StatusDictValue $Item 'Status' } else { $null }
    $RawStatus = if ($RawStatusObj -is [string]) { $RawStatusObj } else { '' }
    [string]$CleanStatus = $null
    if (-not $AllowedStatuses.TryGetValue($RawStatus, [ref]$CleanStatus)) { $CleanStatus = 'Unknown' }

    $RawPr = if (Test-StatusDictKey $Item 'pullRequestNumber') { Get-StatusDictValue $Item 'pullRequestNumber' } elseif (Test-StatusDictKey $Item 'PullRequestNumber') { Get-StatusDictValue $Item 'PullRequestNumber' } else { $null }
    $PrVal = $null
    if ($null -ne $RawPr) {
      [int]$ParsedPr = 0
      if ([int]::TryParse([string]$RawPr, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedPr) -and $ParsedPr -gt 0) {
        $PrVal = $ParsedPr
      }
    }

    $Out.Add([ordered]@{
        planKey           = $CleanPlanKey
        packageIdentifier = $CleanPkgId
        version           = $CleanVer
        snapshotId        = $SnapVal
        kind              = $CleanKind
        status            = $CleanStatus
        pullRequestNumber = $PrVal
      })
  }
  return $Out.ToArray()
}

function Resolve-TaskPendingPublications {
  <#
  .SYNOPSIS
    Extract bounded, allowlisted pending-publication summaries from persisted task data.
    Prefers SavedTaskData over mutable TaskData (never merges the two).
  #>
  param (
    [object]$Task,
    [int]$MaxPlans = 16
  )

  if ($null -eq $Task) {
    return @{ Count = 0; Plans = @() }
  }
  # Prefer persisted SavedTaskData so failed writes cannot produce misleading counts;
  # fall back to TaskData only when no saved snapshot is attached.
  $SavedData = Get-TaskPropertyValue -Task $Task -Name 'SavedTaskData'
  $Data = if ($SavedData -is [Collections.IDictionary]) {
    $SavedData
  } else {
    $LiveData = Get-TaskPropertyValue -Task $Task -Name 'TaskData'
    if ($LiveData -is [Collections.IDictionary]) { $LiveData } else { $null }
  }
  $PlansMap = Get-StatusDictValue $Data 'PendingPublicationPlans'
  if ($null -eq $PlansMap -or $PlansMap -isnot [Collections.IDictionary]) {
    return @{ Count = 0; Plans = @() }
  }
  if ($PlansMap.Count -eq 0) {
    return @{ Count = 0; Plans = @() }
  }

  $SettledSet = [Collections.Generic.HashSet[string]]::new([string[]]@(
      'UpdatedPullRequest', 'Submitted', 'AlreadyPublished', 'Committed', 'Unchanged', 'ExistingPullRequest'
    ), [StringComparer]::Ordinal)
  $TotalCount = 0
  $RawList = [Collections.Generic.List[object]]::new()
  foreach ($Entry in ([Collections.IDictionary]$PlansMap).GetEnumerator()) {
    $PlanObj = $Entry.Value
    if ($PlanObj -isnot [Collections.IDictionary]) { continue }
    $TotalCount++
    if ($RawList.Count -ge $MaxPlans) { continue }

    $PrimaryAct = $null
    $PlanActions = Get-StatusDictValue $PlanObj 'Actions'
    if ($null -ne $PlanActions) {
      foreach ($Act in @($PlanActions)) {
        if ($Act -isnot [Collections.IDictionary]) { continue }
        if ($null -eq $PrimaryAct) { $PrimaryAct = $Act }
        $ActStatusRaw = Get-StatusDictValue $Act 'Status'
        $IsSettledAct = ($ActStatusRaw -is [string]) -and $SettledSet.Contains($ActStatusRaw)
        if (-not $IsSettledAct) {
          $PrimaryAct = $Act
          break
        }
      }
    }

    $PrimaryKindRaw = Get-StatusDictValue $PrimaryAct 'Kind'
    $PrimaryShapeRaw = Get-StatusDictValue $PrimaryAct 'Shape'
    $PrimaryStatusRaw = Get-StatusDictValue $PrimaryAct 'Status'
    $ActKind = if ($PrimaryKindRaw -is [string] -and -not [string]::IsNullOrWhiteSpace($PrimaryKindRaw)) {
      $PrimaryKindRaw
    } elseif ($PrimaryShapeRaw -is [string] -and [string]::Equals($PrimaryShapeRaw, 'Remove', [StringComparison]::Ordinal)) {
      'Remove'
    } else {
      'Unknown'
    }
    $ActStatusVal = if ($PrimaryStatusRaw -is [string] -and -not [string]::IsNullOrWhiteSpace($PrimaryStatusRaw)) {
      $PrimaryStatusRaw
    } else {
      'Unknown'
    }
    $PrNum = Get-StatusDictValue $PrimaryAct 'PullRequestNumber'
    $RemoveVerRaw = Get-StatusDictValue $PrimaryAct 'RemoveVersion'
    $PlanVerRaw = Get-StatusDictValue $PlanObj 'PackageVersion'
    $PlanSrcVerRaw = Get-StatusDictValue $PlanObj 'SourceVersion'
    $VerVal = if ($PrimaryShapeRaw -is [string] -and [string]::Equals($PrimaryShapeRaw, 'Remove', [StringComparison]::Ordinal) -and $RemoveVerRaw -is [string] -and -not [string]::IsNullOrWhiteSpace($RemoveVerRaw)) {
      $RemoveVerRaw
    } elseif ($PlanVerRaw -is [string] -and -not [string]::IsNullOrWhiteSpace($PlanVerRaw)) {
      $PlanVerRaw
    } elseif ($PlanSrcVerRaw -is [string] -and -not [string]::IsNullOrWhiteSpace($PlanSrcVerRaw)) {
      $PlanSrcVerRaw
    } else { $null }

    $RawList.Add([ordered]@{
        planKey           = [string]$Entry.Key
        packageIdentifier = Get-StatusDictValue $PlanObj 'PackageIdentifier'
        version           = $VerVal
        snapshotId        = Get-StatusDictValue $PlanObj 'SnapshotId'
        kind              = $ActKind
        status            = $ActStatusVal
        pullRequestNumber = $PrNum
      })
  }
  $Sanitized = @(ConvertTo-SanitizedPendingPublications -RawPlans $RawList.ToArray() -MaxPlans $MaxPlans)
  return @{ Count = $TotalCount; Plans = $Sanitized }
}

function ConvertTo-NormalizedTaskStatusRecord {
  <#
  .SYNOPSIS
    Sanitize, truncate, and byte-bound a task status record consistently at both
    worker and coordinator RPC boundaries.
  #>
  [CmdletBinding()]
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Record,
    [ValidateRange(1, 10000)][int]$LogLimit = $Script:TaskStatusDefaultLogLimit,
    [ValidateRange(1, 65536)][int]$TextLimit = $Script:TaskStatusDefaultTextLimit,
    [ValidateRange(1, 65536)][int]$ErrorLimit = $Script:TaskStatusDefaultErrorLimit,
    [ValidateRange(1024, 1048576)][int]$MaxRecordBytes = $Script:TaskStatusDefaultMaxRecordBytes
  )

  $Utf8 = [Text.UTF8Encoding]::new($false)

  $CleanScalar = {
    param ([object]$Value, [int]$MaxLen)
    if ($null -eq $Value) { return $null }
    $Str = [string]$Value
    if ([string]::IsNullOrWhiteSpace($Str)) { return $null }
    return (Protect-DumplingsStatusText -Text $Str -MaximumLength $MaxLen)
  }

  $RawLogs = if ($Record.Contains('Logs') -and $null -ne $Record['Logs']) { @($Record['Logs']) } else { @() }
  $LogsList = [Collections.Generic.List[string]]::new()
  foreach ($Entry in @($RawLogs | Select-Object -Last $LogLimit)) {
    if ($null -eq $Entry) { continue }
    $LogsList.Add((Protect-DumplingsStatusText -Text ([string]$Entry) -MaximumLength $TextLimit))
  }

  $RawStatuses = if ($Record.Contains('Statuses') -and $null -ne $Record['Statuses']) { @($Record['Statuses']) } else { @() }
  $StatusList = [Collections.Generic.List[string]]::new()
  foreach ($StatusItem in @($RawStatuses | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -First 64)) {
    $StatusList.Add((Protect-DumplingsStatusText -Text ([string]$StatusItem) -MaximumLength 128))
  }

  $RawError = if ($Record.Contains('Error')) { $Record['Error'] } else { $null }
  $CleanError = if ($null -ne $RawError -and -not [string]::IsNullOrWhiteSpace([string]$RawError)) {
    Protect-DumplingsStatusText -Text ([string]$RawError) -MaximumLength $ErrorLimit
  } else {
    $null
  }

  $ExplicitCat = if ($Record.Contains('ErrorCategory')) { [string]$Record['ErrorCategory'] } else { $null }
  $CleanCategory = if ($CleanError -or -not [string]::IsNullOrWhiteSpace($ExplicitCat)) {
    Get-DumplingsTaskErrorCategory -ErrorText $CleanError -ExplicitCategory $ExplicitCat
  } else {
    $null
  }

  $DurationVal = $null
  if ($Record.Contains('DurationSeconds') -and $null -ne $Record['DurationSeconds']) {
    try {
      $ParsedDur = [double]$Record['DurationSeconds']
      if (-not [double]::IsNaN($ParsedDur) -and -not [double]::IsInfinity($ParsedDur) -and $ParsedDur -ge 0) {
        $DurationVal = [Math]::Round($ParsedDur, 3)
      }
    } catch { $DurationVal = $null }
  }

  $SubmittedVal = if ($Record.Contains('Submitted') -and ($Record['Submitted'] -is [bool])) { [bool]$Record['Submitted'] } else { $null }

  $PendingPubList = [Collections.Generic.List[object]]::new()
  if ($Record.Contains('PendingPublications') -and $null -ne $Record['PendingPublications']) {
    foreach ($PItem in @(ConvertTo-SanitizedPendingPublications -RawPlans $Record['PendingPublications'] -MaxPlans 16)) {
      $PendingPubList.Add($PItem)
    }
  }
  $PendingPubCount = 0
  if ($Record.Contains('PendingPublicationCount') -and $null -ne $Record['PendingPublicationCount']) {
    try {
      $ParsedPending = [int]$Record['PendingPublicationCount']
      if ($ParsedPending -gt 0) { $PendingPubCount = $ParsedPending }
    } catch { $PendingPubCount = 0 }
  }
  if ($PendingPubList.Count -gt $PendingPubCount) {
    $PendingPubCount = $PendingPubList.Count
  }

  $Normalized = [ordered]@{
    Identifier              = & $CleanScalar ($Record['Identifier']) 256
    Version                 = & $CleanScalar ($Record['Version']) 256
    RealVersion             = & $CleanScalar ($Record['RealVersion']) 256
    PackageVersion          = & $CleanScalar ($Record['PackageVersion']) 256
    Statuses                = [string[]]$StatusList.ToArray()
    Logs                    = [string[]]$LogsList.ToArray()
    Error                   = $CleanError
    ErrorCategory           = $CleanCategory
    Worker                  = & $CleanScalar ($Record['Worker']) 128
    DurationSeconds         = $DurationVal
    Submitted               = $SubmittedVal
    SubmissionStatus        = & $CleanScalar ($Record['SubmissionStatus']) 128
    PendingPublicationCount = $PendingPubCount
    PendingPublications     = [object[]]$PendingPubList.ToArray()
  }

  # Conservative upper-bound UTF-8 JSON byte estimate. Every UTF-16 char expands to at most
  # 6 ASCII bytes in JSON (\uXXXX), every array item adds quotes+comma (4 bytes even when empty),
  # and each PendingPublications row adds 7 named properties + numeric/null widths (~240 bytes)
  # plus its string payloads. Only invoke ConvertTo-Json when this upper bound exceeds MaxRecordBytes.
  [long]$EstimatedUpperBytes = 450L
  foreach ($ScalarField in 'Identifier', 'Version', 'RealVersion', 'PackageVersion', 'Error', 'ErrorCategory', 'Worker', 'SubmissionStatus') {
    $ScalarVal = $Normalized[$ScalarField]
    if ($ScalarVal -is [string]) { $EstimatedUpperBytes += 6L * $ScalarVal.Length }
  }
  foreach ($StatusItem in $StatusList) {
    $EstimatedUpperBytes += 4L + (6L * $StatusItem.Length)
  }
  foreach ($LogItem in $LogsList) {
    $EstimatedUpperBytes += 4L + (6L * $LogItem.Length)
  }
  foreach ($PubRow in $PendingPubList) {
    $EstimatedUpperBytes += 240L
    foreach ($PubField in 'planKey', 'packageIdentifier', 'version', 'kind', 'status') {
      $PubVal = $PubRow[$PubField]
      if ($PubVal -is [string]) { $EstimatedUpperBytes += 6L * $PubVal.Length }
    }
  }
  if ($EstimatedUpperBytes -le $MaxRecordBytes) {
    return $Normalized
  }

  $MeasureRecordBytes = {
    $Utf8.GetByteCount((ConvertTo-Json -InputObject $Normalized -Depth 6 -Compress))
  }

  # Enforce total serialized UTF-8 byte budget (well below the 4 MiB Coordinator IPC frame cap)
  # 1. Drop oldest log entries first so the tail explaining the final outcome is preserved.
  while ((& $MeasureRecordBytes) -gt $MaxRecordBytes -and $LogsList.Count -gt 0) {
    $LogsList.RemoveAt(0)
    $Normalized['Logs'] = [string[]]$LogsList.ToArray()
  }

  # 1b. Drop pending-publication detail rows before truncating error diagnostics, while preserving PendingPublicationCount.
  while ((& $MeasureRecordBytes) -gt $MaxRecordBytes -and $PendingPubList.Count -gt 0) {
    $PendingPubList.RemoveAt($PendingPubList.Count - 1)
    $Normalized['PendingPublications'] = [object[]]$PendingPubList.ToArray()
  }

  # 2. Binary-search Error prefix length so escaped JSON control chars and multi-byte UTF-8 still fit.
  if ((& $MeasureRecordBytes) -gt $MaxRecordBytes -and -not [string]::IsNullOrEmpty($Normalized['Error'])) {
    $OriginalError = [string]$Normalized['Error']
    $Suffix = '...[truncated]'
    $Normalized['Error'] = $null
    if ((& $MeasureRecordBytes) -lt $MaxRecordBytes) {
      $Low = 0
      $High = $OriginalError.Length
      $Best = $null
      while ($Low -le $High) {
        $Mid = [int][Math]::Floor(($Low + $High) / 2)
        $Candidate = if ($Mid -eq 0) { $null } elseif ($Mid -ge $OriginalError.Length) { $OriginalError } else { $OriginalError.Substring(0, $Mid) + $Suffix }
        $Normalized['Error'] = $Candidate
        if ((& $MeasureRecordBytes) -le $MaxRecordBytes) {
          $Best = $Candidate
          $Low = $Mid + 1
        } else {
          $High = $Mid - 1
        }
      }
      $Normalized['Error'] = $Best
    }
  }

  # 3. Drop trailing status flags if still over budget.
  while ((& $MeasureRecordBytes) -gt $MaxRecordBytes -and $StatusList.Count -gt 0) {
    $StatusList.RemoveAt($StatusList.Count - 1)
    $Normalized['Statuses'] = [string[]]$StatusList.ToArray()
  }

  # 4. Shrink remaining scalar string fields if needed so the configured byte cap always holds.
  if ((& $MeasureRecordBytes) -gt $MaxRecordBytes) {
    foreach ($FieldName in 'SubmissionStatus', 'ErrorCategory', 'Worker', 'RealVersion', 'PackageVersion', 'Version', 'Identifier') {
      if ((& $MeasureRecordBytes) -le $MaxRecordBytes) { break }
      $Val = [string]$Normalized[$FieldName]
      if ([string]::IsNullOrEmpty($Val)) { continue }
      $Low = 0
      $High = $Val.Length
      $Best = $null
      while ($Low -le $High) {
        $Mid = [int][Math]::Floor(($Low + $High) / 2)
        $Candidate = if ($Mid -eq 0) { $null } else { $Val.Substring(0, $Mid) }
        $Normalized[$FieldName] = $Candidate
        if ((& $MeasureRecordBytes) -le $MaxRecordBytes) {
          $Best = $Candidate
          $Low = $Mid + 1
        } else {
          $High = $Mid - 1
        }
      }
      $Normalized[$FieldName] = $Best
    }
  }

  # 5. Final unconditional byte-cap postcondition: clear optional scalar fields if still above budget.
  if ((& $MeasureRecordBytes) -gt $MaxRecordBytes) {
    foreach ($FieldName in 'Error', 'SubmissionStatus', 'ErrorCategory', 'Worker', 'RealVersion', 'PackageVersion', 'Version', 'Identifier') {
      $Normalized[$FieldName] = $null
      if ((& $MeasureRecordBytes) -le $MaxRecordBytes) { break }
    }
  }

  return $Normalized
}

function Register-DumplingsTaskStatus {
  <#
  .SYNOPSIS
    Record the sanitized outcome details of one finished task for the status report.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$Storage,

    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$TaskName,

    [object]$Task,

    [object]$InvocationError,

    [AllowNull()][string]$WorkerName,

    [AllowNull()][Nullable[double]]$DurationSeconds,

    [ValidateRange(1, 10000)][int]$LogLimit = $Script:TaskStatusDefaultLogLimit,

    [ValidateRange(1, 65536)][int]$TextLimit = $Script:TaskStatusDefaultTextLimit,

    [ValidateRange(1, 65536)][int]$ErrorLimit = $Script:TaskStatusDefaultErrorLimit,

    [ValidateRange(1024, 1048576)][int]$MaxRecordBytes = $Script:TaskStatusDefaultMaxRecordBytes
  )

  $RawRecord = [ordered]@{
    Identifier              = $null
    Version                 = $null
    RealVersion             = $null
    PackageVersion          = $null
    Statuses                = [string[]]@()
    Logs                    = [string[]]@()
    Error                   = $null
    ErrorCategory           = $null
    Worker                  = $WorkerName
    DurationSeconds         = $DurationSeconds
    Submitted               = $null
    SubmissionStatus        = $null
    PendingPublicationCount = 0
    PendingPublications     = @()
  }

  if ($null -ne $Task) {
    $Config = Get-TaskPropertyValue -Task $Task -Name 'Config'
    if ($Config -is [System.Collections.IDictionary]) {
      $Identifier = Get-PackageTaskIdentifier -Config $Config
      if (-not [string]::IsNullOrWhiteSpace($Identifier)) {
        $RawRecord.Identifier = $Identifier
      }
    }

    # Prefer the version discovered in this run over the persisted last state
    foreach ($StateName in 'CurrentState', 'LastState') {
      $State = Get-TaskPropertyValue -Task $Task -Name $StateName
      if ($State -is [System.Collections.IDictionary] -and $State.Contains('Version') -and -not [string]::IsNullOrWhiteSpace([string]$State['Version'])) {
        $RawRecord.Version = [string]$State['Version']
        if ($State.Contains('RealVersion') -and -not [string]::IsNullOrWhiteSpace([string]$State['RealVersion'])) {
          $RawRecord.RealVersion = [string]$State['RealVersion']
        }
        break
      }
    }
    $RawRecord.PackageVersion = $RawRecord.RealVersion ?? $RawRecord.Version

    $Statuses = Get-TaskPropertyValue -Task $Task -Name 'Status'
    if ($null -ne $Statuses) {
      $RawRecord.Statuses = [string[]]@($Statuses | ForEach-Object -Process { [string]$_ })
    }

    $Logs = Get-TaskPropertyValue -Task $Task -Name 'Logs'
    if ($null -ne $Logs) {
      $RawRecord.Logs = [string[]]@($Logs | Select-Object -Last $LogLimit | ForEach-Object -Process { [string]$_ })
    }

    $Evidence = Resolve-TaskSubmissionEvidence -Task $Task -Identifier $RawRecord.Identifier -PackageVersion $RawRecord.PackageVersion
    $RawRecord.Submitted = $Evidence.Submitted
    $RawRecord.SubmissionStatus = $Evidence.SubmissionStatus

    $PendingPubEvidence = Resolve-TaskPendingPublications -Task $Task
    $RawRecord.PendingPublicationCount = [int]$PendingPubEvidence.Count
    $RawRecord.PendingPublications = @($PendingPubEvidence.Plans)
  }

  if ($null -ne $InvocationError -and -not [string]::IsNullOrWhiteSpace([string]$InvocationError)) {
    $RawRecord.Error = [string]$InvocationError
  } elseif ($null -ne $Task -and $RawRecord.Logs.Count -gt 0) {
    $Succeeded = Get-TaskPropertyValue -Task $Task -Name 'InvocationSucceeded'
    $Skipped = Get-TaskPropertyValue -Task $Task -Name 'InvocationSkipped'
    if ($Succeeded -eq $false -and $Skipped -ne $true) {
      $LastErrorLog = $RawRecord.Logs | Where-Object { $_ -like "`u{274C} *" } | Select-Object -Last 1
      if ($LastErrorLog) {
        $FallbackText = $LastErrorLog.Substring(2).Trim()
        if ($FallbackText) { $RawRecord.Error = $FallbackText }
      }
    }
  }

  $Normalized = ConvertTo-NormalizedTaskStatusRecord -Record $RawRecord -LogLimit $LogLimit -TextLimit $TextLimit -ErrorLimit $ErrorLimit -MaxRecordBytes $MaxRecordBytes

  (Get-DumplingsTaskStatusStore -Storage $Storage)[$TaskName] = $Normalized
  if ((Test-Path -LiteralPath 'Function:\Test-DumplingsCoordinatorRpc') -and (Test-DumplingsCoordinatorRpc)) {
    $null = Invoke-DumplingsCoordinatorRpc -Method 'status.record-task' -Params @{
      TaskName = $TaskName
      Record   = $Normalized
    }
  }
}

function Set-DumplingsTaskStatusFromRpc {
  <#
  .SYNOPSIS
    Store a coordinator-received status.record-task payload while preserving any
    already-observed terminal coordinator outcome (such as TimedOut) and enforcing
    the serialized record byte cap.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Updates in-memory coordinator status store.')]
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][System.Collections.IDictionary]$Storage,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$TaskName,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Record,
    [ValidateRange(1, 10000)][int]$LogLimit = $Script:TaskStatusDefaultLogLimit,
    [ValidateRange(1, 65536)][int]$TextLimit = $Script:TaskStatusDefaultTextLimit,
    [ValidateRange(1, 65536)][int]$ErrorLimit = $Script:TaskStatusDefaultErrorLimit,
    [ValidateRange(1024, 1048576)][int]$MaxRecordBytes = $Script:TaskStatusDefaultMaxRecordBytes
  )

  $Merged = [ordered]@{}
  foreach ($Entry in $Record.GetEnumerator()) { $Merged[$Entry.Key] = $Entry.Value }

  $TerminalStore = Get-DumplingsTaskTerminalOutcomeStore -Storage $Storage
  [System.Collections.IDictionary]$Terminal = $null
  if ($TerminalStore.TryGetValue($TaskName, [ref]$Terminal) -and $null -ne $Terminal) {
    if ([string]::IsNullOrWhiteSpace([string]$Merged['Worker']) -and -not [string]::IsNullOrWhiteSpace([string]$Terminal['Worker'])) {
      $Merged['Worker'] = [string]$Terminal['Worker']
    }
    if ([string]$Terminal['Outcome'] -ceq 'TimedOut') {
      $Merged['ErrorCategory'] = 'timeout'
      if ([string]::IsNullOrWhiteSpace([string]$Merged['Error']) -and -not [string]::IsNullOrWhiteSpace([string]$Terminal['Error'])) {
        $Merged['Error'] = [string]$Terminal['Error']
      }
    } elseif ([string]::IsNullOrWhiteSpace([string]$Merged['Error']) -and -not [string]::IsNullOrWhiteSpace([string]$Terminal['Error'])) {
      $Merged['Error'] = [string]$Terminal['Error']
    }
  }

  $Normalized = ConvertTo-NormalizedTaskStatusRecord -Record $Merged -LogLimit $LogLimit -TextLimit $TextLimit -ErrorLimit $ErrorLimit -MaxRecordBytes $MaxRecordBytes
  (Get-DumplingsTaskStatusStore -Storage $Storage)[$TaskName] = $Normalized
}

function Register-DumplingsWorkerExitStatus {
  <#
  .SYNOPSIS
    Synthesize a coordinator-side status record when a process worker exits
    abnormally (e.g., timeout or crash) without sending status.record-task, and
    record the terminal outcome so late RPC drains cannot erase timeout evidence.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][System.Collections.IDictionary]$Storage,
    [AllowNull()][string]$TaskName,
    [AllowNull()][string]$WorkerName,
    [AllowNull()][string]$Outcome,
    [ValidateRange(1, 10000)][int]$LogLimit = $Script:TaskStatusDefaultLogLimit,
    [ValidateRange(1, 65536)][int]$TextLimit = $Script:TaskStatusDefaultTextLimit,
    [ValidateRange(1, 65536)][int]$ErrorLimit = $Script:TaskStatusDefaultErrorLimit,
    [ValidateRange(1024, 1048576)][int]$MaxRecordBytes = $Script:TaskStatusDefaultMaxRecordBytes
  )

  if ([string]::IsNullOrWhiteSpace($TaskName)) { return }
  if ($Outcome -cin 'Succeeded', 'Skipped') { return }

  $IsTimeout = ($Outcome -ceq 'TimedOut')
  $ErrorMsg = if ($IsTimeout) {
    "Process worker '$WorkerName' timed out while executing task '$TaskName'; worker process tree was terminated before reporting task details."
  } else {
    "Process worker '$WorkerName' exited with outcome '$Outcome' while executing task '$TaskName' without reporting task details."
  }

  # Persist terminal coordinator outcome so any late-drained RPC status.record-task preserves it.
  $TerminalStore = Get-DumplingsTaskTerminalOutcomeStore -Storage $Storage
  $TerminalStore[$TaskName] = [ordered]@{
    Outcome = $Outcome
    Worker  = $WorkerName
    Error   = $ErrorMsg
  }

  $Store = Get-DumplingsTaskStatusStore -Storage $Storage
  [System.Collections.IDictionary]$Existing = $null
  if ($Store.TryGetValue($TaskName, [ref]$Existing) -and $null -ne $Existing) {
    # Enrich existing record and re-normalize so the configured MaxRecordBytes cap still holds.
    $Updated = [ordered]@{}
    foreach ($Entry in $Existing.GetEnumerator()) { $Updated[$Entry.Key] = $Entry.Value }
    $Changed = $false
    if ([string]::IsNullOrWhiteSpace([string]$Updated['Worker']) -and -not [string]::IsNullOrWhiteSpace($WorkerName)) {
      $Updated['Worker'] = $WorkerName
      $Changed = $true
    }
    if ($IsTimeout -and [string]$Updated['ErrorCategory'] -cne 'timeout') {
      $Updated['ErrorCategory'] = 'timeout'
      $Changed = $true
    }
    if ($Changed) {
      $Store[$TaskName] = ConvertTo-NormalizedTaskStatusRecord -Record $Updated -LogLimit $LogLimit -TextLimit $TextLimit -ErrorLimit $ErrorLimit -MaxRecordBytes $MaxRecordBytes
    }
    return
  }

  $Synth = ConvertTo-NormalizedTaskStatusRecord -Record ([ordered]@{
      Error         = $ErrorMsg
      ErrorCategory = if ($IsTimeout) { 'timeout' } else { 'task' }
      Worker        = $WorkerName
    }) -LogLimit $LogLimit -TextLimit $TextLimit -ErrorLimit $ErrorLimit -MaxRecordBytes $MaxRecordBytes
  $null = $Store.TryAdd($TaskName, $Synth)
}

function Resolve-StatusOutputDirectory {
  param (
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][string]$Subdirectory
  )

  if ([string]::IsNullOrWhiteSpace($Subdirectory) -or
    [IO.Path]::IsPathRooted($Subdirectory) -or
    $Subdirectory -match '(^|[\\/])\.\.($|[\\/])' -or
    $Subdirectory -cnotmatch '\A[A-Za-z0-9._-]+(?:[/\\][A-Za-z0-9._-]+)*\z') {
    throw "Invalid status output subdirectory '$Subdirectory'."
  }
  $BaseFull = [IO.Path]::GetFullPath($OutputPath)
  $TargetFull = [IO.Path]::GetFullPath((Join-Path $BaseFull $Subdirectory))
  $Prefix = $BaseFull.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
  if (-not $TargetFull.StartsWith($Prefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Status output subdirectory '$Subdirectory' escapes OutputPath."
  }
  return $TargetFull
}

function Get-ActualGitCommitSha {
  try {
    $RootVar = Get-Variable -Name DumplingsRoot -Scope Global -ErrorAction Ignore
    $RepoDir = if ($RootVar -and -not [string]::IsNullOrWhiteSpace([string]$RootVar.Value)) { [string]$RootVar.Value } else { $PWD.Path }
    if (-not (Test-Path -LiteralPath (Join-Path $RepoDir '.git'))) { return $null }
    $Sha = (& git -C $RepoDir rev-parse HEAD 2>$null | Select-Object -First 1)
    if ($LASTEXITCODE -eq 0 -and $Sha -cmatch '\A[0-9a-f]{40}\z') { return $Sha }
  } catch { $null = $_ }
  return $null
}

function Export-DumplingsTaskStatusReport {
  <#
  .SYNOPSIS
    Merge Core task states with recorded task details and write the status dashboard.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$TaskStates,

    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$Storage,

    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$OutputPath,

    [ValidateNotNullOrEmpty()]
    [string]$StopReason = 'Completed',

    [ValidateRange(1, 65536)][int]$ErrorLimit = $Script:TaskStatusDefaultErrorLimit,

    [ValidateNotNullOrWhiteSpace()][string]$OutputSubdirectory = $Script:TaskStatusDefaultOutputSubdir
  )

  $Records = Get-DumplingsTaskStatusStore -Storage $Storage
  $NowUtc = [datetimeoffset]::UtcNow

  $Telemetry = $null
  $TelemetryDurations = [Collections.Generic.Dictionary[string, double]]::new([StringComparer]::OrdinalIgnoreCase)
  $TelemetryWorkers = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
  if ($Storage -is [System.Collections.IDictionary] -and $Storage.Contains('__DumplingsTelemetrySampler') -and $null -ne $Storage['__DumplingsTelemetrySampler']) {
    try {
      $Sampler = $Storage['__DumplingsTelemetrySampler']
      $Snap = if ($Sampler.PSObject.Methods['GetSnapshot']) {
        $Sampler.GetSnapshot()
      } elseif ($Sampler.PSObject.Methods['Snapshot']) {
        $Sampler.Snapshot()
      } else {
        $null
      }
      if ($null -ne $Snap) {
        $TopSlow = @(foreach ($Item in @($Snap.TopSlowTasks)) {
            if ($null -eq $Item) { continue }
            $ElapsedSec = [Math]::Round([double]$Item.ElapsedMs / 1000.0, 2)
            $TaskKey = [string]$Item.Task
            if (-not [string]::IsNullOrWhiteSpace($TaskKey)) {
              $TelemetryDurations[$TaskKey] = $ElapsedSec
              if (-not [string]::IsNullOrWhiteSpace([string]$Item.Worker)) { $TelemetryWorkers[$TaskKey] = [string]$Item.Worker }
            }
            [ordered]@{
              task           = $TaskKey
              worker         = [string]$Item.Worker
              elapsedSeconds = $ElapsedSec
              outcome        = [string]$Item.Outcome
            }
          })
        $Telemetry = [ordered]@{
          elapsedSeconds         = [Math]::Round([double]$Snap.ElapsedMs / 1000.0, 2)
          slowTaskHeartbeatCount = [int]$Snap.SlowTaskHeartbeatCount
          highMemoryAlertCount   = [int]$Snap.HighMemoryAlertCount
          peaks                  = $Snap.Peaks
          diskSummary            = $Snap.DiskSummary
          topSlowTasks           = $TopSlow
        }
      }
    } catch {
      Write-Warning "Failed to capture telemetry summary for status.json: $($_.Exception.Message)"
    }
  }

  $Summary = [ordered]@{
    total                   = 0
    succeeded               = 0
    failed                  = 0
    skipped                 = 0
    blocked                 = 0
    running                 = 0
    pending                 = 0
    updated                 = 0
    pendingPublication      = 0
    pendingPublicationPlans = 0
    failureCategories       = [ordered]@{}
  }

  $Tasks = [System.Collections.Generic.List[System.Collections.IDictionary]]::new()
  foreach ($TaskState in $TaskStates.GetEnumerator()) {
    $TaskName = [string]$TaskState.Key
    [System.Collections.IDictionary]$Record = $null
    if (-not $Records.TryGetValue($TaskName, [ref]$Record)) { $Record = $null }

    $State = [string]$TaskState.Value
    $ErrorText = $null -ne $Record ? $Record['Error'] : $null
    if ($State -eq 'Failed' -and [string]::IsNullOrWhiteSpace([string]$ErrorText) -and $null -ne $Record -and $Record['Logs'] -and $Record['Logs'].Count -gt 0) {
      $LastErrorLog = $Record['Logs'] | Where-Object { $_ -like "`u{274C} *" } | Select-Object -Last 1
      if ($LastErrorLog) {
        $FallbackText = $LastErrorLog.Substring(2).Trim()
        if ($FallbackText) {
          $ErrorText = Protect-DumplingsStatusText -Text $FallbackText -MaximumLength $ErrorLimit
        }
      }
    }
    $ErrorCategory = if ($State -eq 'Failed') {
      if ($null -ne $Record -and $Record.Contains('ErrorCategory') -and $Record['ErrorCategory']) {
        Get-DumplingsTaskErrorCategory -ErrorText $ErrorText -ExplicitCategory ([string]$Record['ErrorCategory'])
      } elseif ($ErrorText) {
        Get-DumplingsTaskErrorCategory -ErrorText $ErrorText
      } else {
        'task'
      }
    } else {
      $null
    }

    [string[]]$Statuses = @()
    if ($null -ne $Record -and $null -ne $Record['Statuses']) {
      $Statuses = [string[]]@($Record['Statuses'])
    }
    [string[]]$Logs = @()
    if ($null -ne $Record -and $null -ne $Record['Logs']) {
      $Logs = [string[]]@($Record['Logs'])
    }
    $IsUpdated = [bool]($Statuses -contains 'Updated')
    $WorkerVal = if ($null -ne $Record -and $Record.Contains('Worker') -and -not [string]::IsNullOrWhiteSpace([string]$Record['Worker'])) {
      [string]$Record['Worker']
    } elseif ($TelemetryWorkers.ContainsKey($TaskName)) {
      $TelemetryWorkers[$TaskName]
    } else {
      $null
    }
    $DurationVal = if ($null -ne $Record -and $Record.Contains('DurationSeconds') -and $null -ne $Record['DurationSeconds']) {
      [double]$Record['DurationSeconds']
    } elseif ($TelemetryDurations.ContainsKey($TaskName)) {
      $TelemetryDurations[$TaskName]
    } else {
      $null
    }

    $PendingPubCountVal = if ($null -ne $Record -and $Record.Contains('PendingPublicationCount') -and $null -ne $Record['PendingPublicationCount']) {
      [int]$Record['PendingPublicationCount']
    } else {
      0
    }
    [object[]]$PendingPubsVal = @()
    if ($null -ne $Record -and $Record.Contains('PendingPublications') -and $null -ne $Record['PendingPublications']) {
      $PendingPubsVal = [object[]]@($Record['PendingPublications'])
    }

    $Tasks.Add([ordered]@{
        name                    = $TaskName
        state                   = $State
        identifier              = $null -ne $Record ? $Record['Identifier'] : $null
        version                 = $null -ne $Record ? $Record['Version'] : $null
        realVersion             = ($null -ne $Record -and $Record.Contains('RealVersion')) ? $Record['RealVersion'] : $null
        packageVersion          = ($null -ne $Record -and $Record.Contains('PackageVersion')) ? $Record['PackageVersion'] : ($null -ne $Record ? $Record['Version'] : $null)
        statuses                = $Statuses
        logs                    = $Logs
        error                   = $ErrorText
        errorCategory           = $ErrorCategory
        worker                  = $WorkerVal
        durationSeconds         = $DurationVal
        updated                 = $IsUpdated
        submitted               = ($null -ne $Record -and $Record.Contains('Submitted')) ? $Record['Submitted'] : $null
        submissionStatus        = ($null -ne $Record -and $Record.Contains('SubmissionStatus')) ? $Record['SubmissionStatus'] : $null
        pendingPublicationCount = $PendingPubCountVal
        pendingPublications     = $PendingPubsVal
      })

    $Summary.total++
    if ($IsUpdated) { $Summary.updated++ }
    if ($PendingPubCountVal -gt 0) {
      $Summary.pendingPublication++
      $Summary.pendingPublicationPlans += $PendingPubCountVal
    }
    $SummaryKey = $State.ToLowerInvariant()
    if ($Summary.Contains($SummaryKey)) { $Summary[$SummaryKey]++ }
    if ($ErrorCategory) {
      $Summary.failureCategories[$ErrorCategory] = ($Summary.failureCategories.Contains($ErrorCategory) ? [int]$Summary.failureCategories[$ErrorCategory] : 0) + 1
    }
  }

  # Surface failures first, then order by task name
  $StateOrder = @{ Failed = 0; Blocked = 1; Running = 2; Pending = 3; Skipped = 4; Succeeded = 5 }
  $SortedTasks = @(
    $Tasks | Sort-Object -Property @{ Expression = { $StateOrder.Contains([string]$_.state) ? $StateOrder[[string]$_.state] : 9 } }, @{ Expression = { [string]$_.name } }
  )

  $Run = $null
  $ActualCommit = Get-ActualGitCommitSha
  if (-not [string]::IsNullOrWhiteSpace($Env:GITHUB_RUN_ID)) {
    $Attempt = if (-not [string]::IsNullOrWhiteSpace($Env:GITHUB_RUN_ATTEMPT)) { [string]$Env:GITHUB_RUN_ATTEMPT } else { '1' }
    $Run = [ordered]@{
      workflow      = [string]$Env:GITHUB_WORKFLOW
      runNumber     = [string]$Env:GITHUB_RUN_NUMBER
      runId         = [string]$Env:GITHUB_RUN_ID
      runAttempt    = $Attempt
      repository    = [string]$Env:GITHUB_REPOSITORY
      commit        = [string]$Env:GITHUB_SHA
      actualCommit  = if ($ActualCommit) { $ActualCommit } else { [string]$Env:GITHUB_SHA }
      url           = "${Env:GITHUB_SERVER_URL}/${Env:GITHUB_REPOSITORY}/actions/runs/${Env:GITHUB_RUN_ID}"
      repositoryUrl = "${Env:GITHUB_SERVER_URL}/${Env:GITHUB_REPOSITORY}"
    }
  }

  $RunKey = if ($Storage.Contains($Script:TaskStatusRunKeyKey) -and (Test-DumplingsStatusRunKey -RunKey ([string]$Storage[$Script:TaskStatusRunKeyKey]))) {
    [string]$Storage[$Script:TaskStatusRunKeyKey]
  } else {
    $GeneratedKey = New-DumplingsStatusRunKey -TimestampUtc $NowUtc -RunId ($Run ? $Run['runId'] : $null) -RunAttempt ($Run ? $Run['runAttempt'] : $null)
    $Storage[$Script:TaskStatusRunKeyKey] = $GeneratedKey
    $GeneratedKey
  }

  $Payload = [ordered]@{
    schemaVersion = 2
    sanitized     = $true
    runKey        = $RunKey
    generatedAt   = $NowUtc.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    stopReason    = $StopReason
    compacted     = $false
    run           = $Run
    summary       = $Summary
    telemetry     = $Telemetry
    tasks         = $SortedTasks
  }

  $TargetDir = Resolve-StatusOutputDirectory -OutputPath $OutputPath -Subdirectory $OutputSubdirectory
  $ReportPath = (New-Item -Path $TargetDir -ItemType Directory -Force).FullName
  $Utf8NoBom = [Text.UTF8Encoding]::new($false)
  [IO.File]::WriteAllText((Join-Path $ReportPath 'status.json'), (ConvertTo-Json -InputObject $Payload -Depth 10 -Compress), $Utf8NoBom)
  [IO.File]::WriteAllText((Join-Path $ReportPath 'index.html'), (Get-DumplingsTaskStatusPage), $Utf8NoBom)

  return $ReportPath
}

Export-ModuleMember -Function Get-DumplingsTaskStatusStore, Get-DumplingsTaskErrorCategory, ConvertTo-NormalizedTaskStatusRecord, Register-DumplingsTaskStatus, Set-DumplingsTaskStatusFromRpc, Register-DumplingsWorkerExitStatus, Export-DumplingsTaskStatusReport
