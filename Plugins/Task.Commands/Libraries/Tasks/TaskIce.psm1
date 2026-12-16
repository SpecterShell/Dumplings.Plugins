# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

function Get-TaskIceField {
  param ($Target, [Parameter(Mandatory)][string]$Name)
  if ($null -eq $Target) { return $null }
  if ($Target -is [Collections.Generic.IReadOnlyDictionary[string, object]]) {
    [object]$Found = $null
    if ($Target.TryGetValue($Name, [ref]$Found)) { return , $Found }
    return $null
  }
  if ($Target -is [Collections.IDictionary]) {
    if ($Target.Contains($Name)) { return , $Target[$Name] }
    return $null
  }
  $Prop = $Target.PSObject.Properties[$Name]
  if ($null -ne $Prop) { return , $Prop.Value }
  return $null
}

function Set-TaskIceField {
  param ($Target, [Parameter(Mandatory)][string]$Name, $Value)
  if ($Target -is [Collections.IDictionary]) {
    $Target[$Name] = $Value
  } else {
    $Target | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force -ErrorAction Stop
  }
}

function Invoke-TaskIceLookup {
  param($Context, $Target, $Lookup, [string[]]$Fields, $Response, [ref]$HandlerError)

  $found = [ordered]@{}
  if (!$Fields.Count) { return $found }
  try {
    # The current task config selects trusted code. Saved metadata supplies only arguments.
    $config = Get-TaskIceField $Context Config
    $ice = Get-TaskIceField $config Ice
    $handler = [string](Get-TaskIceField $ice Handler)
    $taskPath = [string](Get-TaskIceField $Context Path)
    $result = switch -CaseSensitive ($handler) {
      '' { & (Join-Path $taskPath 'Ice.ps1') -Target $Target -Lookup $Lookup -Fields $Fields -Response $Response }
      TaskDependency {
        $provider = [string](Get-TaskIceField $ice ProviderTask)
        $rawDependsOn = Get-TaskIceField $config DependsOn
        $dependsOn = if ($null -ne $rawDependsOn) { @($rawDependsOn) } else { @() }
        if ($provider -cnotmatch '^#[A-Za-z0-9][A-Za-z0-9._-]*$' -or $provider -cnotin $dependsOn) {
          throw 'Ice.ProviderTask must name a declared shared task dependency.'
        }
        & (Join-Path (Split-Path -Parent $taskPath) "$provider/Ice.ps1") -Target $Target -Lookup $Lookup -Fields $Fields -Response $Response
      }
      GitHubReleaseBody {
        $tagOptions = @{}
        if ($ice -is [Collections.IDictionary] -and $ice.Contains('TagPrefix')) { $tagOptions.TagPrefix = $ice['TagPrefix'] }
        elseif ($null -ne $ice -and $null -ne $ice.PSObject.Properties['TagPrefix']) { $tagOptions.TagPrefix = $ice.PSObject.Properties['TagPrefix'].Value }
        $repo = [string](Get-TaskIceField $ice Repository)
        & (Join-Path $PSScriptRoot '../../Assets/Ice/GitHubReleaseBody.ps1') -Repository $repo -Target $Target -Lookup $Lookup -Fields $Fields -Response $Response @tagOptions
      }
      default { throw 'Unsupported Ice.Handler.' }
    }
    if ($result -isnot [Collections.IDictionary]) { throw 'The Ice handler must return one dictionary.' }
    foreach ($field in $Fields) {
      $value = Get-TaskIceField $result $field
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
    if ($null -ne $HandlerError) {
      $HandlerError.Value = $_
    } else {
      Write-DumplingsTaskWarning -Context $Context -Message 'Could not read optional release metadata' -ErrorRecord $_
    }
  }
  return $found
}

function Assert-TaskIcePolicy {
  param ([Collections.IDictionary]$Config, [switch]$RequireGitHubReleaseBody)
  $policy = Get-TaskIceField $Config Ice
  $stateFormat = Get-TaskIceField $Config StateFormat
  if ($stateFormat -is [bool] -or $stateFormat -ne 2 -or $policy -isnot [Collections.IDictionary]) {
    throw 'Ice requires StateFormat: 2 and an Ice configuration.'
  }
  $rawFields = Get-TaskIceField $policy Fields
  [string[]]$fields = if ($null -ne $rawFields) { @(@($rawFields) | Select-Object -Unique) } else { @() }
  if (!$fields.Count -or @($fields | Where-Object { $_ -cnotin 'ReleaseNotes', 'ReleaseNotesUrl', 'ReleaseTime' }).Count) {
    throw 'Unsupported Ice.Fields configuration.'
  }
  $budget = 0
  if (![int]::TryParse([string](Get-TaskIceField $policy RetryRuns), [ref]$budget) -or $budget -lt 0) {
    throw 'Ice.RetryRuns must be a nonnegative integer.'
  }
  $handler = [string](Get-TaskIceField $policy Handler)
  if ($handler -cnotin '', 'TaskDependency', 'GitHubReleaseBody') {
    throw 'Unsupported Ice.Handler.'
  }
  if ($RequireGitHubReleaseBody -or $handler -ceq 'GitHubReleaseBody') {
    $rawRepo = Get-TaskIceField $policy Repository
    $rawLocale = Get-TaskIceField $policy Locale
    if ($handler -cne 'GitHubReleaseBody' -or $fields.Count -ne 1 -or $fields[0] -cne 'ReleaseNotes' -or
      $rawRepo -isnot [string] -or $rawRepo -notmatch '\A[a-z0-9][a-z0-9-]*/(?!\.{1,2}\z)[a-z0-9_.-]+\z' -or
      $rawLocale -isnot [string] -or [string]::IsNullOrWhiteSpace($rawLocale)) {
      throw '-GitHubRelease requires a valid GitHubReleaseBody configuration for ReleaseNotes.'
    }
  }
  return [ordered]@{
    Policy  = $policy
    Fields  = $fields
    Budget  = $budget
    Handler = $handler
  }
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
    Candidate to enrich in place. Omit to automatically target the active uncompleted PendingTaskUpdate.CandidateState
    (or Context.CurrentState for legacy tasks without a pending update). Cannot be combined with -Update.
  .PARAMETER Update
    Explicit uncompleted, accepted task update returned by Get-DumplingsTaskUpdate on this context.
    Cannot be combined with -CurrentState.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Task', PositionalBinding = $false)]
  param (
    [Parameter(Mandatory, Position = 0)]$Context,
    [Parameter(Mandatory, ParameterSetName = 'Task', Position = 1)][Collections.IDictionary]$Target,
    [Parameter(Mandatory, ParameterSetName = 'Task', Position = 2)][Collections.IDictionary]$Lookup,
    [Parameter(ParameterSetName = 'Task', Position = 3)]$Response,
    [Parameter(Mandatory, ParameterSetName = 'GitHub')][ValidateNotNull()]$GitHubRelease,
    [Parameter(Position = 4)][ValidateNotNull()][Collections.IDictionary]$CurrentState,
    [Parameter()][ValidateNotNull()]$Update
  )

  $hasUpdate = $PSBoundParameters.ContainsKey('Update')
  $hasCurrentState = $PSBoundParameters.ContainsKey('CurrentState')
  if ($hasUpdate -and $hasCurrentState) { throw 'Specify either -Update or -CurrentState, not both.' }

  $pending = Get-TaskIceField $Context PendingTaskUpdate
  if ($hasUpdate) {
    if (-not [object]::ReferenceEquals($pending, $Update)) {
      throw 'Task update belongs to another task or has been superseded by a newer check.'
    }
    if ([bool](Get-TaskIceField $Update Completed)) {
      throw 'Cannot register Ice metadata against a completed task update.'
    }
    if (-not [bool](Get-TaskIceField $Update Accepted)) {
      throw 'Cannot register Ice metadata against a rejected task update.'
    }
    $CurrentState = Get-TaskIceField $Update CandidateState
    if ($CurrentState -isnot [Collections.IDictionary]) {
      throw 'Task update does not contain a valid CandidateState dictionary.'
    }
  } elseif ($hasCurrentState) {
    if ($null -ne $pending -and -not [bool](Get-TaskIceField $pending Completed) -and -not [bool](Get-TaskIceField $pending Accepted)) {
      throw 'Cannot register Ice metadata against a rejected pending task update.'
    }
  } elseif ($null -ne $pending -and -not [bool](Get-TaskIceField $pending Completed)) {
    if (-not [bool](Get-TaskIceField $pending Accepted)) {
      throw 'Cannot register Ice metadata against a rejected pending task update.'
    }
    $CurrentState = Get-TaskIceField $pending CandidateState
    if ($CurrentState -isnot [Collections.IDictionary]) {
      throw 'Pending task update does not contain a valid CandidateState dictionary.'
    }
  } else {
    $CurrentState = Get-TaskIceField $Context CurrentState
    if ($CurrentState -isnot [Collections.IDictionary]) {
      throw 'Task context does not contain a valid CurrentState dictionary.'
    }
  }

  $config = Get-TaskIceField $Context Config
  $validatedPolicy = Assert-TaskIcePolicy -Config $config -RequireGitHubReleaseBody:($PSCmdlet.ParameterSetName -eq 'GitHub')
  $policy = $validatedPolicy.Policy
  [string[]]$fields = $validatedPolicy.Fields
  $budget = [int]$validatedPolicy.Budget
  $candidateVersion = Get-TaskIceField $CurrentState Version
  $candidateRealVersion = Get-TaskIceField $CurrentState RealVersion
  $candidateEffectiveVersion = if ($null -ne $candidateRealVersion) { $candidateRealVersion } else { $candidateVersion }
  if ($PSCmdlet.ParameterSetName -eq 'GitHub') {
    $policyRepo = [string](Get-TaskIceField $policy Repository)
    $Target = [ordered]@{
      PackageIdentifier = Get-PackageTaskIdentifier -Config $config
      PackageVersion    = $candidateEffectiveVersion
      SourceVersion     = $candidateVersion
      PackageLocale     = Get-TaskIceField $policy Locale
    }
    $releaseTag = Get-TaskIceField $GitHubRelease tag_name
    $releaseId = Get-TaskIceField $GitHubRelease id
    $Lookup = [ordered]@{ Repository = $policyRepo; Tag = $releaseTag }
    if ($null -ne $releaseId) { $Lookup.ReleaseId = [string]$releaseId }
    $Response = $GitHubRelease
  }
  $registeredTarget = [ordered]@{}
  foreach ($key in 'PackageIdentifier', 'PackageVersion', 'SourceVersion', 'PackageLocale') {
    $val = Get-TaskIceField $Target $key
    if ($val -isnot [string] -or [string]::IsNullOrWhiteSpace($val)) { throw "Ice target is missing or has an invalid $key." }
    $registeredTarget[$key] = $val
  }
  $services = Get-TaskIceField $Context Services
  $hasPublish = $false
  $publishBindings = $null
  if ($services -is [Collections.Generic.IReadOnlyDictionary[string, object]]) {
    [object]$foundPub = $null
    if ($services.TryGetValue('publish', [ref]$foundPub)) {
      $hasPublish = $true
      $publishBindings = $foundPub
    }
  } elseif ($services -is [Collections.IDictionary] -and 'publish' -in $services.psbase.Keys) {
    $hasPublish = $true
    $publishBindings = $services['publish']
  }
  if ($hasPublish) {
    $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    if (-not $PubProvider -or -not $PubProvider.Contains('GetIceBinding')) {
      throw 'No publication Ice delivery provider is registered.'
    }
    $selectedPublish = if ($PubProvider.Contains('SelectPublications')) {
      @(& $PubProvider['SelectPublications'] @($publishBindings) $config)
    } else {
      @($publishBindings | Where-Object { $null -ne $_ })
    }
    # TaskStateStore carries Target through both the immutable log and the retry queue.
    $registeredTarget.PublicationBindings = @(foreach ($publication in $selectedPublish) {
        if ($null -ne $publication) { & $PubProvider['GetIceBinding'] $publication }
      })
    if (!$registeredTarget.PublicationBindings.Count) { $budget = 0 }
  } else {
    $LegacyProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Legacy'
    if (-not $LegacyProvider -or -not $LegacyProvider.Contains('GetRepository')) {
      throw 'No legacy manifest submission provider is registered.'
    }
    $registeredTarget.Repository = & $LegacyProvider['GetRepository'] $config $true
  }
  $policyLocales = Get-TaskIceField $policy Locales
  if ($policyLocales) {
    if ($policyLocales -isnot [Collections.IList] -or $registeredTarget.PackageLocale -cnotin $policyLocales) { throw 'Ice target locale is not in Ice.Locales.' }
    # The first configured locale owns release-wide fields. Other locales retry only their own content.
    if ($registeredTarget.PackageLocale -cne $policyLocales[0]) { $fields = [string[]]@($fields -cne 'ReleaseTime') }
  }
  $candidate = $CurrentState
  if ($registeredTarget.SourceVersion -cne $candidateVersion -or $registeredTarget.PackageVersion -cne $candidateEffectiveVersion) { throw 'Ice target does not match the candidate version.' }
  $rawCandidateLocale = Get-TaskIceField $candidate Locale
  $candidateLocale = if ($null -ne $rawCandidateLocale) { @($rawCandidateLocale) } else { @() }
  $candidateReleaseTime = Get-TaskIceField $candidate ReleaseTime
  $missing = @(foreach ($field in $fields) {
      if ($field -eq 'ReleaseTime') { if (!$candidateReleaseTime) { $field } }
      elseif (!@($candidateLocale | Where-Object { (Get-TaskIceField $_ Locale) -eq $registeredTarget.PackageLocale -and (Get-TaskIceField $_ Key) -ceq $field -and (Get-TaskIceField $_ Value) }).Count) { $field }
    })
  $found = Invoke-TaskIceLookup -Context $Context -Target $registeredTarget -Lookup $Lookup -Fields $missing -Response $Response
  $targetsToUpdate = [Collections.Generic.List[object]]::new()
  $targetsToUpdate.Add($candidate)
  if (-not $PSBoundParameters.ContainsKey('CurrentState') -and -not $PSBoundParameters.ContainsKey('Update') -and
    $null -ne $pending -and [bool](Get-TaskIceField $pending RecordCheckFromContext)) {
    $rawContextCurrentState = Get-TaskIceField $Context CurrentState
    if ($rawContextCurrentState -is [Collections.IDictionary] -and -not [object]::ReferenceEquals($candidate, $rawContextCurrentState)) {
      $ctxVersion = Get-TaskIceField $rawContextCurrentState Version
      $ctxRealVersion = Get-TaskIceField $rawContextCurrentState RealVersion
      if ($ctxVersion -ceq $candidateVersion -and $ctxRealVersion -ceq $candidateRealVersion) {
        $targetsToUpdate.Add($rawContextCurrentState)
      }
    }
  }
  foreach ($targetState in $targetsToUpdate) {
    foreach ($field in $found.psbase.Keys) {
      if ($field -eq 'ReleaseTime') { $targetState['ReleaseTime'] = $found[$field] }
      else {
        $rawCurrentLocales = Get-TaskIceField $targetState Locale
        $currentLocales = if ($null -ne $rawCurrentLocales) { @($rawCurrentLocales) } else { @() }
        $entry = @($currentLocales | Where-Object { (Get-TaskIceField $_ Locale) -eq $registeredTarget.PackageLocale -and (Get-TaskIceField $_ Key) -ceq $field })
        if ($entry.Count) { $entry[0]['Value'] = $found[$field] }
        else { $targetState['Locale'] = @($currentLocales) + @([ordered]@{ Locale = $registeredTarget.PackageLocale; Key = $field; Value = $found[$field] }) }
      }
    }
  }
  $registration = [ordered]@{
    Target = $registeredTarget; Lookup = $Lookup; Fields = $fields; RetryRuns = $budget
    MissingFields = [string[]]@($missing | Where-Object { !$found.Contains($_) })
  }
  if ($policyLocales) {
    $byLocale = @{}
    $rawSnapshots = Get-TaskIceField $Context IceSnapshot
    $existingSnapshots = if ($null -ne $rawSnapshots) { @($rawSnapshots) } else { @() }
    foreach ($item in $existingSnapshots) {
      if ($null -eq $item) { continue }
      if ($item.Target.PackageIdentifier -ceq $registeredTarget.PackageIdentifier -and $item.Target.SourceVersion -ceq $registeredTarget.SourceVersion -and $item.Target.PackageVersion -ceq $registeredTarget.PackageVersion) {
        $byLocale[$item.Target.PackageLocale] = $item
      }
    }
    $byLocale[$registeredTarget.PackageLocale] = $registration
    $orderedSnapshots = @(foreach ($locale in $policyLocales) { if ($byLocale.ContainsKey($locale)) { $byLocale[$locale] } })
    Set-TaskIceField -Target $Context -Name IceSnapshot -Value $orderedSnapshots
  } else { Set-TaskIceField -Target $Context -Name IceSnapshot -Value $registration }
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

function Invoke-DumplingsTaskIcePreview {
  <#
  .SYNOPSIS
    Run a task's configured Ice handler without discovery, installer downloads, state writes, or submissions.
  .DESCRIPTION
    Executes trusted task Ice handlers using the same dispatch, DependsOn validation, locale ordering,
    first-locale ReleaseTime ownership, and field parsing as Register-DumplingsTaskIce.
    When -OfflineOnly is specified, only GitHubReleaseBody with a supplied -Response is permitted.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$TaskPath,
    [Parameter(Mandatory)][Collections.IDictionary]$Config,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$PackageVersion,
    [string]$SourceVersion,
    [string[]]$Locale,
    [string[]]$Fields,
    [Collections.IDictionary]$Lookup,
    [string]$Tag,
    $Response,
    [switch]$OfflineOnly
  )

  $validatedPolicy = Assert-TaskIcePolicy -Config $Config
  $policy = $validatedPolicy.Policy
  [string[]]$configuredFields = $validatedPolicy.Fields
  $handler = $validatedPolicy.Handler
  [string[]]$effectiveFields = if ($PSBoundParameters.ContainsKey('Fields') -and $Fields.Count) {
    [string[]]$selected = @($Fields | Select-Object -Unique)
    if (@($selected | Where-Object { $_ -cnotin 'ReleaseNotes', 'ReleaseNotesUrl', 'ReleaseTime' }).Count) {
      throw 'Unsupported preview -Fields value.'
    }
    foreach ($f in $selected) {
      if ($f -cnotin $configuredFields) { throw "Requested preview field '$f' is not configured in Ice.Fields." }
    }
    $selected
  } else {
    $configuredFields
  }

  $effectiveSourceVersion = if ([string]::IsNullOrWhiteSpace($SourceVersion)) { $PackageVersion } else { $SourceVersion }
  $packageId = Get-PackageTaskIdentifier -Config $Config -Fallback ([IO.Path]::GetFileName($TaskPath.TrimEnd('\', '/')))

  $policyLocales = Get-TaskIceField $policy Locales
  $policyLocale = [string](Get-TaskIceField $policy Locale)
  [string[]]$orderedConfiguredLocales = if ($policyLocales) {
    if ($policyLocales -isnot [Collections.IList] -or $policyLocales.Count -eq 0) { throw 'Ice.Locales must be a non-empty list.' }
    @($policyLocales | ForEach-Object { [string]$_ })
  } elseif (-not [string]::IsNullOrWhiteSpace($policyLocale)) {
    @($policyLocale)
  } else {
    @('en-US')
  }

  [string[]]$targetLocales = if ($PSBoundParameters.ContainsKey('Locale') -and $Locale.Count) {
    if ($policyLocales) {
      foreach ($loc in $Locale) {
        if ($loc -cnotin $orderedConfiguredLocales) { throw "Requested locale '$loc' is not in Ice.Locales." }
      }
    }
    @($Locale | Select-Object -Unique)
  } else {
    $orderedConfiguredLocales
  }

  $effectiveLookup = [ordered]@{}
  if ($null -ne $Lookup) {
    foreach ($entry in $Lookup.GetEnumerator()) { $effectiveLookup[$entry.Key] = $entry.Value }
  }
  if ($handler -ceq 'GitHubReleaseBody') {
    $repo = [string](Get-TaskIceField $policy Repository)
    if ($repo -notmatch '\A[a-z0-9][a-z0-9-]*/(?!\.{1,2}\z)[a-z0-9_.-]+\z') {
      throw 'GitHubReleaseBody requires a valid Ice.Repository (owner/repo).'
    }
    if (-not $effectiveLookup.Contains('Repository')) { $effectiveLookup['Repository'] = $repo }
    if (-not [string]::IsNullOrWhiteSpace($Tag)) { $effectiveLookup['Tag'] = $Tag }
    elseif (-not $effectiveLookup.Contains('Tag')) {
      $respTag = Get-TaskIceField $Response tag_name
      if ($respTag -is [string] -and -not [string]::IsNullOrWhiteSpace($respTag)) {
        $effectiveLookup['Tag'] = $respTag
      } else {
        $prefix = Get-TaskIceField $policy TagPrefix
        $effectiveLookup['Tag'] = if ($prefix -is [string] -and -not [string]::IsNullOrWhiteSpace($prefix)) { "$prefix$effectiveSourceVersion" } else { "v$effectiveSourceVersion" }
      }
    }
    if (-not $effectiveLookup.Contains('ReleaseId')) {
      $respId = Get-TaskIceField $Response id
      if ($null -ne $respId) { $effectiveLookup['ReleaseId'] = [string]$respId }
    }
  } elseif (-not [string]::IsNullOrWhiteSpace($Tag) -and -not $effectiveLookup.Contains('Tag')) {
    $effectiveLookup['Tag'] = $Tag
  }

  if ($OfflineOnly) {
    if ($handler -cne 'GitHubReleaseBody') {
      throw "OfflineOnly preview only permits the built-in GitHubReleaseBody handler with a supplied -Response; task uses handler '$(if ($handler) { $handler } else { 'Ice.ps1' })'."
    }
    if ($null -eq $Response) {
      throw 'OfflineOnly preview requires a supplied -Response object.'
    }
  }

  $previewContext = [ordered]@{
    Name   = [IO.Path]::GetFileName($TaskPath.TrimEnd('\', '/'))
    Path   = $TaskPath
    Config = $Config
  }

  $results = [Collections.Generic.List[object]]::new()
  foreach ($loc in $targetLocales) {
    $localeFields = $effectiveFields
    if ($policyLocales -and $loc -cne $orderedConfiguredLocales[0]) {
      $localeFields = [string[]]@($effectiveFields -cne 'ReleaseTime')
    }
    $target = [ordered]@{
      PackageIdentifier = $packageId
      PackageVersion    = $PackageVersion
      SourceVersion     = $effectiveSourceVersion
      PackageLocale     = $loc
    }
    $errRef = $null
    $found = Invoke-TaskIceLookup -Context $previewContext -Target $target -Lookup $effectiveLookup -Fields $localeFields -Response $Response -HandlerError ([ref]$errRef)
    $missing = [string[]]@($localeFields | Where-Object { -not $found.Contains($_) })
    $results.Add([ordered]@{
        Locale          = $loc
        Handler         = if ($handler) { $handler } else { 'Ice.ps1' }
        FieldsRequested = $localeFields
        Found           = $found
        MissingFields   = $missing
        Error           = if ($null -ne $errRef) { [string]$errRef.Exception.Message } else { $null }
      })
  }
  return , $results.ToArray()
}

Export-ModuleMember -Function Register-DumplingsTaskIce, Invoke-DumplingsTaskIce, Invoke-DumplingsTaskIcePreview
