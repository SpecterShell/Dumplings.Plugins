# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Import-Module (Join-Path $PSScriptRoot 'TaskArtifactOwner.psm1') -Scope Local -ErrorAction Stop

function Compare-PackageTaskState {
  <#
  .SYNOPSIS
    Stream the ordered log messages and status additions for one ordinary comparison.
  .DESCRIPTION
    First observation is an input: legacy tasks already have New in their status list.
    Each event logs before appending its flags. Neither snapshot is changed.
  .PARAMETER CurrentState
    Candidate version and installer entries.
  .PARAMETER LastState
    Persisted snapshot, unused for the first observation.
  .PARAMETER New
    The task has no prior observation.
  .PARAMETER Force
    Emit the legacy forced-update flags after validating the candidate.
  .PARAMETER CheckVersionOnly
    Omit installer URL checks and source-identity diagnostics.
  .OUTPUTS
    Zero or more dictionaries with optional Message, Level and Flags, in legacy execution order.
  #>
  param ($CurrentState, $LastState, [bool]$New, [bool]$Force, [bool]$CheckVersionOnly)

  if (-not $CurrentState.Contains('Version')) { throw 'The current state does not contain Version' }
  if ([string]::IsNullOrWhiteSpace($CurrentState.Version)) { throw 'The current state has an empty Version' }
  if (-not $CheckVersionOnly) {
    $InstallerCount = @($CurrentState.Installer).Count
    $InstallerIndex = 0
    foreach ($Entry in $CurrentState.Installer) {
      $InstallerIndex++
      $SelectorParts = @(foreach ($Key in 'Architecture', 'Scope', 'InstallerLocale', 'InstallerType', 'NestedInstallerType') {
          if ($Entry -is [Collections.IDictionary] -and $Entry.Contains($Key) -and -not [string]::IsNullOrWhiteSpace([string]$Entry[$Key])) { "${Key}=$($Entry[$Key])" }
        })
      $InstallerLabel = "Installer #${InstallerIndex}/${InstallerCount}" + ($SelectorParts.Count ? " ($($SelectorParts -join ', '))" : '')
      if (-not $Entry.Contains('InstallerUrl')) { throw "[$InstallerLabel] One of the installer entries in the current state does not contain InstallerUrl" }
      if ([string]::IsNullOrWhiteSpace($Entry.InstallerUrl)) { throw "[$InstallerLabel] One of the installer entries in the current state has an empty InstallerUrl" }
    }
  }

  if ($Force) {
    return @{ Message = 'Skip checking states'; Level = 'Info'; Flags = [string[]]@('Changed', 'Updated') }
  }
  if ($New) {
    return @{ Message = 'New task'; Level = 'Info' }
  }

  $Comparison = ([ChunkVersion]$CurrentState.Version).CompareTo([ChunkVersion]$LastState.Version)
  if ($Comparison -lt 0) {
    @{ Message = "Rollbacked: $($LastState.Version) `u{2192} $($CurrentState.Version)"; Level = 'Warning'; Flags = [string[]]@('Rollbacked') }
  }
  if ($Comparison -gt 0) {
    @{ Message = "Updated: $($LastState.Version) `u{2192} $($CurrentState.Version)"; Level = 'Info'; Flags = [string[]]@('Updated') }
  }
  if (-not $CheckVersionOnly) {
    if ($Comparison -ge 0 -and (Compare-Object $LastState $CurrentState -Property { $_.Installer.InstallerUrl } -CaseSensitive)) {
      @{ Message = $Comparison -eq 0 ? 'Installer URLs changed' : $null; Level = 'Info'; Flags = [string[]]@('Changed') }
    }
    $Identities = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Entry in $LastState.Installer) {
      if ([string]::IsNullOrWhiteSpace($Entry.InstallerUrl)) { continue }
      $Identity = Get-InstallerSourceIdentity -Uri $Entry.InstallerUrl
      if ($Identity) { $null = $Identities.Add($Identity) }
    }
    if ($Identities.Count) {
      $Label = $Identities.Count -eq 1 ? 'identity' : 'identities'
      $Index = 0
      foreach ($Entry in $CurrentState.Installer) {
        $Index++
        $Identity = Get-InstallerSourceIdentity -Uri $Entry.InstallerUrl
        if ($Identity -and -not $Identities.Contains($Identity)) {
          @{ Message = "[Installer #${Index}/$($CurrentState.Installer.Count)] The installer source $Label '$($Identities -join "', '")' changed to '$Identity'"; Level = 'Warning' }
        }
      }
    }
  }
}

