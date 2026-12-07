# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

function Invoke-TaskIceLookup {
  param($Context, $Target, $Lookup, [string[]]$Fields, $Response)

  $found = [ordered]@{}
  if (!$Fields.Count) { return $found }
  try {
    # The current task config selects trusted code. Saved metadata supplies only arguments.
    $result = switch -CaseSensitive ([string]$Context.Config.Ice.Handler) {
      '' { & (Join-Path $Context.Path 'Ice.ps1') -Target $Target -Lookup $Lookup -Fields $Fields -Response $Response }
      TaskDependency {
        $provider = [string]$Context.Config.Ice.ProviderTask
        if ($provider -cnotmatch '^#[A-Za-z0-9][A-Za-z0-9._-]*$' -or $provider -cnotin $Context.Config.DependsOn) {
          throw 'Ice.ProviderTask must name a declared shared task dependency.'
        }
        & (Join-Path (Split-Path -Parent $Context.Path) "$provider/Ice.ps1") -Target $Target -Lookup $Lookup -Fields $Fields -Response $Response
      }
      GitHubReleaseBody {
        $tagOptions = @{}
        if ($Context.Config.Ice.Contains('TagPrefix')) { $tagOptions.TagPrefix = $Context.Config.Ice.TagPrefix }
        & (Join-Path $PSScriptRoot '../../Assets/Ice/GitHubReleaseBody.ps1') -Repository $Context.Config.Ice.Repository -Target $Target -Lookup $Lookup -Fields $Fields -Response $Response @tagOptions
      }
      default { throw 'Unsupported Ice.Handler.' }
    }
    if ($result -isnot [Collections.IDictionary]) { throw 'The Ice handler must return one dictionary.' }
    foreach ($field in $Fields) {
      $value = $result[$field]
      if ($null -eq $value) { continue }
      switch -CaseSensitive ($field) {
        ReleaseNotes { if ($value -is [string] -and ![string]::IsNullOrWhiteSpace($value)) { $found[$field] = $value } }
        ReleaseNotesUrl {
          $uri = $null
          if ([uri]::TryCreate([string]$value, 'Absolute', [ref]$uri) -and $uri.Scheme -in 'http', 'https' -and !$uri.UserInfo) { $found[$field] = $uri.AbsoluteUri }
        }
        ReleaseTime {
          # powershell-yaml serializes DateTimeOffset as a mapping. Store UTC DateTime as a YAML timestamp.
          if ($value -is [datetimeoffset]) { $found[$field] = $value.UtcDateTime }
          elseif ($value -is [datetime]) { $found[$field] = $value.ToUniversalTime() }
          elseif ($value -is [string]) {
            $date = [datetimeoffset]::MinValue
            if (($value -match '^\d{4}-\d{2}-\d{2}$|^\d{4}-\d{2}-\d{2}T.+(?:Z|[+-]\d{2}:\d{2})$') -and [datetimeoffset]::TryParse($value, [cultureinfo]::InvariantCulture, 'AssumeUniversal', [ref]$date)) {
              $found[$field] = if ($value.Length -eq 10) { $value } else { $date.UtcDateTime }
            }
          }
        }
      }
    }
  } catch {
    Write-DumplingsTaskWarning -Context $Context -Message 'Could not read optional release metadata' -ErrorRecord $_
  }
  return $found
}

