<#
.SYNOPSIS
  A model to check updates, send messages and submit manifests for WinGet packages
.DESCRIPTION
  This model provides necessary interfaces for bootstrapping script and common methods for task scripts to automate checking updates for WinGet packages.
  Specifially it does the following:
  1. Implement a constructor and a method Invoke() to be called by the bootstrapping script:
     The constructor receives the properties, probes the script, and loads the last state ("State.yaml", if existed) which contains the information stored during previous runs.
     The Invoke() method runs the script file ("Script.ps1") in the same folder as the task config file ("Config.yaml").
  2. Implement common methods to be called by the task scripts including Logging(), Write(), Message() and Submit(), Check():
     - Log() prints the message to the console. If messaging is enabled, it will also be sent to Telegram.
     - Write() writes current state to the files "State.yaml" and "Log*.yaml", where the former file will be read in the subsequent runs.
     - Print() prints current state to console
     - Message() enables sending current state to Telegram formatted with a built-in template.
       This method then will be invoked every time the Logging() method is invoked.
     - Submit() creates and submits the package to multiple repos
     - Check() compares the information obtained in current run (aka current state) with that obtained in previous runs (aka last state).
       The general rule is as follows:
       1. If last state is not present, the init method adds "New" to status and only Write() will be invoked.
       2. If last state is present and there is no difference in versions and installer URLs, the method adds nothing to status and nothing gonna happen.
       3. If last state is present and only the installer URLs are changed, the method adds "Chnaged" to status, and Write() and Message() will be invoked.
       4. If last state is present and the version is increased, the method adds "Updated" to status, and Write(), Message() and Submit() will be invoked.
       The rule for those set to check versions only is as follows:
       1. If last state is not present, the init method adds "New" to status and only Write() will be invoked.
       2. If last state is present and there is no difference in versions, the method adds nothing to status and nothing gonna happen.
       3. If last state is present and the version is increased, the method adds "Updated" to status, and Write(), Message() and Submit() will be invoked.
.PARAMETER NoSkip
  Force run the script even if the task is set not to run
.PARAMETER NoCheck
  Check() will always return 3 regardless of the difference between the states
.PARAMETER EnableWrite
  Allow Write() to write states to files
.PARAMETER EnableMessage
  Allow Message() to send states to Telegram
.PARAMETER EnableSubmit
  Allow Submit() to submit new manifests to upstream
.PARAMETER SkipInstallerAnalysis
  Skip static installer parsing and family detection while generating submitted manifests. This can be set globally or in a task Config.yaml
.PARAMETER UpstreamOwner
  The owner of the upstream repository
.PARAMETER UpstreamRepo
  The name of the upstream repository
.PARAMETER UpstreamBranch
  The branch of the upstream repository
.PARAMETER OriginOwner
  The name of the origin repository
.PARAMETER OriginRepo
  The name of the origin repository
#>

class PackageTaskBehavior : DumplingsTaskBase {
  #region Properties
  [System.Collections.IDictionary]$LastState = [ordered]@{ Version = $null; Installer = @(); Locale = @() }
  [System.Collections.IDictionary]$CurrentState = [ordered]@{ Version = $null; Installer = @(); Locale = @() }
  [System.Collections.Generic.List[string]]$Status = [System.Collections.Generic.List[string]]@()
  [System.Collections.Generic.List[string]]$Logs = [System.Collections.Generic.List[string]]@()
  [System.Collections.IDictionary]$InstallerFiles = [ordered]@{}
  [System.Collections.IDictionary]$InstallerFileEvidence = [ordered]@{}
  [System.Collections.IDictionary]$InstallerSignatureRecords = [ordered]@{}
  [System.Collections.IDictionary]$InstallerSignatureFiles = [ordered]@{}
  [System.Collections.IDictionary]$InstallerSignatureSources = [ordered]@{}
  [string]$WrittenStatePath
  [long]$SnapshotId = 0
  [Collections.IDictionary]$Services = @{}
  hidden [Collections.Generic.HashSet[string]]$BorrowedTrackingFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  hidden [Collections.Generic.HashSet[string]]$OwnedTrackingFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  hidden [object]$PendingInstallerUpdate
  [bool]$MessageEnabled = $false
  [System.Collections.Generic.List[System.Tuple[string, Int64]]]$MessageSession = @()
  [long]$MessageSessionGeneration = 0
  hidden [string]$LastQueuedMessage
  hidden [string]$LastQueuedSessionKey
  hidden [object]$LastQueuedTicket
  #endregion