function Get-DumplingsTaskStatus {
  <#
  .SYNOPSIS
    Compare the task's current state and append its legacy status flags and logs.
  .PARAMETER Context
    Task whose current and last states are compared. No pending decision is issued.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ([Parameter(Mandatory)]$Context)

  $Arguments = @{
    CurrentState = $Context.CurrentState; LastState = $Context.LastState
    New = $Context.Status.Contains('New'); Force = [bool]$Global:DumplingsPreference.Force
    CheckVersionOnly = [bool]$Context.Config.CheckVersionOnly
  }
  Compare-PackageTaskState @Arguments | ForEach-Object {
    if ($_.Message) { Write-DumplingsTaskLog -Context $Context -Message $_.Message -Level $_.Level }
    if ($_.Flags) { $Context.Status.AddRange($_.Flags) }
  }
  return ($Context.Status -join '|')
}

function Get-TaskUpdateField {
  param ($Target, [Parameter(Mandatory)][string]$Name)
  if ($null -eq $Target) { return $null }
  if ($Target -is [Collections.IDictionary]) {
    if ($Target.Contains($Name)) { return , $Target[$Name] }
    return $null
  }
  $Prop = $Target.PSObject.Properties[$Name]
  if ($null -ne $Prop) { return , $Prop.Value }
  return $null
}

function Set-TaskUpdateField {
  param ($Target, [Parameter(Mandatory)][string]$Name, $Value)
  if ($Target -is [Collections.IDictionary]) {
    $Target[$Name] = $Value
  } else {
    $Target | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force -ErrorAction Stop
  }
}

function Get-TaskUpdateArtifactOwner {
  param ($Context, [switch]$Required)

  $OwnerType = ([Management.Automation.PSTypeName]'Dumplings.Tasks.TaskArtifactOwner').Type
  if ($OwnerType -and $Context.ArtifactOwner -is $OwnerType) {
    if ($Context.ArtifactOwner.IsDisposed) { throw 'The task artifact owner has been disposed.' }
    return $Context.ArtifactOwner
  }
  if (-not $Required) { return }
  throw 'Tracked decisions require a task context with an ArtifactOwner for tracking file cleanup.'
}