function Register-DumplingsTaskIce {
  <#
  .SYNOPSIS
    Enrich the accepted candidate and describe outstanding metadata to the snapshot writer.
  .PARAMETER Context
    Opted-in package task. Call after checking the version and before completing its update.
  .PARAMETER Target
    PackageIdentifier, PackageVersion, upstream SourceVersion and PackageLocale identifying this release.
  .PARAMETER Lookup
    Non-secret serializable arguments needed to reproduce the request on a later run.
  .PARAMETER Response
    Optional existing source response. Passed only in memory, never to the snapshot writer.
  .PARAMETER GitHubRelease
    Discovery response for Ice.Handler GitHubReleaseBody. Captures the exact tag and, if available, release ID.
  .PARAMETER CurrentState
    Candidate to enrich in place. Pass the update ticket's CandidateState when completing that ticket without a state override.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Task', PositionalBinding = $false)]
  param (
    [Parameter(Mandatory, Position = 0)]$Context,
    [Parameter(Mandatory, ParameterSetName = 'Task', Position = 1)][Collections.IDictionary]$Target,
    [Parameter(Mandatory, ParameterSetName = 'Task', Position = 2)][Collections.IDictionary]$Lookup,
    [Parameter(ParameterSetName = 'Task', Position = 3)]$Response,
    [Parameter(Mandatory, ParameterSetName = 'GitHub')][ValidateNotNull()]$GitHubRelease,
    [Parameter(Position = 4)][ValidateNotNull()][Collections.IDictionary]$CurrentState = $Context.CurrentState
  )

  $policy = $Context.Config.Ice
  if ($Context.Config.StateFormat -ne 2 -or $policy -isnot [Collections.IDictionary]) { throw 'Ice requires StateFormat: 2 and an Ice configuration.' }
  $fields = [string[]]@($policy.Fields | Select-Object -Unique)
  if (!$fields.Count -or @($fields | Where-Object { $_ -cnotin 'ReleaseNotes', 'ReleaseNotesUrl', 'ReleaseTime' }).Count) { throw 'Unsupported Ice.Fields configuration.' }
  $budget = 0
  if (![int]::TryParse([string]$policy.RetryRuns, [ref]$budget) -or $budget -lt 0) { throw 'Ice.RetryRuns must be a nonnegative integer.' }
  if ($PSCmdlet.ParameterSetName -eq 'GitHub') {
    if ($policy.Handler -cne 'GitHubReleaseBody' -or $fields.Count -ne 1 -or $fields[0] -cne 'ReleaseNotes' -or
      $policy.Repository -notmatch '\A[a-z0-9][a-z0-9-]*/(?!\.{1,2}\z)[a-z0-9_.-]+\z') {
      throw '-GitHubRelease requires a valid GitHubReleaseBody configuration for ReleaseNotes.'
    }
    $Target = [ordered]@{
      PackageIdentifier = Get-PackageTaskIdentifier -Config $Context.Config
      PackageVersion    = $CurrentState.RealVersion ?? $CurrentState.Version
      SourceVersion     = $CurrentState.Version
      PackageLocale     = $policy.Locale
    }
    $Lookup = [ordered]@{ Repository = $policy.Repository; Tag = $GitHubRelease.tag_name }
    if ($null -ne $GitHubRelease.id) { $Lookup.ReleaseId = [string]$GitHubRelease.id }
    $Response = $GitHubRelease
  }
  $registeredTarget = [ordered]@{}
  foreach ($key in 'PackageIdentifier', 'PackageVersion', 'SourceVersion', 'PackageLocale') {
    if ($Target[$key] -isnot [string] -or [string]::IsNullOrWhiteSpace($Target[$key])) { throw "Ice target is missing or has an invalid $key." }
    $registeredTarget[$key] = $Target[$key]
  }
  $services = ($Context.PSObject.Properties['Services'])?.Value
  if ($services -is [Collections.IDictionary] -and 'publish' -in $services.psbase.Keys) {
    $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    if (-not $PubProvider -or -not $PubProvider.Contains('GetIceBinding')) {
      throw 'No publication Ice delivery provider is registered.'
    }
    # TaskStateStore carries Target through both the immutable log and the retry queue.
    $registeredTarget.PublicationBindings = @(foreach ($publication in $services['publish']) {
        & $PubProvider['GetIceBinding'] $publication
      })
    if (!$registeredTarget.PublicationBindings.Count) { $budget = 0 }
  } else {
    $LegacyProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Legacy'
    if (-not $LegacyProvider -or -not $LegacyProvider.Contains('GetRepository')) {
      throw 'No legacy manifest submission provider is registered.'
    }
    $registeredTarget.Repository = & $LegacyProvider['GetRepository'] $Context.Config $true
  }
  if ($policy.Locales) {
    if ($policy.Locales -isnot [Collections.IList] -or $Target.PackageLocale -cnotin $policy.Locales) { throw 'Ice target locale is not in Ice.Locales.' }
    # The first configured locale owns release-wide fields. Other locales retry only their own content.
    if ($Target.PackageLocale -cne $policy.Locales[0]) { $fields = [string[]]@($fields -cne 'ReleaseTime') }
  }
  $candidate = $CurrentState
  if ($Target.SourceVersion -cne $candidate.Version -or $Target.PackageVersion -cne ($candidate.RealVersion ?? $candidate.Version)) { throw 'Ice target does not match the candidate version.' }
  $missing = @(foreach ($field in $fields) {
      if ($field -eq 'ReleaseTime') { if (!$candidate.ReleaseTime) { $field } }
      elseif (!@($candidate.Locale | Where-Object { $_.Locale -eq $Target.PackageLocale -and $_.Key -ceq $field -and $_.Value }).Count) { $field }
    })
  $found = Invoke-TaskIceLookup -Context $Context -Target $Target -Lookup $Lookup -Fields $missing -Response $Response
  foreach ($field in $found.psbase.Keys) {
    if ($field -eq 'ReleaseTime') { $candidate.ReleaseTime = $found[$field] }
    else {
      $entry = @($candidate.Locale | Where-Object { $_.Locale -eq $Target.PackageLocale -and $_.Key -ceq $field })
      if ($entry.Count) { $entry[0].Value = $found[$field] }
      else { $candidate.Locale += [ordered]@{ Locale = $Target.PackageLocale; Key = $field; Value = $found[$field] } }
    }
  }
  $registration = [ordered]@{
    Target = $registeredTarget; Lookup = $Lookup; Fields = $fields; RetryRuns = $budget
    MissingFields = [string[]]@($missing | Where-Object { !$found.Contains($_) })
  }
  if ($policy.Locales) {
    $byLocale = @{}
    foreach ($item in $Context.IceSnapshot) {
      if ($item.Target.PackageIdentifier -ceq $Target.PackageIdentifier -and $item.Target.SourceVersion -ceq $Target.SourceVersion -and $item.Target.PackageVersion -ceq $Target.PackageVersion) {
        $byLocale[$item.Target.PackageLocale] = $item
      }
    }
    $byLocale[$Target.PackageLocale] = $registration
    $Context.IceSnapshot = @(foreach ($locale in $policy.Locales) { if ($byLocale.ContainsKey($locale)) { $byLocale[$locale] } })
  } else { $Context.IceSnapshot = $registration }
}