  PackageTaskBehavior([Collections.IDictionary]$Properties) : base($Properties) {
    if ($Properties -is [Collections.IDictionary] -and ([Collections.IDictionary]$Properties).Contains('Services') -and $Properties['Services'] -is [Collections.IDictionary]) {
      $this.Services = $Properties['Services']
    }
    $this.InitializeState()
  }

  hidden [void] InitializeState() {
    # Load last state
    $Private:LastStatePath = Join-Path $this.Path 'State.yaml'
    if (Test-Path -Path $Private:LastStatePath) {
      try {
        $RawLastState = Get-Content -Path $Private:LastStatePath -Raw | ConvertFrom-Yaml -Ordered
        if ($RawLastState -and $RawLastState -is [System.Collections.IDictionary]) {
          $this.LastState = $RawLastState
        } else {
          Write-Log -Object 'The last state file is invalid. Assigning an empty hashtable' -Level Warning
        }
      } catch {
        Write-Log -Object "Failed to load last state. Assigning an empty hashtable: ${_}" -Level Warning
      }
    } else {
      $this.Status.Add('New')
    }

    # Preserve the configured note as the first package log entry.
    if ($this.Config.Contains('Notes')) { $this.Logs.Add($this.Config.Notes) }
  }

  # Probe/hash/version work is separate from publishing, leaving a narrow place
  # for package-specific release metadata before completion. Logging during the
  # check must not activate previously enabled notification callbacks.
  [object] CheckInstallerUpdates([Collections.IDictionary]$Options) {
    if ($this.PendingInstallerUpdate -and -not $this.PendingInstallerUpdate.Completed) { throw 'Complete the pending installer update before checking again.' }
    $PreviousMessaging = $this.MessageEnabled
    $this.MessageEnabled = $false
    $OriginalLastState = $this.LastState
    $SwappedLastState = $false
    $LegacyFieldsToRetire = [Collections.Generic.List[string]]::new()
    try {
      $EffectiveOptions = $Options
      $LegacyTranslations = [Collections.Generic.List[object]]::new()
      if ($Options -is [Collections.IDictionary]) {
        $HasTopLegacy = ([Collections.IDictionary]$Options).Contains('LegacyState')
        $HasNestedLegacy = ([Collections.IDictionary]$Options).Contains('Installers') -and @($Options['Installers'] | Where-Object { $_ -is [Collections.IDictionary] -and ([Collections.IDictionary]$_).Contains('LegacyState') }).Count -gt 0
        if ($HasTopLegacy -or $HasNestedLegacy) {
          $EffectiveOptions = [ordered]@{}
          foreach ($Pair in $Options.GetEnumerator()) {
            if ([string]$Pair.Key -cne 'LegacyState') { $EffectiveOptions[$Pair.Key] = $Pair.Value }
          }
          $CurrentInstallers = @($this.CurrentState['Installer'])
          if (([Collections.IDictionary]$Options).Contains('Installers') -and @($Options['Installers']).Count -gt 0) {
            $CleanInstallers = [Collections.Generic.List[object]]::new()
            $DefaultLegacy = if ($HasTopLegacy) { $Options['LegacyState'] } else { $null }
            foreach ($InstOpt in @($Options['Installers'])) {
              $EffLegacy = if ($InstOpt -is [Collections.IDictionary] -and ([Collections.IDictionary]$InstOpt).Contains('LegacyState')) { $InstOpt['LegacyState'] } else { $DefaultLegacy }
              if ($InstOpt -is [Collections.IDictionary] -and ([Collections.IDictionary]$InstOpt).Contains('LegacyState')) {
                $CleanInst = [ordered]@{}
                foreach ($InstPair in $InstOpt.GetEnumerator()) {
                  if ([string]$InstPair.Key -cne 'LegacyState') { $CleanInst[$InstPair.Key] = $InstPair.Value }
                }
                $CleanInstallers.Add($CleanInst)
              } else {
                $CleanInstallers.Add($InstOpt)
              }
              if ($EffLegacy -is [Collections.IDictionary]) {
                $TargetIdx = if ($InstOpt -is [Collections.IDictionary] -and ([Collections.IDictionary]$InstOpt).Contains('InstallerIndex')) { [int]$InstOpt['InstallerIndex'] } else { 0 }
                $EffKey = if ($InstOpt -is [Collections.IDictionary] -and ([Collections.IDictionary]$InstOpt).Contains('Key')) { [string]$InstOpt['Key'] } elseif (([Collections.IDictionary]$Options).Contains('Key')) { [string]$Options['Key'] } else { '' }
                $EffVal = if ($InstOpt -is [Collections.IDictionary] -and ([Collections.IDictionary]$InstOpt).Contains('Validator')) { [string]$InstOpt['Validator'] } elseif (([Collections.IDictionary]$Options).Contains('Validator')) { [string]$Options['Validator'] } else { 'Auto' }
                $EffHdr = if ($InstOpt -is [Collections.IDictionary] -and ([Collections.IDictionary]$InstOpt).Contains('HeaderName')) { [string]$InstOpt['HeaderName'] } elseif (([Collections.IDictionary]$Options).Contains('HeaderName')) { [string]$Options['HeaderName'] } else { '' }
                $LegacyTranslations.Add(@{ LegacyMap = $EffLegacy; TargetIndex = $TargetIdx; Key = $EffKey; Validator = $EffVal; HeaderName = $EffHdr })
              }
            }
            $EffectiveOptions['Installers'] = $CleanInstallers.ToArray()
          } elseif ($HasTopLegacy -and $Options['LegacyState'] -is [Collections.IDictionary]) {
            $EffKey = if (([Collections.IDictionary]$Options).Contains('Key')) { [string]$Options['Key'] } else { '' }
            $EffVal = if (([Collections.IDictionary]$Options).Contains('Validator')) { [string]$Options['Validator'] } else { 'Auto' }
            $EffHdr = if (([Collections.IDictionary]$Options).Contains('HeaderName')) { [string]$Options['HeaderName'] } else { '' }
            $TargetIndices = if ($CurrentInstallers.Count -gt 0) { @(0..($CurrentInstallers.Count - 1)) } else { @(0) }
            foreach ($TargetIdx in $TargetIndices) {
              $LegacyTranslations.Add(@{ LegacyMap = $Options['LegacyState']; TargetIndex = $TargetIdx; Key = $EffKey; Validator = $EffVal; HeaderName = $EffHdr })
            }
          }
        }
      }
      if ($LegacyTranslations.Count -gt 0) {
        foreach ($Tr in $LegacyTranslations) {
          if (([Collections.IDictionary]$Tr.LegacyMap).Contains('ValidatorField')) {
            $LegacyFieldsToRetire.Add([string]$Tr.LegacyMap['ValidatorField'])
          }
        }
        if ($this.LastState -is [Collections.IDictionary] -and -not ([Collections.IDictionary]$this.LastState).Contains('InstallerTracking')) {
          $OldInstallers = @($this.LastState['Installer'])
          $CurrentInstallers = @($this.CurrentState['Installer'])
          $ArtifactsMap = [ordered]@{}
          foreach ($Tr in $LegacyTranslations) {
            $LegacyMap = $Tr.LegacyMap
            $OldIndex = if (([Collections.IDictionary]$LegacyMap).Contains('InstallerIndex')) {
              [int]$LegacyMap['InstallerIndex']
            } elseif ($OldInstallers.Count -eq 1) {
              0
            } elseif ($Tr.TargetIndex -ge 0 -and $Tr.TargetIndex -lt $OldInstallers.Count) {
              $Tr.TargetIndex
            } else {
              -1
            }
            if ($OldIndex -lt 0 -or $OldIndex -ge $OldInstallers.Count) { continue }
            $Old = $OldInstallers[$OldIndex]
            $TargetInstaller = if ($Tr.TargetIndex -ge 0 -and $Tr.TargetIndex -lt $CurrentInstallers.Count) { $CurrentInstallers[$Tr.TargetIndex] } else { $Old }
            $Key = if (-not [string]::IsNullOrWhiteSpace($Tr.Key)) {
              $Tr.Key
            } else {
              $Selectors = [ordered]@{}
              foreach ($SelName in 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope') {
                if ($TargetInstaller -is [Collections.IDictionary] -and ([Collections.IDictionary]$TargetInstaller).Contains($SelName)) {
                  $Selectors[$SelName] = $TargetInstaller[$SelName]
                }
              }
              'auto:' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($Selectors | ConvertTo-Json -Compress))))
            }
            $Kind = $Tr.Validator
            $ValName = switch ($Kind) { 'Header' { $Tr.HeaderName } 'ETag' { 'ETag' } 'LastModified' { 'Last-Modified' } 'ContentLength' { 'Content-Length' } default { 'SHA256' } }
            $Values = [Collections.Generic.List[string]]::new()
            if (([Collections.IDictionary]$LegacyMap).Contains('ValidatorField')) {
              $VField = [string]$LegacyMap['ValidatorField']
              if (([Collections.IDictionary]$this.LastState).Contains($VField) -and $null -ne $this.LastState[$VField]) {
                foreach ($RawVal in @($this.LastState[$VField])) {
                  if ($null -ne $RawVal -and -not [string]::IsNullOrWhiteSpace([string]$RawVal)) { $Values.Add([string]$RawVal) }
                }
              }
            }
            $SrcDigest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string]$Old['InstallerUrl'])))
            $ArtifactsMap[$Key] = [ordered]@{
              RequestIdentity       = ''
              SourceIdentity        = $SrcDigest
              VersionReaderIdentity = ''
              ValidatorKind         = $Kind
              ValidatorName         = $ValName
              AcceptedValues        = $Values.ToArray()
              Sha256                = [string]$Old['InstallerSha256']
              Version               = [string]$this.LastState['Version']
              RealVersion           = [string]$this.LastState['RealVersion']
            }
          }
          if ($ArtifactsMap.Count -gt 0) {
            $TempLastState = Copy-Object $this.LastState
            $TempLastState['InstallerTracking'] = [ordered]@{
              SchemaVersion = 1
              Artifacts     = $ArtifactsMap
            }
            $this.LastState = $TempLastState
            $SwappedLastState = $true
          }
        }
      }
      $Result = Get-PackageTaskInstallerUpdate -Task $this -Options $EffectiveOptions -Force:([bool]$Global:DumplingsPreference['Force'])
      if ($Result.CandidateState -is [Collections.IDictionary]) {
        foreach ($RetireField in $LegacyFieldsToRetire) {
          if (-not [string]::IsNullOrWhiteSpace($RetireField)) { $Result.CandidateState.Remove($RetireField) }
        }
      }
      foreach ($Warning in $Result.Warnings) { $this.Log($Warning, 'Warning') }
      if ($Result.Accepted) {
        foreach ($Path in $this.InstallerFiles.Values) { if (-not $this.OwnedTrackingFiles.Contains([string]$Path)) { $null = $this.BorrowedTrackingFiles.Add([string]$Path) } }
        foreach ($Path in $Result.OwnedFiles) { $null = $this.OwnedTrackingFiles.Add($Path) }
        foreach ($Url in $Result.Files.Keys) {
          $Path = [string]$Result.Files[$Url]
          $this.InstallerFiles[$Url] = $Path
          if ($Path -notin $Result.OwnedFiles) { $null = $this.BorrowedTrackingFiles.Add($Path) }
          else { $null = $this.BorrowedTrackingFiles.Remove($Path) }
        }
        foreach ($Path in $Result.FileEvidence.Keys) { $this.InstallerFileEvidence[$Path] = $Result.FileEvidence[$Path] }
        $this.CurrentState = $Result.CandidateState
        if ($Result.NeedsMetadata) { $null = $this.Check() }
        if ($Result.Outcome -eq 'Rebuilt' -and -not $this.Status.Contains('Rebuilt')) { $this.Status.Add('Rebuilt') }
      }
      $this.Log("Installer tracking: $($Result.Outcome)", 'Info')
      $this.PendingInstallerUpdate = $Result
      return $Result
    } finally {
      if ($SwappedLastState) { $this.LastState = $OriginalLastState }
      $this.MessageEnabled = $PreviousMessaging
    }
  }

  # Mark completion before external effects. Retrying a partly failed submission
  # must be an explicit new operation, not a duplicate completion of this ticket.
  [void] CompleteInstallerUpdates([object]$Result) {
    if (-not [object]::ReferenceEquals($this.PendingInstallerUpdate, $Result) -or $null -eq $Result) { throw 'Installer update result belongs to another task or check.' }
    if ($Result.Completed) { return }
    $Result.Completed = $true
    if (-not $Result.Accepted) { return }
    if ($Result.NeedsMetadata) { $this.Print() }
    if ($Result.ShouldWrite) { $this.Write() }
    if ($Result.ShouldMessage) { $this.Message() }
    if ($Result.ShouldSubmit) { $this.Submit() }
  }

  # Log in specified level
  [void] Log([string]$Message, [LogLevel]$Level) {
    $this.RecordLog($Message, $Level)
    if ($Level -ne 'Verbose' -and $this.MessageEnabled) { $this.Message() }
  }

  # Detached effects share the task log, but must not enqueue its ambient state.
  hidden [void] RecordLog([string]$Message, [LogLevel]$Level) {
    Write-Log -Object $Message -Level $Level
    if ($Level -ne 'Verbose') {
      # Messaging has no colored text, so mark warnings and errors with emoji
      # to make them stand out in the log section of outgoing messages
      $Prefix = $Level -eq 'Error' ? '❌ ' : ($Level -eq 'Warning' ? '⚠️ ' : '')
      $this.Logs.Add("${Prefix}${Message}")
    }
  }

  # Log in default level
  [void] Log([string]$Message) {
    $this.Log($Message, 'Log')
  }

  # Compare current state with last state
  [string] Check() {
    Compare-PackageTaskState -CurrentState $this.CurrentState -LastState $this.LastState -New $this.Status.Contains('New') -Force ([bool]$Global:DumplingsPreference.Force) -CheckVersionOnly ([bool]$this.Config.CheckVersionOnly) | ForEach-Object {
      if ($_.Message) { $this.Log($_.Message, $_.Level) }
      if ($_.Flags) { $this.Status.AddRange($_.Flags) }
    }

    return ($this.Status -join '|')
  }

  # Write the state to a log file and a state file in YAML format
  [void] Write() {
    if (-not $Global:DumplingsPreference.EnableWrite -or $Global:DumplingsPreference['Dry']) { return }
    if (-not [string]::IsNullOrWhiteSpace($this.Path)) {
      $StatePath = Join-Path $this.Path 'State.yaml'
      $HasNumeric = @(Get-ChildItem -LiteralPath $this.Path -Filter 'Log_*.yaml' -File -ErrorAction Ignore | Where-Object { $_.BaseName -match '^Log_\d+$' }).Count -gt 0
      if (-not $HasNumeric -and (Test-Path -LiteralPath $StatePath -PathType Leaf)) {
        Remove-Item -LiteralPath $StatePath -Force -ErrorAction Ignore
      }
    }
    Write-DumplingsTaskState -Context $this
  }

  [string] ToMarkdown() { return ConvertTo-PackageTaskMessage -Task $this -Format Markdown }
  [string] ToTelegramMarkdown() { return ConvertTo-PackageTaskMessage -Task $this -Format Telegram }

  # Print current state to console
  [void] Print() {
    $this.ToMarkdown() | Show-Markdown | Write-Log
  }

  # Send default message to Telegram
  [void] Message() {
    Send-DumplingsTaskMessage -Context $this -FollowLog
  }

  # Send custom message to Telegram
  [void] Message([string]$Message) {
    Send-DumplingsTaskMessage -Context $this -Message $Message
  }

  [void] ResetMessage() {
    # Start a fresh queue-owned session while preserving already queued generations.
    $this.MessageSessionGeneration++
    $this.MessageSession = [System.Collections.Generic.List[System.Tuple[string, Int64]]]@()
  }

  [string] GetMessageQueueIdentifier() { return Get-PackageTaskIdentifier -Config $this.Config -Fallback $this.Name }

  # Generate manifests and upload them to the origin repository, and then create pull request in the upstream repository
  [void] Submit() {
    Submit-DumplingsTaskManifest -Context $this
  }
}

# Core -PassThru can return the task after its worker runspace has closed.
# Keep update methods bound to their runspace, but run disposal in the caller.
[NoRunspaceAffinity()]
class PackageTask : PackageTaskBehavior {
  PackageTask([Collections.IDictionary]$Properties) : base($Properties) {}
  PackageTask([string]$Name, [string]$Path) : base(@{ Name = $Name; Path = $Path }) {}
  PackageTask([string]$Name, [string]$Path, [Collections.IDictionary]$Config) : base(@{ Name = $Name; Path = $Path; Config = $Config }) {}

  [void] Dispose() {
    foreach ($InstallerPath in @(@($this.InstallerFiles.Values) + @($this.OwnedTrackingFiles) | Select-Object -Unique)) {
      if (-not $this.BorrowedTrackingFiles.Contains($InstallerPath) -and (Test-Path -LiteralPath $InstallerPath)) { Remove-Item -LiteralPath $InstallerPath -Force -ErrorAction 'Continue' }
    }
  }
}