function Get-DumplingsTaskUpdate {
  <#
  .SYNOPSIS
    Compare a candidate release without applying it or invoking publishing effects.
  .PARAMETER Context
    Task context whose ArtifactOwner manages the lifetime of accepted tracking downloads.
    PendingTaskUpdate identifies the latest decision by reference, separately from legacy checks.
  .PARAMETER CurrentState
    Candidate to check. Defaults to the context's current state. The returned candidate is detached.
  .PARAMETER LastState
    Prior snapshot. Omit to use the context's prior state; pass null for a first observation.
  .PARAMETER InstallerTracking
    Get-PackageTaskInstallerUpdate options. Only this parameter set probes or downloads installers.
    Custom callback paths are borrowed unless the callback transfers ownership.
  .PARAMETER Force
    Ignore prior evidence. Defaults to the runner's Force preference.
  .PARAMETER CheckVersionOnly
    Skip ordinary URL validation, comparison and source warnings. Defaults to task configuration.
  .PARAMETER RecordCheck
    For an ordinary task, record its status and comparison log immediately so they survive an error during enrichment.
    Does not adopt the candidate, write state, queue a notification or submit. Omit for a detached comparison.
  .OUTPUTS
    A decision with ordered StatusFlags, action flags before permission gates, and diagnostic warnings.
    Tracked decisions also expose the artifact records, URL-to-file map and hash evidence.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Ordinary')]
  param (
    [Parameter(Mandatory)]$Context,
    [ValidateNotNull()][Collections.IDictionary]$CurrentState = $Context.CurrentState,
    [AllowNull()][Collections.IDictionary]$LastState = $Context.LastState,
    [Parameter(Mandatory, ParameterSetName = 'Tracked')][Collections.IDictionary]$InstallerTracking,
    [Parameter(ParameterSetName = 'Ordinary')][switch]$RecordCheck,
    [switch]$Force = [bool]$Global:DumplingsPreference.Force,
    [switch]$CheckVersionOnly = [bool]$Context.Config.CheckVersionOnly,
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )

  # PackageTask initializes a placeholder LastState when State.yaml is absent.
  if (-not $PSBoundParameters.ContainsKey('LastState') -and 'New' -in $Context.Status -and [string]::IsNullOrWhiteSpace($LastState.Version)) { $LastState = $null }
  $RawLastState = $LastState
  $LastState = Copy-Object $LastState
  $Result = $null
  $Flags = [Collections.Generic.List[string]]::new()
  $Warnings = [Collections.Generic.List[string]]::new()
  $LogEntries = [Collections.Generic.List[object]]::new()
  $Tracked = $PSCmdlet.ParameterSetName -eq 'Tracked'
  if ($Tracked -and $RawLastState -is [Collections.IDictionary] -and $LastState -is [Collections.IDictionary] -and $InstallerTracking -is [Collections.IDictionary]) {
    # Copy-Object normalizes arbitrary IEnumerable (e.g. HashSet[string]) into Object[], which
    # would bypass Value tracking's strict scalar/IList check on LegacyState.ValidatorField.
    $InvalidLegacyFields = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $TopValidator = if ($InstallerTracking.Contains('Validator')) { [string]$InstallerTracking['Validator'] } else { 'Auto' }
    $TopLegacy = if ($InstallerTracking.Contains('LegacyState') -and $InstallerTracking['LegacyState'] -is [Collections.IDictionary]) { $InstallerTracking['LegacyState'] } else { $null }
    $CheckEntries = [Collections.Generic.List[hashtable]]::new()
    if ($null -ne $TopLegacy) {
      $CheckEntries.Add(@{ Validator = $TopValidator; LegacyState = $TopLegacy })
    }
    if ($InstallerTracking.Contains('Installers')) {
      foreach ($Ov in @($InstallerTracking['Installers'])) {
        if ($Ov -isnot [Collections.IDictionary]) { continue }
        $EffVal = if ($Ov.Contains('Validator')) { [string]$Ov['Validator'] } else { $TopValidator }
        $EffLeg = if ($Ov.Contains('LegacyState') -and $Ov['LegacyState'] -is [Collections.IDictionary]) { $Ov['LegacyState'] } else { $TopLegacy }
        if ($null -ne $EffLeg) {
          $CheckEntries.Add(@{ Validator = $EffVal; LegacyState = $EffLeg })
        }
      }
    }
    foreach ($Entry in $CheckEntries) {
      if ($Entry.Validator -ne 'Value') { continue }
      $Leg = $Entry.LegacyState
      if (-not $Leg.Contains('ValidatorField')) { continue }
      $FieldName = [string]$Leg['ValidatorField']
      if ([string]::IsNullOrWhiteSpace($FieldName) -or -not $RawLastState.Contains($FieldName)) { continue }
      $OrigVal = $RawLastState[$FieldName]
      if ($OrigVal -isnot [string] -and $OrigVal -isnot [Collections.IList]) {
        $null = $InvalidLegacyFields.Add($FieldName)
      }
    }
    foreach ($BadField in $InvalidLegacyFields) {
      if ($LastState.Contains($BadField)) { $LastState[$BadField] = $null }
    }
  }
  $Owner = Get-TaskUpdateArtifactOwner -Context $Context -Required:$Tracked
  $PreviousUpdate = Get-TaskUpdateField $Context PendingTaskUpdate
  $PreviousIceSnapshot = Get-TaskUpdateField $Context IceSnapshot
  $PendingMutated = $false
  $IceMutated = $false
  if ($Tracked) {
    # The tracker copies discovery data and needs no live task, signature cache or logger.
    $View = @{
      CurrentState           = $CurrentState
      LastState              = $LastState ?? @{}
      Status                 = @()
      Config                 = Get-TaskUpdateField $Context Config
      Path                   = Get-TaskUpdateField $Context Path
      Services               = Get-TaskUpdateField $Context Services
      InstallerVerifications = Get-TaskUpdateField $Context InstallerVerifications
      InstallerFiles         = Get-TaskUpdateField $Context InstallerFiles
      InstallerFileEvidence  = Get-TaskUpdateField $Context InstallerFileEvidence
    }
    $Result = Get-PackageTaskInstallerUpdate -Task $View -Options $InstallerTracking -Force:$Force -NowUtc $NowUtc
  }

  try {
    if ($Tracked) {
      # Rejected downloads and unused callback destinations have already been released.
      $Result.OwnedFiles = [string[]]@($Result.OwnedFiles | Where-Object { $Result.Accepted -and $_ -in $Result.Files.Values })
      $Warnings.AddRange([string[]]$Result.Warnings)
      foreach ($Warning in $Result.Warnings) { $LogEntries.Add(@{ Message = $Warning; Level = 'Warning' }) }
      $Candidate = $Result.CandidateState
    } else {
      $Candidate = Copy-Object $CurrentState
    }
    if ($null -eq $Result -or $Result.NeedsMetadata) {
      if ($null -eq $LastState) { $Flags.Add('New') }
      foreach ($Change in Compare-PackageTaskState -CurrentState $Candidate -LastState $LastState -New ($null -eq $LastState) -Force $Force -CheckVersionOnly $CheckVersionOnly) {
        if ($Change.Flags) { $Flags.AddRange($Change.Flags) }
        if ($Change.Message) { $LogEntries.Add($Change) }
        if ($Change.Level -eq 'Warning') { $Warnings.Add($Change.Message) }
      }
    }
    if ($Tracked) {
      if ($Result.Outcome -eq 'Rebuilt') { $Flags.Add('Rebuilt') }
      $LogEntries.Add(@{ Message = "Installer tracking: $($Result.Outcome)"; Level = 'Info' })
    } else {
      $Outcome = if ($Force) { 'Forced' } elseif ($Flags.Count) { $Flags[0] } else { 'Unchanged' }
      $Enrich = $Outcome -in 'Forced', 'Updated', 'Changed', 'New'
      $Result = [pscustomobject]@{
        Outcome = $Outcome; Accepted = $Outcome -ne 'Rollbacked'; CandidateState = $Candidate
        NeedsMetadata = $Enrich; ShouldWrite = $Enrich; ShouldMessage = 'Changed' -in $Flags -or 'Updated' -in $Flags
        ShouldSubmit = 'Updated' -in $Flags; Completed = $false
      }
    }
    if ($RecordCheck) {
      $Messaging = $Context.MessageEnabled
      $Context.MessageEnabled = $false
      try {
        $Context.Status.Clear()
        $Context.Status.AddRange($Flags)
        foreach ($Entry in $LogEntries) { Write-DumplingsTaskLog -Context $Context -Message $Entry.Message -Level $Entry.Level }
        $LogEntries.Clear()
      } finally { $Context.MessageEnabled = $Messaging }
    }
    # Enrichment can edit CandidateState in place, so it cannot serve as the evidence baseline.
    $CheckedTracking = if ($Tracked -and $Result.Accepted) {
      @{
        Record = Copy-Object $Candidate.InstallerTracking
        Hashes = [string[]]@(foreach ($Entry in $Candidate.Installer) { [string]$Entry.InstallerSha256 })
      }
    }
    $Result | Add-Member -NotePropertyMembers @{
      LastState = $LastState; StatusFlags = $Flags.ToArray(); Diagnostics = $Warnings.ToArray(); Warnings = $Warnings.ToArray()
      LogEntries = $LogEntries.ToArray(); LogOffset = $Context.Logs.Count
      CheckedVersion  = [string]$Candidate.Version
      CheckedUrls     = [string[]]@(foreach ($Entry in $Candidate.Installer) { [string]$Entry.InstallerUrl })
      CheckedTracking = $CheckedTracking
      TrackingOwner          = $Tracked ? $Owner : $null
      RecordCheck            = $RecordCheck.IsPresent
      RecordCheckFromContext = $RecordCheck.IsPresent -and (-not $PSBoundParameters.ContainsKey('CurrentState') -or [object]::ReferenceEquals($CurrentState, $Context.CurrentState))
    } -Force -ErrorAction Stop
    if ($Context -is [Collections.IDictionary]) {
      $Context['PendingTaskUpdate'] = $Result
      $PendingMutated = $true
      $Context['IceSnapshot'] = $null
      $IceMutated = $true
    } else {
      $Context | Add-Member -NotePropertyName PendingTaskUpdate -NotePropertyValue $Result -Force -ErrorAction Stop
      $PendingMutated = $true
      $Context | Add-Member -NotePropertyName IceSnapshot -NotePropertyValue $null -Force -ErrorAction Stop
      $IceMutated = $true
    }
    if ($Tracked -and $Result.Accepted) {
      $Owner.Track($Result.Files, [string[]]$Result.OwnedFiles)
    } elseif ($Owner) {
      $Owner.Supersede()
    }
    return $Result
  } catch {
    try {
      if ($IceMutated) { Set-TaskUpdateField -Target $Context -Name IceSnapshot -Value $PreviousIceSnapshot }
      if ($PendingMutated) { Set-TaskUpdateField -Target $Context -Name PendingTaskUpdate -Value $PreviousUpdate }
    } finally {
      if ($Tracked -and $null -ne $Result -and $Result.OwnedFiles.Count) { $Owner.Rollback([string[]]$Result.OwnedFiles) }
    }
    throw
  }
}

