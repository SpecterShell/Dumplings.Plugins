# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

Describe 'Package task state file I/O' -Tag Unit, Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
    Import-Module -Name powershell-yaml -RequiredVersion 0.4.12 -ErrorAction Stop
    $OriginalPreference = $Global:DumplingsPreference
    $AddedLog = -not (Get-Command Write-Log -ErrorAction Ignore)
    if ($AddedLog) { function global:Write-Log {} }

    function New-StateStoreContext {
      $Task = New-DumplingsPackageTaskContext -Properties @{ Name = 'StateStore.Fixture'; Path = $Directory; Config = $Config }
      $Contexts.Add($Task)
      return $Task
    }

    function Read-StateStoreFile {
      param ([string]$Name)
      powershell-yaml\ConvertFrom-Yaml -Yaml ([IO.File]::ReadAllText((Join-Path $Directory $Name))) -Ordered
    }

    function Set-StateStoreCandidate {
      param ($Context, [string]$Version, [string]$Url = 'https://example.invalid/setup.exe')
      $Context.CurrentState.Version = $Version
      $Context.CurrentState.RealVersion = '8.0'
      $Context.CurrentState.Installer = @([ordered]@{ InstallerUrl = $Url })
    }
  }

  BeforeEach {
    $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false }
    $Directory = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "task [$([guid]::NewGuid())]")).FullName
    [IO.File]::WriteAllText((Join-Path $Directory 'Script.ps1'), '')
    $Config = @{ StateFormat = 2 }
    $Contexts = [Collections.Generic.List[object]]::new()
    $DataPath = Join-Path $Directory 'Data.yaml'
    $StatePath = Join-Path $Directory 'State.yaml'
    $Ice = [ordered]@{
      Target        = @{ PackageIdentifier = 'StateStore.Fixture'; PackageVersion = '8.0'; SourceVersion = '2.0'; PackageLocale = 'en-US' }
      Lookup        = @{ currentVersion = '1.0'; channel = 'stable'; platform = 'windows_64' }
      Fields        = @('ReleaseNotes', 'ReleaseTime')
      RetryRuns     = 3
      MissingFields = @('ReleaseNotes')
    }
  }

  AfterEach {
    foreach ($Item in $Contexts) { $Item.ArtifactOwner.Dispose() }
  }

  AfterAll {
    $Global:DumplingsPreference = $OriginalPreference
    if ($AddedLog) { Remove-Item Function:\Write-Log }
  }

  It 'caches mutable task data and does not create or rewrite Data.yaml for an unchanged poll' {
    $Task = New-StateStoreContext
    $Data = Get-DumplingsTaskData -Context $Task
    ($Data.PendingMetadata -is [array]) | Should -BeTrue
    Get-DumplingsTaskPreviousCursor -Context $Task | Should -BeNullOrEmpty
    [object]::ReferenceEquals($Data, (Get-DumplingsTaskData -Context $Task)) | Should -BeTrue
    Save-DumplingsTaskData -Context $Task
    [IO.File]::Exists($DataPath) | Should -BeFalse

    $Data.Provider = @{ Cursor = 'initial'; Unknown = @{ Keep = @('one', 'two') } }
    Save-DumplingsTaskData -Context $Task
    $Stamp = [datetime]::new(2020, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    [IO.File]::SetLastWriteTimeUtc($DataPath, $Stamp)
    $Reloaded = New-StateStoreContext
    $Reloaded.TaskData.Provider.Cursor | Should -BeExactly 'initial'
    $Reloaded.TaskData.Provider.Unknown.Keep | Should -Be @('one', 'two')
    Save-DumplingsTaskData -Context $Reloaded
    [IO.File]::GetLastWriteTimeUtc($DataPath) | Should -Be $Stamp
  }

  It 'writes immutable release snapshots and advances the checkpoint only for changed comparison inputs' {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    $Task.IceSnapshot = $Ice
    $Task.SourceInputCursor = 'bootstrap'
    Write-DumplingsTaskState -Context $Task
    $Task.SnapshotId | Should -Be 1
    $FirstPath = Join-Path $Directory 'Log_1.yaml'
    $First = [IO.File]::ReadAllText($FirstPath)
    $Log = Read-StateStoreFile 'Log_1.yaml'
    $Log.State.Version | Should -Be '2.0'
    $Log.State.Contains('IceSnapshot') | Should -BeFalse
    $Log.IceSnapshot.Lookup.currentVersion | Should -Be '1.0'
    $Log.SourceInputCursor | Should -BeExactly 'bootstrap'
    Get-DumplingsTaskPreviousCursor -Context $Task | Should -BeExactly 'bootstrap'
    (Read-StateStoreFile 'State.yaml').SnapshotId | Should -Be 1

    $Task.IceSnapshot = $null
    $Task.SourceInputCursor = $null
    Write-DumplingsTaskState -Context $Task
    $Task.SnapshotId | Should -Be 1

    $Task.CurrentState.Locale = @(@{ Key = 'ReleaseNotes'; Value = 'Release notes correction' })
    Write-DumplingsTaskState -Context $Task
    $Task.SnapshotId | Should -Be 2
    (Read-StateStoreFile 'State.yaml').SnapshotId | Should -Be 1
    [IO.File]::ReadAllText($FirstPath) | Should -BeExactly $First

    Set-StateStoreCandidate $Task '2.1'
    Write-DumplingsTaskState -Context $Task
    (Read-StateStoreFile 'State.yaml').SnapshotId | Should -Be 3
    $Reloaded = New-StateStoreContext
    $Reloaded.LastState.Version | Should -Be '2.1'
    $Reloaded.SnapshotId | Should -Be 3
    Get-DumplingsTaskPreviousCursor -Context $Reloaded | Should -BeExactly '2.0'
  }

  It 'leaves a legacy symlink and its target untouched with WriteCheckpoint disabled' {
    $LegacyName = 'Log_20260101T000000Z.yaml'
    $LegacyPath = Join-Path $Directory $LegacyName
    $Legacy = "Version: '1.0'`n"
    [IO.File]::WriteAllText($LegacyPath, $Legacy)
    $null = New-Item -Path $StatePath -ItemType SymbolicLink -Value $LegacyPath
    $Config.WriteCheckpoint = $false
    $Task = New-StateStoreContext
    $Task.LastState.Version | Should -BeExactly '1.0'
    Set-StateStoreCandidate $Task '2.0'
    $Task.IceSnapshot = $Ice
    Write-DumplingsTaskState -Context $Task
    (Get-Item -LiteralPath $StatePath).LinkType | Should -Be 'SymbolicLink'
    [IO.File]::ReadAllText($LegacyPath) | Should -BeExactly $Legacy
    (Read-StateStoreFile 'Data.yaml').PendingMetadata[0].SnapshotId | Should -Be 1
    $Reloaded = New-StateStoreContext
    $Reloaded.LastState.Version | Should -Be '2.0'
    Get-DumplingsTaskPreviousCursor -Context $Reloaded | Should -BeExactly '1.0'
  }

  It 'replaces the legacy symlink without touching its target and recovers if the checkpoint is deleted' {
    $LegacyPath = Join-Path $Directory 'Log_20260101T000000Z.yaml'
    $Legacy = "Version: '1.0'`n"
    [IO.File]::WriteAllText($LegacyPath, $Legacy)
    $null = New-Item -Path $StatePath -ItemType SymbolicLink -Value $LegacyPath
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    Write-DumplingsTaskState -Context $Task
    (Get-Item -LiteralPath $StatePath).LinkType | Should -BeNullOrEmpty
    [IO.File]::ReadAllText($LegacyPath) | Should -BeExactly $Legacy
    [IO.File]::Delete($StatePath)
    $Reloaded = New-StateStoreContext
    $Reloaded.LastState.Version | Should -Be '2.0'
    $Reloaded.SnapshotId | Should -Be 1
  }

  It 'recovers a registration from the committed snapshot after an interrupted Data.yaml write' {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    $Task.IceSnapshot = $Ice
    $null = [IO.Directory]::CreateDirectory($DataPath)
    { Write-DumplingsTaskState -Context $Task } | Should -Throw
    [IO.Directory]::Delete($DataPath)
    [IO.File]::Exists($StatePath) | Should -BeFalse
    [IO.File]::Exists($DataPath) | Should -BeFalse
    $Reloaded = New-StateStoreContext
    $Reloaded.SnapshotId | Should -Be 1
    $Recovered = $Reloaded.TaskData.PendingMetadata
    $Recovered | Should -HaveCount 1
    $Recovered[0].SnapshotId | Should -Be 1
    $Recovered[0].Target.SourceVersion | Should -Be '2.0'
    $Recovered[0].Lookup.currentVersion | Should -Be '1.0'
    $Recovered[0].PendingFields | Should -Be @('ReleaseNotes')
    $Recovered[0].RemainingRuns | Should -Be 3
    $Recovered[0].Values | Should -BeOfType ([Collections.Specialized.OrderedDictionary])
    $Recovered[0].LastRunId | Should -BeNullOrEmpty
    $Reloaded.TaskData.LastScannedSnapshotId | Should -Be 1
    [IO.File]::Exists($DataPath) | Should -BeFalse
    Save-DumplingsTaskData -Context $Reloaded
    (Read-StateStoreFile 'Data.yaml').PendingMetadata[0].SnapshotId | Should -Be 1
  }

  It 'recovers both locale registrations from one log without resetting an existing receipt' {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    $Second = Copy-Object $Ice
    $Second.Target.PackageLocale = 'zh-CN'
    $Task.IceSnapshot = @($Ice, $Second)
    Write-DumplingsTaskState -Context $Task
    (Read-StateStoreFile 'Log_1.yaml').IceSnapshot | Should -HaveCount 2
    $Data = Read-StateStoreFile 'Data.yaml'
    $Data.PendingMetadata = @($Data.PendingMetadata[0])
    $Data.PendingMetadata[0].RemainingRuns = 1
    $Data.PendingMetadata[0].PullRequestNumber = 17
    $Data.LastScannedSnapshotId = 0
    [IO.File]::WriteAllText($DataPath, (powershell-yaml\ConvertTo-Yaml -Data $Data))
    $Restored = (New-StateStoreContext).TaskData.PendingMetadata
    $Restored | Should -HaveCount 2
    $Restored[0].Target.PackageLocale | Should -BeExactly 'en-US'
    $Restored[0].RemainingRuns | Should -Be 1
    $Restored[0].PullRequestNumber | Should -Be 17
    $Restored[1].Target.PackageLocale | Should -BeExactly 'zh-CN'
    $Restored[1].RemainingRuns | Should -Be 3
    $Restored[1].SnapshotId | Should -Be 1
  }

  It 'does not reparse checkpointed historical logs or requeue <Outcome> work' -ForEach @(
    @{ Outcome = 'completed'; Fields = @(); Runs = 1 }
    @{ Outcome = 'exhausted'; Fields = @('ReleaseNotes'); Runs = 0 }
  ) {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    $Task.IceSnapshot = $Ice
    Write-DumplingsTaskState -Context $Task
    $Task.TaskData.PendingMetadata[0].PendingFields = $Fields
    $Task.TaskData.PendingMetadata[0].RemainingRuns = $Runs
    Save-DumplingsTaskData -Context $Task
    Set-StateStoreCandidate $Task '3.0'
    $Task.IceSnapshot = $null
    Write-DumplingsTaskState -Context $Task

    $Lock = [IO.File]::Open((Join-Path $Directory 'Log_1.yaml'), 'Open', 'Read', 'None')
    try { $Reloaded = New-StateStoreContext }
    finally { $Lock.Dispose() }
    $Reloaded.TaskData.LastScannedSnapshotId | Should -Be 2
    $Reloaded.TaskData.PendingMetadata | Should -HaveCount 1
    $Reloaded.TaskData.PendingMetadata[0].PendingFields | Should -Be $Fields
    $Reloaded.TaskData.PendingMetadata[0].RemainingRuns | Should -Be $Runs
  }

  It 'does not reparse older snapshots or rewrite files on an unchanged poll with no queue' {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '1.0'
    Write-DumplingsTaskState -Context $Task
    Set-StateStoreCandidate $Task '2.0'
    Write-DumplingsTaskState -Context $Task

    $Stamp = [datetime]::new(2020, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    [IO.File]::SetLastWriteTimeUtc($DataPath, $Stamp)
    $Lock = [IO.File]::Open((Join-Path $Directory 'Log_1.yaml'), 'Open', 'Read', 'None')
    try {
      $Reloaded = New-StateStoreContext
      $Reloaded.TaskData.PendingMetadata | Should -HaveCount 0
      Save-DumplingsTaskData -Context $Reloaded
    } finally { $Lock.Dispose() }
    [IO.File]::GetLastWriteTimeUtc($DataPath) | Should -Be $Stamp
  }

  It 'keeps <Status> work and its receipt across a forced same-version snapshot and recovery' -ForEach @(
    @{ Status = 'Pending'; Fields = @('ReleaseNotes'); Runs = 1 }
    @{ Status = 'Exhausted'; Fields = @('ReleaseNotes'); Runs = 0 }
    @{ Status = 'Delivered'; Fields = @(); Runs = 1 }
  ) {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    $Task.IceSnapshot = $Ice
    Write-DumplingsTaskState -Context $Task
    $Item = $Task.TaskData.PendingMetadata[0]
    $Item.PendingFields = $Fields
    $Item.RemainingRuns = $Runs
    $Item.LastRunId = 'last-attempt'
    $Item.DeliveryStatus = $Status
    $Item.PullRequestNumber = 41
    if ($Status -ne 'Delivered') { $Item['Values'].ReleaseTime = '2026-11-23' }
    $Task.TaskData.Submissions = @{ Log_1 = @{ PackageIdentifier = 'StateStore.Fixture'; PackageVersion = '8.0'; PullRequestNumber = 41 } }
    Save-DumplingsTaskData -Context $Task
    $BeforeReplay = [IO.File]::ReadAllText($DataPath)

    $Global:DumplingsPreference.Force = $true
    Set-StateStoreCandidate $Task '2.0' 'https://example.invalid/rebuilt.exe'
    $Task.IceSnapshot.Lookup.currentVersion = '1.9'
    Write-DumplingsTaskState -Context $Task
    $Task.SnapshotId | Should -Be 2
    (Read-StateStoreFile 'Log_2.yaml').IceSnapshot.Lookup.currentVersion | Should -Be '1.9'
    $Committed = Read-StateStoreFile 'Data.yaml'

    # Recover the new snapshot as though its Data.yaml update had been interrupted.
    [IO.File]::WriteAllText($DataPath, $BeforeReplay)
    $Recovered = (New-StateStoreContext).TaskData
    foreach ($Data in @($Committed, $Recovered)) {
      $Data.PendingMetadata | Should -HaveCount 1
      $Data.LastScannedSnapshotId | Should -Be 2
      $Row = $Data.PendingMetadata[0]
      $Row.SnapshotId | Should -Be 2
      $Row.Lookup.currentVersion | Should -Be '1.0'
      $Row.PendingFields | Should -Be $Fields
      $Row.RemainingRuns | Should -Be $Runs
      $Row.LastRunId | Should -BeExactly 'last-attempt'
      $Row.DeliveryStatus | Should -BeExactly $Status
      $Row.PullRequestNumber | Should -Be 41
      if ($Status -ne 'Delivered') { $Row['Values'].ReleaseTime | Should -Be '2026-11-23' }
      $Data.Submissions.Log_1.PullRequestNumber | Should -Be 41
    }
  }

  It 'stops looking up exact notes accepted on a same-version refresh without confirming delivery' {
    $Config.Ice = @{ Fields = @('ReleaseNotes', 'ReleaseTime'); RetryRuns = 3; Locales = @('en-US', 'zh-CN') }
    Set-Content -LiteralPath (Join-Path $Directory 'Ice.ps1') -Value 'param($Target, $Lookup, $Fields, $Response) return ($Response ?? @{})'
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    $Task.SourceInputCursor = '1.0'
    $English = $Ice.Target
    $Chinese = Copy-Object $English
    $Chinese.PackageLocale = 'zh-CN'
    Register-DumplingsTaskIce $Task $English $Ice.Lookup @{ ReleaseTime = '2026-11-23' }
    Register-DumplingsTaskIce $Task $Chinese $Ice.Lookup @{}
    Write-DumplingsTaskState -Context $Task
    $Original = (Get-FileHash -LiteralPath (Join-Path $Directory 'Log_1.yaml')).Hash
    $Item = $Task.TaskData.PendingMetadata[0]
    $Item.RemainingRuns = 1
    $Item.PullRequestNumber = 41
    $Item['Values'].ReleaseTime = '2026-11-23'
    Save-DumplingsTaskData -Context $Task
    $BeforeRefresh = [IO.File]::ReadAllText($DataPath)

    $Global:DumplingsPreference.Force = $true
    $Refreshed = New-StateStoreContext
    Set-StateStoreCandidate $Refreshed '2.0'
    $Refreshed.SourceInputCursor = '1.1'
    $Lookup = Copy-Object $Ice.Lookup
    $Lookup.currentVersion = '1.1'
    Register-DumplingsTaskIce $Refreshed $English $Lookup @{ ReleaseTime = '2026-11-23'; ReleaseNotes = 'Exact English notes' }
    Write-DumplingsTaskState -Context $Refreshed
    $Snapshot = Read-StateStoreFile 'Log_2.yaml'
    $Snapshot.IceSnapshot[0].MissingFields | Should -BeNullOrEmpty
    $Snapshot.State.Locale[0].Value | Should -BeExactly 'Exact English notes'
    $Committed = Read-StateStoreFile 'Data.yaml'

    # Reconcile the same way when replaying the log after an interrupted data write.
    [IO.File]::WriteAllText($DataPath, $BeforeRefresh)
    $Reloaded = New-StateStoreContext
    foreach ($Data in @($Committed, $Reloaded.TaskData)) {
      $Data.PendingMetadata | Should -HaveCount 2
      $Row = $Data.PendingMetadata[0]
      $Row.SnapshotId | Should -Be 2
      $Row.Lookup.currentVersion | Should -BeExactly '1.0'
      $Row.PendingFields | Should -BeNullOrEmpty
      $Row.RemainingRuns | Should -Be 1
      $Row.PullRequestNumber | Should -Be 41
      $Row['Values'].ReleaseTime | Should -BeExactly '2026-11-23'
      $Row['Values'].ReleaseNotes | Should -BeExactly 'Exact English notes'
      $Row.DeliveryStatus | Should -BeNullOrEmpty
      $Data.PendingMetadata[1].Target.PackageLocale | Should -BeExactly 'zh-CN'
      $Data.PendingMetadata[1].PendingFields | Should -Be 'ReleaseNotes'
      $Data.PendingMetadata[1].RemainingRuns | Should -Be 3
    }
    $Global:DumplingsPreference.Force = $false
    Invoke-DumplingsTaskIce $Reloaded 'next-run'
    $Reloaded.TaskData.PendingMetadata[0].RemainingRuns | Should -Be 1
    $Reloaded.TaskData.PendingMetadata[0].LastRunId | Should -BeNullOrEmpty
    $Reloaded.TaskData.PendingMetadata[1].RemainingRuns | Should -Be 2
    (Get-FileHash -LiteralPath (Join-Path $Directory 'Log_1.yaml')).Hash | Should -Be $Original
    Get-DumplingsTaskPreviousCursor -Context $Reloaded | Should -BeExactly '1.1'

    $Global:DumplingsPreference.EnableSubmit = $true
    Mock Write-DumplingsTaskWarning -ModuleName TaskIce {}
    Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { throw 'Offline lost delivery response' }
    Invoke-DumplingsTaskIce (New-StateStoreContext) 'failed-delivery'
    $AwaitingDelivery = (Read-StateStoreFile 'Data.yaml').PendingMetadata[0]
    $AwaitingDelivery.DeliveryStatus | Should -BeNullOrEmpty
    $AwaitingDelivery['Values'].ReleaseNotes | Should -BeExactly 'Exact English notes'
    $AwaitingDelivery.PullRequestNumber | Should -Be 41

    Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { 'Delivered' }
    Invoke-DumplingsTaskIce (New-StateStoreContext) 'confirmed-delivery'
    $Delivered = (Read-StateStoreFile 'Data.yaml').PendingMetadata[0]
    $Delivered.DeliveryStatus | Should -BeExactly 'Delivered'
    $Delivered['Values'].Count | Should -Be 0
    $Delivered.PullRequestNumber | Should -Be 41
    Should -Invoke Submit-DumplingsIceMetadata -ModuleName WinGetSubmission -Times 2 -Exactly -ParameterFilter {
      $Item.Target.PackageLocale -ceq 'en-US' -and $Values.ReleaseNotes -ceq 'Exact English notes'
    }
  }

  It 'does not transfer the retry budget or receipt when <Key> changes' -ForEach @(
    @{ Area = 'Target'; Key = 'PackageIdentifier'; Value = 'StateStore.Other' }
    @{ Area = 'Target'; Key = 'PackageVersion'; Value = '8.1' }
    @{ Area = 'Target'; Key = 'SourceVersion'; Value = '2.1' }
    @{ Area = 'Target'; Key = 'PackageLocale'; Value = 'de-DE' }
    @{ Area = 'Lookup'; Key = 'platform'; Value = 'windows_arm64' }
    @{ Area = 'Lookup'; Key = 'channel'; Value = 'beta' }
  ) {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    $Task.IceSnapshot = $Ice
    Write-DumplingsTaskState -Context $Task
    $Task.TaskData.PendingMetadata[0].RemainingRuns = 0
    $Task.TaskData.PendingMetadata[0].PullRequestNumber = 41
    Save-DumplingsTaskData -Context $Task

    $Task.IceSnapshot[$Area][$Key] = $Value
    Set-StateStoreCandidate $Task $Ice.Target.SourceVersion
    $Task.CurrentState.RealVersion = $Ice.Target.PackageVersion
    Write-DumplingsTaskState -Context $Task
    $Queue = (Read-StateStoreFile 'Data.yaml').PendingMetadata
    $Queue | Should -HaveCount 2
    $Queue[0].SnapshotId | Should -Be 1
    $Queue[0].RemainingRuns | Should -Be 0
    $Queue[0].PullRequestNumber | Should -Be 41
    $Queue[1].SnapshotId | Should -Be 2
    $Queue[1].RemainingRuns | Should -Be 3
    $Queue[1].Contains('PullRequestNumber') | Should -BeFalse
  }

  It 'uses numeric ordering and skips same-version history instead of using RealVersion' {
    foreach ($Item in @(2, 9, 10)) {
      $Version = if ($Item -eq 2) { '1.0' } else { '2.0' }
      [IO.File]::WriteAllText((Join-Path $Directory "Log_${Item}.yaml"), "StateFormat: 2`nState:`n  Version: '${Version}'`n  RealVersion: '8.0'`n")
    }
    $Task = New-StateStoreContext
    $Task.SnapshotId | Should -Be 10
    Get-DumplingsTaskPreviousCursor -Context $Task | Should -BeExactly '1.0'
    Set-StateStoreCandidate $Task '3.0'
    Write-DumplingsTaskState -Context $Task
    $Task.SnapshotId | Should -Be 11
  }

  It 'makes no file changes with EnableWrite=<EnableWrite> and Dry=<Dry>' -ForEach @(
    @{ EnableWrite = $true; Dry = $true }
    @{ EnableWrite = $false; Dry = $false }
  ) {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '1.0'
    Write-DumplingsTaskState -Context $Task
    $Before = [IO.File]::ReadAllText($DataPath)
    $Global:DumplingsPreference = @{ EnableWrite = $EnableWrite; Dry = $Dry; EnableSubmit = $false }
    Set-StateStoreCandidate $Task '2.0'
    $Task.IceSnapshot = $Ice
    $Task.TaskData.Provider = @{ DryMutation = $true }
    Save-DumplingsTaskData -Context $Task
    Write-DumplingsTaskState -Context $Task
    $Task.SnapshotId | Should -Be 1
    $Task.TaskData.PendingMetadata | Should -HaveCount 0
    [IO.File]::ReadAllText($DataPath) | Should -BeExactly $Before
    (Read-StateStoreFile 'State.yaml').SnapshotId | Should -Be 1
    [IO.File]::Exists((Join-Path $Directory 'Log_2.yaml')) | Should -BeFalse
  }

  It 'keeps late signer observations in Data.yaml and reloads them without modifying the snapshot' {
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '2.0'
    Write-DumplingsTaskState -Context $Task
    $LogPath = Join-Path $Directory 'Log_1.yaml'
    $Log = [IO.File]::ReadAllText($LogPath)
    $Observation = @{ Presence = 'Signed'; VerificationStatus = 'Valid'; CertificateSha256 = 'signer' }
    $Task.InstallerSignatureRecords.variant = @{ Observation = $Observation; Baseline = $Observation }
    Sync-PackageTaskInstallerSignature -Task $Task
    [IO.File]::ReadAllText($LogPath) | Should -BeExactly $Log
    $Reloaded = New-StateStoreContext
    $Reloaded.LastState.Contains('InstallerSignatures') | Should -BeFalse
    $Reloaded.InstallerSignatureBaseline.Variants.variant.Baseline.CertificateSha256 | Should -BeExactly 'signer'

    $Global:DumplingsPreference.Dry = $true
    $Reloaded.InstallerSignatureRecords.variant = @{ Observation = @{ Presence = 'Unsigned' }; Baseline = @{ Presence = 'Unsigned' } }
    Sync-PackageTaskInstallerSignature -Task $Reloaded
    (Read-StateStoreFile 'Data.yaml').InstallerSignatures.Variants.variant.Baseline.CertificateSha256 | Should -BeExactly 'signer'
  }

  It 'retains the timestamped snapshot and symlink for a v1 task' {
    $Config.Remove('StateFormat')
    $Directory = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'v1')).FullName
    [IO.File]::WriteAllText((Join-Path $Directory 'Script.ps1'), '')
    $Task = New-StateStoreContext
    Set-StateStoreCandidate $Task '1.0'
    Write-DumplingsTaskState -Context $Task
    (Get-Item -LiteralPath (Join-Path $Directory 'State.yaml')).LinkType | Should -Be 'SymbolicLink'
    (Get-Item -LiteralPath $Task.WrittenStatePath).Name | Should -Match '^Log_\d{8}T\d{6}Z\.yaml$'
    (Read-StateStoreFile 'State.yaml').Version | Should -Be '1.0'
    [IO.File]::Exists((Join-Path $Directory 'Data.yaml')) | Should -BeFalse
  }
}