function Invoke-DumplingsTaskIce {
  <#
  .SYNOPSIS
    Retry pending release metadata before discovery, including runs that discover no new version.
  .PARAMETER Context
    Package task owning Data.yaml and Ice.ps1. Only StateFormat 2 tasks with Ice enabled participate.
  .PARAMETER RunId
    Task invocation ID. A second call with the same ID cannot spend a second lookup attempt.
  .PARAMETER RetryExhaustedSnapshotId
    Snapshot ID currently recorded on an exhausted queue row. With RetryExhaustedLocale,
    allow one explicit lookup without restoring the row's scheduled retry budget.
  .PARAMETER RetryExhaustedLocale
    Exact locale of the exhausted row. Does not retry other releases or locales.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Scheduled')]
  param (
    [Parameter(Mandatory, Position = 0)]$Context,
    [Parameter(Mandatory, Position = 1)][string]$RunId,
    [Parameter(Mandatory, ParameterSetName = 'RetryExhausted')][ValidateRange(1, [long]::MaxValue)][long]$RetryExhaustedSnapshotId,
    [Parameter(Mandatory, ParameterSetName = 'RetryExhausted')][ValidateNotNullOrEmpty()][string]$RetryExhaustedLocale
  )

  if ($Context.Config.StateFormat -ne 2 -or !$Context.Config.Ice) { return }
  $pref = $Global:DumplingsPreference
  if (!$pref.Dry -and !$pref.EnableWrite) { return }
  $data = Get-DumplingsTaskData -Context $Context
  if ($pref.Dry) { $data = Copy-Object $data }
  $items = $data.PendingMetadata
  $retryExhausted = $PSCmdlet.ParameterSetName -eq 'RetryExhausted'
  if ($retryExhausted) {
    $items = @($items | Where-Object { $_.SnapshotId -eq $RetryExhaustedSnapshotId -and $_.Target.PackageLocale -ceq $RetryExhaustedLocale })
    if ($items.Count -ne 1 -or $items[0].RemainingRuns -ne 0 -or !$items[0].PendingFields.Count) { return }
  }
  foreach ($item in $items) {
    if (!$item -or $item.LastRunId -ceq $RunId) { continue }
    $scoped = 'PublicationBindings' -in $item.Target.psbase.Keys
    if ($scoped -and !$item.Target.PublicationBindings.Count) { continue }
    if (($retryExhausted -or $item.RemainingRuns -gt 0) -and $item.PendingFields.Count) {
      $item.LastRunId = $RunId
      $found = Invoke-TaskIceLookup -Context $Context -Target $item.Target -Lookup $item.Lookup -Fields $item.PendingFields
      if (!$retryExhausted) { $item.RemainingRuns = [int]$item.RemainingRuns - 1 }
      $item.PendingFields = [string[]]@($item.PendingFields | Where-Object { !$found.Contains($_) })
      foreach ($field in $found.psbase.Keys) { $item['Values'][$field] = $found[$field] }
      if (!$pref.Dry) { Save-DumplingsTaskData -Context $Context }
      if (!$item.RemainingRuns -and $item.PendingFields.Count) {
        Write-DumplingsTaskLog -Context $Context -Level Warning -Message "Deferred lookup exhausted for $($item.Target.PackageVersion): $($item.PendingFields -join ', ')"
      }
    }
    if (!$pref.EnableSubmit -or !$item['Values'].psbase.Count -or (!$scoped -and $item.DeliveryStatus -eq 'Conflict')) { continue }
    try {
      $outcome = if ($scoped) {
        $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
        if (-not $PubProvider -or -not $PubProvider.Contains('SubmitIceMetadata')) {
          throw 'No publication Ice delivery provider is registered.'
        }
        & $PubProvider['SubmitIceMetadata'] $Context $item $item['Values']
      } else {
        $LegacyProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Legacy'
        if (-not $LegacyProvider -or -not $LegacyProvider.Contains('SubmitIceMetadata')) {
          throw 'No legacy Ice delivery provider is registered.'
        }
        & $LegacyProvider['SubmitIceMetadata'] $Context $item $item['Values']
      }
      if ($outcome -notin 'Delivered', 'Conflict', 'Pending', 'DryRun') { throw 'Invalid deferred metadata delivery outcome.' }
    } catch {
      Write-DumplingsTaskWarning -Context $Context -Message "Deferred metadata delivery for $($item.Target.PackageVersion) will be retried" -ErrorRecord $_
      continue
    }
    if ($outcome -in 'Delivered', 'Conflict' -or ($scoped -and $outcome -eq 'Pending')) {
      $previousOutcome = $item.DeliveryStatus
      $item.DeliveryStatus = $outcome
      if ($outcome -eq 'Delivered') { $item['Values'] = [ordered]@{} }
      elseif ($outcome -eq 'Conflict' -and (!$scoped -or $previousOutcome -ne 'Conflict')) { Write-DumplingsTaskLog -Context $Context -Level Warning -Message "Deferred metadata for $($item.Target.PackageIdentifier) $($item.Target.PackageVersion) [$($item.Target.PackageLocale)] conflicts with the delivery target. Review the saved fields in Data.yaml: $($item['Values'].psbase.Keys -join ', ')." }
      if (!$pref.Dry) { Save-DumplingsTaskData -Context $Context }
    }
  }
}

Export-ModuleMember -Function Register-DumplingsTaskIce, Invoke-DumplingsTaskIce