function Complete-DumplingsTaskUpdate {
  <#
  .SYNOPSIS
    Apply the task's latest decision and run its scheduled effects once.
  .PARAMETER Context
    Package task that issued the decision. An accepted snapshot becomes this task's state for hooks and subsequent operations.
  .PARAMETER Update
    Result of Get-DumplingsTaskUpdate on this context. Repeating completion is a no-op, including after a partially failed submission.
  .PARAMETER CurrentState
    Enriched snapshot. Defaults to the decision's candidate. If the version or installer URLs change, check the new candidate first.
    A tracked snapshot must retain its checked tracking record and installer hashes, even when enriched in place.
  .PARAMETER RecoverableSubmission
    Record the original submission intent in the accepted snapshot for an opted-in version bump.
  .OUTPUTS
    None. Writing, messaging and submission retain the runner's permission gates.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(Mandatory)]$Update,
    [ValidateNotNull()][Collections.IDictionary]$CurrentState = $Update.CandidateState,
    [switch]$RecoverableSubmission,
    [switch]$SkipSubmit,
    [switch]$ForceSubmit,
    [AllowNull()][Collections.IDictionary]$SubmissionOptions,
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )
  if ($SkipSubmit -and $ForceSubmit) {
    throw 'Specify either -SkipSubmit or -ForceSubmit, not both.'
  }
  if (-not [object]::ReferenceEquals($Context.PendingTaskUpdate, $Update)) { throw 'Task update belongs to another task or has been superseded by a newer check.' }
  if ($Update.Completed) { return }
  if ($Update.TrackingOwner -and (-not [object]::ReferenceEquals($Context.ArtifactOwner, $Update.TrackingOwner) -or $Update.TrackingOwner.IsDisposed)) {
    throw 'The artifact owner for this task update has changed or has been disposed.'
  }
  $VerifiedBatch = $null
  $AdoptedVerifiedFiles = $false
  try {
    if ($Update.Accepted) {
      $Urls = [string[]]@(foreach ($Entry in $CurrentState.Installer) { [string]$Entry.InstallerUrl })
      if ([string]$CurrentState.Version -cne $Update.CheckedVersion -or -not (Test-ObjectValueEqual $Urls $Update.CheckedUrls)) {
        throw 'The version or installer URLs changed after the check. Get a new task update before completing it.'
      }
      if ($Update.CheckedTracking) {
        if (-not (Test-ObjectValueEqual $CurrentState.InstallerTracking $Update.CheckedTracking.Record)) {
          throw 'The state must retain the checked installer tracking record.'
        }
        for ($Index = 0; $Index -lt $Update.CheckedTracking.Hashes.Count; $Index++) {
          if ($Update.CheckedTracking.Hashes[$Index] -ine $CurrentState.Installer[$Index].InstallerSha256) {
            throw 'The state must retain the checked installer hashes.'
          }
        }
      }
      $Snapshot = Copy-Object $CurrentState

      # Enforce installer verification and hash-binding BEFORE adopting candidate state,
      # writing state files, queueing release notifications, or submitting manifests.
      $TaskConfig = Get-TaskUpdateField $Context Config
      $TaskVerConfig = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('InstallerVerification')) { $TaskConfig['InstallerVerification'] } else { $null }
      $TaskPath = [string](Get-TaskUpdateField $Context Path)
      $ResolvedVerConfig = Resolve-InstallerVerificationConfig -Config $TaskVerConfig -TaskRootPath $TaskPath
      $MergedVerifications = New-InstallerOrdinalDictionary
      $TaskVerifications = Get-TaskUpdateField $Context InstallerVerifications
      if ($TaskVerifications -is [Collections.IDictionary]) {
        foreach ($Pair in $TaskVerifications.GetEnumerator()) {
          $K = Get-InstallerVerificationUrlKey -Uri ([string]$Pair.Key)
          $RawSpec = if ($Pair.Value -is [Collections.IDictionary] -and $Pair.Value.Contains('RawSpec')) { $Pair.Value['RawSpec'] } else { $Pair.Value }
          $MergedVerifications[$K] = New-InstallerVerificationSpec -InstallerUrl $K -RawSpec $RawSpec -ResolvedConfig $ResolvedVerConfig
        }
      }
      $UpdateVerifications = Get-TaskUpdateField $Update ResolvedVerifications
      if ($UpdateVerifications -is [Collections.IDictionary]) {
        foreach ($Pair in $UpdateVerifications.GetEnumerator()) {
          $K = Get-InstallerVerificationUrlKey -Uri ([string]$Pair.Key)
          $RawSpec = if ($Pair.Value -is [Collections.IDictionary] -and $Pair.Value.Contains('RawSpec')) { $Pair.Value['RawSpec'] } else { $Pair.Value }
          $FreshUpdateSpec = New-InstallerVerificationSpec -InstallerUrl $K -RawSpec $RawSpec -ResolvedConfig $ResolvedVerConfig
          if ($MergedVerifications.Contains($K) -and $MergedVerifications[$K].PolicyDigest -cne $FreshUpdateSpec.PolicyDigest) {
            throw "Conflicting installer verification specifications for '$K' between tracked decision and task registrations."
          }
          $MergedVerifications[$K] = $FreshUpdateSpec
        }
      }

      $WillSubmit = if ($SkipSubmit) { $false } elseif ($ForceSubmit) { $true } else { [bool]$Update.ShouldSubmit }

      if ($Update.ShouldWrite -or $Update.ShouldMessage -or $WillSubmit) {
        if ($null -ne $TaskVerConfig -or $MergedVerifications.Count -gt 0) {
          $RawAcq = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('WinGetInstallerAcquisitionPolicy')) {
            [string]$TaskConfig['WinGetInstallerAcquisitionPolicy']
          } else { '' }
          $AcquisitionPolicy = Resolve-InstallerAcquisitionPolicy -Policy $RawAcq
          $CombinedFileMaps = [Collections.Generic.List[Collections.IDictionary]]::new()
          $UpdateFiles = Get-TaskUpdateField $Update Files
          if ($UpdateFiles -is [Collections.IDictionary]) { $CombinedFileMaps.Add($UpdateFiles) }
          $CtxFiles = Get-TaskUpdateField $Context InstallerFiles
          if ($CtxFiles -is [Collections.IDictionary]) { $CombinedFileMaps.Add($CtxFiles) }

          $CombinedEvidence = New-InstallerPathDictionary
          $CtxEvidence = Get-TaskUpdateField $Context InstallerFileEvidence
          if ($CtxEvidence -is [Collections.IDictionary]) {
            foreach ($P in $CtxEvidence.Keys) { Merge-InstallerFileEvidence -Destination $CombinedEvidence -Path $P -Entry $CtxEvidence[$P] }
          }
          $UpdateEvidence = Get-TaskUpdateField $Update FileEvidence
          if ($UpdateEvidence -is [Collections.IDictionary]) {
            foreach ($P in $UpdateEvidence.Keys) { Merge-InstallerFileEvidence -Destination $CombinedEvidence -Path $P -Entry $UpdateEvidence[$P] }
          }

          $StagingLogger = {
            param($Message, $Level)
            Write-DumplingsTaskLog -Context $Context -Message $Message -Level $Level -NoNotify
          }.GetNewClosure()

          $VerifiedBatch = Invoke-PackageTaskInstallerVerification -CandidateState $Snapshot `
            -VerificationConfig $TaskVerConfig -Verifications $MergedVerifications `
            -TaskRootPath ([string](Get-TaskUpdateField $Context Path)) `
            -AcquisitionPolicy $AcquisitionPolicy `
            -ExistingFileMaps $CombinedFileMaps.ToArray() `
            -ExistingFileEvidence $CombinedEvidence `
            -Services (Get-TaskUpdateField $Context Services) `
            -Logger $StagingLogger `
            -NowUtc $NowUtc
          if ($VerifiedBatch.Protected) {
            $Snapshot = $VerifiedBatch.CandidateState
          }
        }
      }

      if ($RecoverableSubmission -and $Context.Config.StateFormat -eq 2 -and $Update.ShouldWrite -and $WillSubmit -and
        $Global:DumplingsPreference['EnableWrite'] -and $Global:DumplingsPreference['EnableSubmit'] -and !$Global:DumplingsPreference['Dry'] -and
        $Update.LastState.Version -and [ChunkVersion]$Snapshot.Version -gt [ChunkVersion]$Update.LastState.Version) {
        $EffectiveConfigForIntent = if ($null -ne $SubmissionOptions -and $SubmissionOptions.Count -gt 0) {
          Get-TaskEffectConfigView -Context $Context -SubmissionOptions $SubmissionOptions
        } else {
          $Context.Config
        }
        $IntentServices = Get-TaskUpdateField $Context Services
        $HasPublishForIntent = $false
        $IntentPublishBindings = $null
        if ($IntentServices -is [Collections.Generic.IReadOnlyDictionary[string, object]]) {
          [object]$FoundIntentPub = $null
          if ($IntentServices.TryGetValue('publish', [ref]$FoundIntentPub)) {
            $HasPublishForIntent = $true
            $IntentPublishBindings = $FoundIntentPub
          }
        } elseif ($IntentServices -is [Collections.IDictionary] -and $IntentServices.Contains('publish')) {
          $HasPublishForIntent = $true
          $IntentPublishBindings = $IntentServices['publish']
        }
        if ($HasPublishForIntent) {
          $PubProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
          if (-not $PubProvider -or -not $PubProvider.Contains('GetIceBinding')) {
            throw 'No publication delivery provider is registered.'
          }
          $SelectedIntentPubs = if ($PubProvider.Contains('SelectPublications')) {
            @(& $PubProvider['SelectPublications'] @($IntentPublishBindings) $EffectiveConfigForIntent)
          } else {
            @($IntentPublishBindings | Where-Object { $null -ne $_ })
          }
          if ($SelectedIntentPubs.Count -gt 0) {
            $Snapshot.FullSubmissionIntent = [ordered]@{
              PublicationBindings = @(foreach ($Pub in $SelectedIntentPubs) { & $PubProvider['GetIceBinding'] $Pub })
              ReferenceIdentifier = $EffectiveConfigForIntent['WinGetPackageIdentifier'] ?? $EffectiveConfigForIntent['WinGetIdentifier']
              PackageIdentifier   = Get-PackageTaskIdentifier -Config $EffectiveConfigForIntent
              PackageVersion      = [string]($Snapshot.RealVersion ?? $Snapshot.Version)
              SourceVersion       = [string]$Snapshot.Version
            }
            if ($null -ne $SubmissionOptions -and $SubmissionOptions.Count -gt 0) {
              $Snapshot.FullSubmissionIntent['SubmissionOptions'] = Copy-Object $SubmissionOptions
            }
          }
        } else {
          $LegacyProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Legacy'
          if (-not $LegacyProvider -or -not $LegacyProvider.Contains('GetRepository')) {
            throw 'No legacy manifest submission provider is registered.'
          }
          $Snapshot.FullSubmissionIntent = [ordered]@{
            Repository          = & $LegacyProvider['GetRepository'] $EffectiveConfigForIntent $true
            ReferenceIdentifier = $EffectiveConfigForIntent['WinGetPackageIdentifier'] ?? $EffectiveConfigForIntent['WinGetIdentifier']
            PackageIdentifier   = Get-PackageTaskIdentifier -Config $EffectiveConfigForIntent
            PackageVersion      = [string]($Snapshot.RealVersion ?? $Snapshot.Version)
          }
          if ($null -ne $SubmissionOptions -and $SubmissionOptions.Count -gt 0) {
            $Snapshot.FullSubmissionIntent['SubmissionOptions'] = Copy-Object $SubmissionOptions
          }
        }
      }
    }

    # Consume the ticket before logging, disk writes or transport calls. A failure must not replay earlier effects.
    $Update.Completed = $true
    $Context.Status.Clear()
    $Context.Status.AddRange([string[]]$Update.StatusFlags)
    $Messaging = $Context.MessageEnabled
    $Context.MessageEnabled = $false
    try {
      $Start = $Context.Logs.Count
      if ($Update.Accepted) {
        $Context.CurrentState = $Snapshot
        $Context.LastState = (Copy-Object $Update.LastState) ?? [ordered]@{ Version = $null; Installer = @(); Locale = @() }
        # An observation about this release may update its own log after Write, never a previously written log.
        if ($Context.InstallerSignatureRecords -is [Collections.IDictionary]) {
          $Context.WrittenStatePath = $null
          $Context.InstallerSignatureRecords.Clear()
          $Context.InstallerSignatureFiles.Clear()
          $Context.InstallerSignatureSources.Clear()
        }
        if ($Update.TrackingOwner) {
          $Update.TrackingOwner.Adopt($Update.Files)
          foreach ($Path in $Update.FileEvidence.Keys) {
            Merge-InstallerFileEvidence -Destination $Context.InstallerFileEvidence -Path $Path -Entry $Update.FileEvidence[$Path]
          }
        }
        if ($null -ne $MergedVerifications -and $MergedVerifications.Count -gt 0) {
          $CtxVerReg = Get-TaskUpdateField $Context InstallerVerifications
          if ($CtxVerReg -isnot [Collections.IDictionary]) {
            $CtxVerReg = New-InstallerOrdinalDictionary
            Set-TaskUpdateField -Target $Context -Name InstallerVerifications -Value $CtxVerReg
          }
          foreach ($Pair in $MergedVerifications.GetEnumerator()) {
            $CtxVerReg[[string]$Pair.Key] = $Pair.Value
          }
        }
        if ($null -ne $VerifiedBatch -and $VerifiedBatch.Protected) {
          foreach ($Pair in $VerifiedBatch.StagedFiles.GetEnumerator()) {
            $Context.InstallerFiles[$Pair.Key] = $Pair.Value
          }
          $AdoptedVerifiedFiles = $true
          foreach ($EvPath in $VerifiedBatch.FileEvidence.Keys) {
            Merge-InstallerFileEvidence -Destination $Context.InstallerFileEvidence -Path $EvPath -Entry $VerifiedBatch.FileEvidence[$EvPath]
          }
        }
        if ($Update.TrackingOwner) {
          # Signer observations belong to the accepted state. Never redownload a file just to inspect its signature.
          if ($Update.Files.Count -and $Context.InstallerSignatureRecords -is [Collections.IDictionary]) { Register-PackageTaskCachedInstallerSignature -Task $Context }
        }
      }
      foreach ($Entry in $Update.LogEntries) { Write-DumplingsTaskLog -Context $Context -Message $Entry.Message -Level $Entry.Level }
      # Keep check diagnostics ahead of warnings logged by the task during candidate enrichment.
      if ($Start -gt $Update.LogOffset -and $Context.Logs.Count -gt $Start) {
        $CheckLogs = $Context.Logs.GetRange($Start, $Context.Logs.Count - $Start)
        $Context.Logs.RemoveRange($Start, $CheckLogs.Count)
        $Context.Logs.InsertRange($Update.LogOffset, $CheckLogs)
      }
    } finally { $Context.MessageEnabled = $Messaging }
    if (-not $Update.Accepted) { return }
    if ($Update.NeedsMetadata) { Show-DumplingsTaskState -Context $Context }
    if ($Update.ShouldWrite) { Write-DumplingsTaskState -Context $Context }
    if ($Update.ShouldMessage) {
      # Submission logs update the state notification in the same queue session.
      Send-DumplingsTaskMessage -Context $Context -FollowLog
    }
    if ($WillSubmit) {
      if ($null -ne $SubmissionOptions -and $SubmissionOptions.Count -gt 0) {
        Submit-DumplingsTaskManifest -Context $Context -SubmissionOptions $SubmissionOptions
      } else {
        Submit-DumplingsTaskManifest -Context $Context
      }
    }
  } finally {
    if (-not $AdoptedVerifiedFiles -and $null -ne $VerifiedBatch -and $VerifiedBatch.OwnedFiles.Count -gt 0) {
      foreach ($Owned in $VerifiedBatch.OwnedFiles) {
        if (Test-Path -LiteralPath $Owned) { Remove-Item -LiteralPath $Owned -Force -ErrorAction SilentlyContinue }
      }
    }
  }
}

Export-ModuleMember -Function New-DumplingsTaskArtifactOwner, Get-DumplingsTaskStatus, Get-DumplingsTaskUpdate, Complete-DumplingsTaskUpdate, Compare-PackageTaskState
