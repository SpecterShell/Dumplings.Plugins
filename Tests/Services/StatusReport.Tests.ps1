#Requires -Version 7.6
. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

$Script:TaskBaseModulePath = Join-Path $Script:DumplingsModuleRoot 'Plugins\Task.Base\Task.Base.psm1'
$Script:StatusHistoryModulePath = Join-Path $Script:DumplingsModuleRoot 'Plugins\Host.StatusReport\Libraries\Reporting\StatusHistory.psm1'
$Script:StatusReportModulePath = Join-Path $Script:DumplingsModuleRoot 'Plugins\Host.StatusReport\Libraries\Reporting\StatusReport.psm1'
Import-Module $Script:TaskBaseModulePath -Force
Import-Module $Script:StatusHistoryModulePath -Force
Import-Module $Script:StatusReportModulePath -Force

Describe 'Host.StatusReport and Messaging.Core decoupled lifecycle hooks' -Tag Unit {
  It 'reports a failed task via Host.StatusReport without loading Messaging.Core' {
    $RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../..'))
    Import-Module (Join-Path $RepoRoot 'Core/Libraries/PluginRuntime.psm1') -ErrorAction Stop
    $Definition = & (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Host.StatusReport/Runtime.ps1')
    $Definition.Id = 'Host.StatusReport'
    $Definition.Config = Import-PowerShellDataFile (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Host.StatusReport/Defaults.psd1')
    $PluginRuntime = Start-DumplingsPluginRuntime -Plugin @($Definition)
    $OutDir = Join-Path $TestDrive 'status-only'
    $Context = @{
      Storage = [hashtable]::Synchronized(@{}); TaskName = 'Acme.Broken'; WorkerName = 'DumplingsWok0'
      Task = $null; InvocationError = 'simulated failure'; TaskStates = @{ 'Acme.Broken' = 'Failed' }
      StopReason = 'Completed'; OutputPath = $OutDir
    }
    try {
      $null = Invoke-DumplingsPluginHook -Runtime $PluginRuntime -Name 'runner:starting' -Context $Context
      $null = Invoke-DumplingsPluginHook -Runtime $PluginRuntime -Name 'task:completed' -Context $Context -Reverse
    } finally {
      $null = Invoke-DumplingsPluginHook -Runtime $PluginRuntime -Name 'runner:stopping' -Context $Context -Reverse
      $PluginRuntime.Dispose()
    }
    $Report = Get-Content -LiteralPath (Join-Path $OutDir 'Status/status.json') -Raw | ConvertFrom-Json
    $Report.schemaVersion | Should -Be 2
    $Report.sanitized | Should -BeTrue
    $Report.runKey | Should -Not -BeNullOrEmpty
    $Report.summary.failed | Should -Be 1
    $Report.tasks[0].error | Should -BeExactly 'simulated failure'
    $Report.tasks[0].worker | Should -BeExactly 'DumplingsWok0'
    Test-Path -LiteralPath (Join-Path $OutDir 'Status/index.html') | Should -BeTrue
  }

  It 'runs Messaging.Core queue lifecycle cleanly without writing status.json' {
    $RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../..'))
    Import-Module (Join-Path $RepoRoot 'Core/Libraries/PluginRuntime.psm1') -ErrorAction Stop
    Import-Module (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Messaging.Core/Libraries/Messaging/MessageQueue.psm1') -Force
    $Definition = & (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Messaging.Core/Runtime.ps1')
    $Definition.Id = 'Messaging.Core'
    $Definition.Config = Import-PowerShellDataFile (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Messaging.Core/Defaults.psd1')
    $PluginRuntime = Start-DumplingsPluginRuntime -Plugin @($Definition)
    $OutDir = Join-Path $TestDrive 'msg-only'
    $Context = @{
      Storage = [hashtable]::Synchronized(@{}); TaskName = 'Acme.Broken'
      Task = $null; InvocationError = 'simulated failure'; TaskStates = @{ 'Acme.Broken' = 'Failed' }
      StopReason = 'Completed'; OutputPath = $OutDir
    }
    try {
      $null = Invoke-DumplingsPluginHook -Runtime $PluginRuntime -Name 'runner:starting' -Context $Context
      $Runtime = $Context.Storage['__DumplingsMessageQueueRuntime']
      $Runtime | Should -Not -BeNullOrEmpty
      $null = Invoke-DumplingsPluginHook -Runtime $PluginRuntime -Name 'worker:before-forced-stop' -Context $Context -Reverse
      $Runtime.Broker.IsAccepting | Should -BeFalse
      $Runtime.Stopped | Should -BeFalse
    } finally {
      $null = Invoke-DumplingsPluginHook -Runtime $PluginRuntime -Name 'runner:stopping' -Context $Context -Reverse
      $PluginRuntime.Dispose()
    }
    $Context.Storage.ContainsKey('__DumplingsMessageQueueRuntime') | Should -BeFalse
    Test-Path -LiteralPath (Join-Path $OutDir 'Status/status.json') | Should -BeFalse
  }

  It 'rejects duplicate Host.StatusReport instances in the same runner and synthesizes worker-exit timeout records' {
    $RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../..'))
    Import-Module (Join-Path $RepoRoot 'Core/Libraries/PluginRuntime.psm1') -ErrorAction Stop
    $Def1 = & (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Host.StatusReport/Runtime.ps1')
    $Def1.Id = 'StatusOne'
    $Def1.Config = Import-PowerShellDataFile (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Host.StatusReport/Defaults.psd1')
    $Def2 = & (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Host.StatusReport/Runtime.ps1')
    $Def2.Id = 'StatusTwo'
    $Def2.Config = Import-PowerShellDataFile (Join-Path $RepoRoot 'Modules/Dumplings.Plugins/Plugins/Host.StatusReport/Defaults.psd1')
    $DupRuntime = Start-DumplingsPluginRuntime -Plugin @($Def1, $Def2)
    try {
      $DupCtx = @{ Storage = [hashtable]::Synchronized(@{}) }
      { Invoke-DumplingsPluginHook -Runtime $DupRuntime -Name 'runner:starting' -Context $DupCtx } | Should -Throw '*Multiple Host.StatusReport*'
    } finally { $DupRuntime.Dispose() }

    # Worker exit timeout synthesis
    $SingleRuntime = Start-DumplingsPluginRuntime -Plugin @($Def1)
    $OutDir = Join-Path $TestDrive 'timeout-synth'
    $Storage = [hashtable]::Synchronized(@{})
    $TaskStates = @{ 'Acme.Hung' = 'Failed'; 'Acme.Crashed' = 'Failed' }
    try {
      $null = Invoke-DumplingsPluginHook -Runtime $SingleRuntime -Name 'runner:starting' -Context @{ Storage = $Storage }
      $null = Invoke-DumplingsPluginHook -Runtime $SingleRuntime -Name 'worker:process-exited' -Context @{ Storage = $Storage; TaskName = 'Acme.Hung'; WorkerName = 'DumplingsProc0'; Outcome = 'TimedOut' }
      $null = Invoke-DumplingsPluginHook -Runtime $SingleRuntime -Name 'worker:process-exited' -Context @{ Storage = $Storage; TaskName = 'Acme.Crashed'; WorkerName = 'DumplingsProc1'; Outcome = 'Failed' }
      $null = Invoke-DumplingsPluginHook -Runtime $SingleRuntime -Name 'runner:stopping' -Context @{ Storage = $Storage; TaskStates = $TaskStates; OutputPath = $OutDir; StopReason = 'Timeout' }
    } finally { $SingleRuntime.Dispose() }

    $Report = Get-Content -LiteralPath (Join-Path $OutDir 'Status/status.json') -Raw | ConvertFrom-Json
    $Hung = $Report.tasks | Where-Object name -EQ 'Acme.Hung'
    $Crashed = $Report.tasks | Where-Object name -EQ 'Acme.Crashed'
    $Hung.errorCategory | Should -BeExactly 'timeout'
    $Hung.worker | Should -BeExactly 'DumplingsProc0'
    $Crashed.errorCategory | Should -BeExactly 'task'
    $Crashed.error | Should -BeLike '*without reporting task details*'

    # Late RPC delivery after worker:process-exited TimedOut must preserve ErrorCategory='timeout'
    # and worker-exit enrichment must keep an at-cap record within MaxRecordBytes.
    $LateStorage = [hashtable]::Synchronized(@{})
    Register-DumplingsWorkerExitStatus -Storage $LateStorage -TaskName 'Acme.LateRpc' -WorkerName 'DumplingsProc9' -Outcome 'TimedOut' -MaxRecordBytes 1024
    Set-DumplingsTaskStatusFromRpc -Storage $LateStorage -TaskName 'Acme.LateRpc' -Record ([ordered]@{
        Version = '1.0.0'; Logs = @('late log'); Error = 'partial error'; ErrorCategory = 'task'
      }) -MaxRecordBytes 1024
    $LateRec = (Get-DumplingsTaskStatusStore -Storage $LateStorage)['Acme.LateRpc']
    $LateRec.ErrorCategory | Should -BeExactly 'timeout'
    $LateRec.Worker | Should -BeExactly 'DumplingsProc9'
    [Text.Encoding]::UTF8.GetByteCount(($LateRec | ConvertTo-Json -Depth 6 -Compress)) | Should -BeLessOrEqual 1024

    # Enriching an already-at-cap record via Register-DumplingsWorkerExitStatus must still respect MaxRecordBytes
    $CapStorage = [hashtable]::Synchronized(@{})
    $AtCap = ConvertTo-NormalizedTaskStatusRecord -Record ([ordered]@{ Error = ('e' * 950) }) -MaxRecordBytes 1024
    (Get-DumplingsTaskStatusStore -Storage $CapStorage)['Acme.AtCap'] = $AtCap
    Register-DumplingsWorkerExitStatus -Storage $CapStorage -TaskName 'Acme.AtCap' -WorkerName 'DumplingsProcCapWorkerName' -Outcome 'TimedOut' -MaxRecordBytes 1024
    $EnrichedCap = (Get-DumplingsTaskStatusStore -Storage $CapStorage)['Acme.AtCap']
    $EnrichedCap.ErrorCategory | Should -BeExactly 'timeout'
    [Text.Encoding]::UTF8.GetByteCount(($EnrichedCap | ConvertTo-Json -Depth 6 -Compress)) | Should -BeLessOrEqual 1024
  }
}

Describe 'Task status registration and sanitization' -Tag Unit {
  BeforeEach {
    $Script:Storage = [hashtable]::Synchronized(@{})
  }

  It 'records package details from a task object' {
    $Task = [pscustomobject]@{
      Config       = [ordered]@{ WinGetIdentifier = 'Acme.Widget' }
      CurrentState = [ordered]@{ Version = '1.2.3'; Installer = @(); Locale = @() }
      LastState    = [ordered]@{ Version = '1.2.2'; Installer = @(); Locale = @() }
      Status       = [System.Collections.Generic.List[string]]@('New', 'Updated')
      Logs         = [System.Collections.Generic.List[string]]@('New task', 'Checked 1.2.3')
    }

    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Widget' -Task $Task -WorkerName 'DumplingsWok1'

    $Record = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Widget']
    $Record.Identifier | Should -Be 'Acme.Widget'
    $Record.Version | Should -Be '1.2.3'
    $Record.Statuses | Should -Be @('New', 'Updated')
    $Record.Logs | Should -Be @('New task', 'Checked 1.2.3')
    $Record.Worker | Should -BeExactly 'DumplingsWok1'
    $Record.Submitted | Should -BeNullOrEmpty
    $Record.Error | Should -BeNullOrEmpty
  }

  It 'records confirmed submission evidence from real WinGet.Publication and legacy TaskData.Submissions receipts' {
    # 1. Single WinGet.Publication receipt using real Status field
    $TaskSubmitted = [pscustomobject]@{
      Config             = [ordered]@{ WinGetIdentifier = 'Acme.Pub' }
      CurrentState       = [ordered]@{ Version = '2.0.0' }
      Status             = [System.Collections.Generic.List[string]]@('Updated')
      PublicationResults = @([ordered]@{ TargetId = 'winget-pr'; PackageIdentifier = 'Acme.Pub'; PackageVersion = '2.0.0'; Status = 'Submitted'; PullRequestNumber = 42 })
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Pub' -Task $TaskSubmitted
    $Record = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Pub']
    $Record.Submitted | Should -BeTrue
    $Record.SubmissionStatus | Should -BeExactly 'Submitted'

    # 2. Multi-target mixed receipt (1 Submitted, 1 BlockedByPullRequest -> Submitted=$false, Partial:1/2)
    $TaskMixed = [pscustomobject]@{
      Config             = [ordered]@{ WinGetIdentifier = 'Acme.Multi' }
      CurrentState       = [ordered]@{ Version = '3.0.0' }
      PublicationResults = @(
        [ordered]@{ TargetId = 'target-a'; PackageIdentifier = 'Acme.Multi'; PackageVersion = '3.0.0'; Status = 'UpdatedPullRequest' }
        [ordered]@{ TargetId = 'target-b'; PackageIdentifier = 'Acme.Multi'; PackageVersion = '3.0.0'; Status = 'BlockedByPullRequest' }
      )
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Multi' -Task $TaskMixed
    $RecMixed = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Multi']
    $RecMixed.Submitted | Should -BeFalse
    $RecMixed.SubmissionStatus | Should -BeExactly 'Partial:1/2'

    # 3. Stale receipt for wrong version is ignored
    $TaskStale = [pscustomobject]@{
      Config             = [ordered]@{ WinGetIdentifier = 'Acme.Stale' }
      CurrentState       = [ordered]@{ Version = '4.0.0' }
      PublicationResults = @([ordered]@{ TargetId = 'winget-pr'; PackageIdentifier = 'Acme.Stale'; PackageVersion = '3.9.0'; Status = 'Submitted' })
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Stale' -Task $TaskStale
    $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Stale'].Submitted | Should -BeNullOrEmpty

    # 4. Legacy TaskData.Submissions["Log_$SnapshotId"] receipt
    $TaskLegacy = [pscustomobject]@{
      Config       = [ordered]@{ WinGetIdentifier = 'Acme.Legacy' }
      CurrentState = [ordered]@{ Version = '5.1.0' }
      SnapshotId   = 'snap-7'
      TaskData     = [ordered]@{
        Submissions = [ordered]@{
          'Log_snap-7' = [ordered]@{ PackageIdentifier = 'Acme.Legacy'; PackageVersion = '5.1.0'; Status = 'Submitted'; PullRequestNumber = 99 }
        }
      }
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Legacy' -Task $TaskLegacy
    $RecLegacy = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Legacy']
    $RecLegacy.Submitted | Should -BeTrue
    $RecLegacy.SubmissionStatus | Should -BeExactly 'Submitted'

    # 5. Legacy AlreadyPublished receipt
    $TaskAlready = [pscustomobject]@{
      Config       = [ordered]@{ WinGetIdentifier = 'Acme.Already' }
      CurrentState = [ordered]@{ Version = '5.2.0' }
      SnapshotId   = 'snap-8'
      TaskData     = [ordered]@{
        Submissions = [ordered]@{
          'Log_snap-8' = [ordered]@{ PackageIdentifier = 'Acme.Already'; PackageVersion = '5.2.0'; Status = 'AlreadyPublished' }
        }
      }
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Already' -Task $TaskAlready
    $RecAlready = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Already']
    $RecAlready.Submitted | Should -BeFalse
    $RecAlready.SubmissionStatus | Should -BeExactly 'AlreadyPublished'

    # 6. Two bound targets via real Task.Base New-DumplingsTaskContextData Services ReadOnlyDictionary where only 1 produced a receipt -> Partial:1/2, Submitted=$false
    $BaseTaskProps = New-DumplingsTaskContextData -Properties @{
      Name       = 'Acme.TwoTargets'
      ScriptText = 'param($Context)'
      Config     = [ordered]@{ WinGetIdentifier = 'Acme.TwoTargets' }
      Services   = @{ publish = @([pscustomobject]@{ Id = 'target-a'; ManifestPath = 'manifests' }, [pscustomobject]@{ Id = 'target-b'; ManifestPath = 'manifests' }) }
    }
    $TaskMissingTarget = [pscustomobject]@{
      Name               = $BaseTaskProps.Name
      Config             = $BaseTaskProps.Config
      Services           = $BaseTaskProps.Services
      CurrentState       = [ordered]@{ Version = '6.0.0' }
      PublicationResults = @([ordered]@{ TargetId = 'target-a'; PackageIdentifier = 'Acme.TwoTargets'; PackageVersion = '6.0.0'; Status = 'Submitted' })
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.TwoTargets' -Task $TaskMissingTarget
    $RecMissing = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.TwoTargets']
    $RecMissing.Submitted | Should -BeFalse
    $RecMissing.SubmissionStatus | Should -BeExactly 'Partial:1/2'

    # 7. Receipt missing PackageIdentifier / PackageVersion is rejected (Submitted=$null)
    $TaskNoIdentity = [pscustomobject]@{
      Config             = [ordered]@{ WinGetIdentifier = 'Acme.NoId' }
      CurrentState       = [ordered]@{ Version = '7.0.0' }
      PublicationResults = @([ordered]@{ Status = 'Submitted' })
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.NoId' -Task $TaskNoIdentity
    $RecNoId = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.NoId']
    $RecNoId.Submitted | Should -BeNullOrEmpty
    $RecNoId.SubmissionStatus | Should -BeNullOrEmpty

    # 8. Explicit publish binding (empty OR all targets failed with 0 receipts) must NEVER inherit stale legacy TaskData.Submissions receipt
    foreach ($PubSpec in @(
        @{ Name = 'Acme.PubDisabled'; Targets = @() }
        @{ Name = 'Acme.AllPubFailed'; Targets = @([pscustomobject]@{ Id = 'target-a'; ManifestPath = 'manifests' }, [pscustomobject]@{ Id = 'target-b'; ManifestPath = 'manifests' }) }
      )) {
      $Ctx = New-DumplingsTaskContextData -Properties @{
        Name       = $PubSpec.Name
        ScriptText = 'param($Context)'
        Config     = [ordered]@{ WinGetIdentifier = $PubSpec.Name }
        Services   = @{ publish = $PubSpec.Targets }
      }
      $TaskObj = [pscustomobject]@{
        Name               = $Ctx.Name
        Config             = $Ctx.Config
        Services           = $Ctx.Services
        CurrentState       = [ordered]@{ Version = '8.0.0' }
        SnapshotId         = 'snap-legacy'
        PublicationResults = @()
        TaskData           = [ordered]@{
          Submissions = [ordered]@{
            'Log_snap-legacy' = [ordered]@{ PackageIdentifier = $PubSpec.Name; PackageVersion = '8.0.0'; Status = 'Submitted'; PullRequestNumber = 123 }
          }
        }
      }
      Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName $PubSpec.Name -Task $TaskObj
      $Rec = $Script:Storage['__DumplingsTaskStatusRecords'][$PubSpec.Name]
      $Rec.Submitted | Should -BeNullOrEmpty
      $Rec.SubmissionStatus | Should -BeNullOrEmpty
    }
  }

  It 'prefers the effective submission identifier over the current identifier' {
    $Task = [pscustomobject]@{
      Config = [ordered]@{ WinGetIdentifier = 'Acme.Widget'; WinGetNewPackageIdentifier = 'Acme.WidgetPro' }
    }

    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Widget' -Task $Task

    $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Widget'].Identifier | Should -Be 'Acme.WidgetPro'
  }

  It 'falls back to the last state version when the current state has none' {
    $Task = [pscustomobject]@{
      Config       = [ordered]@{}
      CurrentState = [ordered]@{ Version = $null }
      LastState    = [ordered]@{ Version = '1.2.2' }
    }

    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Widget' -Task $Task

    $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Widget'].Version | Should -Be '1.2.2'
  }

  It 'tolerates task objects without package state properties' {
    $Task = [pscustomobject]@{ Config = [ordered]@{ Type = 'SimpleTask' } }

    { Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Plain' -Task $Task } | Should -Not -Throw

    $Record = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Plain']
    $Record.Identifier | Should -BeNullOrEmpty
    $Record.Version | Should -BeNullOrEmpty
    $Record.Statuses | Should -BeNullOrEmpty
    $Record.Logs | Should -BeNullOrEmpty
  }

  It 'keeps only the most recent logs and truncates long entries' {
    $LongEntry = 'x' * 600
    $Task = [pscustomobject]@{
      Config = [ordered]@{}
      Logs   = [System.Collections.Generic.List[string]]@(@('oldest') + @(1..25 | ForEach-Object { "entry ${_}" }) + @($LongEntry))
    }

    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Widget' -Task $Task

    $Record = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Widget']
    $Record.Logs.Count | Should -Be 20
    $Record.Logs | Should -Not -Contain 'oldest'
    $Record.Logs[-1].EndsWith('...[truncated]') | Should -BeTrue
    $Record.Logs[-1].Length | Should -BeLessThan 600
  }

  It 'redacts tokens, auth headers, signed URLs, and configured secrets before truncation and enforces byte cap' {
    $PrevSecret = Get-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore
    try {
      $Global:DumplingsSecret = @{ CustomApiKey = 'superSecretValue98765' }
      $Task = [pscustomobject]@{
        Config = [ordered]@{}
        Status = [System.Collections.Generic.List[string]]@('Updated', 'ghp_9999999999abcdef999999')
        Logs   = [System.Collections.Generic.List[string]]@(
          'Header Authorization: Bearer tok_secret_header_value',
          'GitHub token ghp_1234567890abcdef123456 leaked',
          'Telegram https://api.telegram.org/bot123456:ABCDEF_ghijklmno12345/sendMessage',
          'Signed https://cdn.example.test/file.exe?sig=secretSigVal&token=abc123&X-Goog-Signature=googSig98765&sas=sasSecret1&ok=1',
          'Custom superSecretValue98765 and https://alice:myPass99@host.example.test/a and https://onlyUserToken77@host.example.test/b and https://:passOnly88@host.example.test/c and https://userColonOnly66:@host.example.test/d'
        )
      }
      Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Secret' -Task $Task -InvocationError 'Matrix syt_abcdefghijklmnopqrstuv failed'

      $Record = $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Secret']
      $AllText = ($Record.Statuses -join "`n") + "`n" + ($Record.Logs -join "`n") + "`n" + $Record.Error
      $AllText | Should -Not -Match 'tok_secret_header_value|ghp_1234567890|ghp_9999999999|ABCDEF_ghijklmno12345|secretSigVal|abc123|googSig98765|sasSecret1|superSecretValue98765|myPass99|onlyUserToken77|passOnly88|userColonOnly66|syt_abcdefghijklmnopqrstuv'
      $AllText | Should -Match '<redacted>'

      # Byte budget enforcement holds for logs, oversized status flags, AND escaped control-character errors
      $ManyLogs = @(1..15 | ForEach-Object { "log-${_}-" + ('a' * 400) })
      $Bounded = ConvertTo-NormalizedTaskStatusRecord -Record @{ Logs = $ManyLogs; Error = 'tail error' } -LogLimit 20 -TextLimit 500 -MaxRecordBytes 2048
      $Bounded.Logs.Count | Should -BeLessThan 15
      $Bounded.Logs[-1] | Should -BeLike 'log-15-*'
      [Text.Encoding]::UTF8.GetByteCount(($Bounded | ConvertTo-Json -Depth 6 -Compress)) | Should -BeLessOrEqual 2048

      $HugeStatuses = @(1..64 | ForEach-Object { "status-flag-${_}-" + ('s' * 100) })
      $BoundedStatuses = ConvertTo-NormalizedTaskStatusRecord -Record @{ Statuses = $HugeStatuses; Error = 'err' } -MaxRecordBytes 1024
      [Text.Encoding]::UTF8.GetByteCount(($BoundedStatuses | ConvertTo-Json -Depth 6 -Compress)) | Should -BeLessOrEqual 1024

      $CtrlError = ([string][char]1) * 16000
      $BoundedCtrl = ConvertTo-NormalizedTaskStatusRecord -Record @{ Error = $CtrlError } -ErrorLimit 65536 -MaxRecordBytes 4096
      [Text.Encoding]::UTF8.GetByteCount(($BoundedCtrl | ConvertTo-Json -Depth 6 -Compress)) | Should -BeLessOrEqual 4096
    } finally {
      if ($PrevSecret) { $Global:DumplingsSecret = $PrevSecret.Value }
      else { Remove-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore }
    }
  }

  It 'records the invocation error' {
    $ErrorRecord = $null
    try { throw 'simulated failure' } catch { $ErrorRecord = $_ }

    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Broken' -Task $null -InvocationError $ErrorRecord

    $Script:Storage['__DumplingsTaskStatusRecords']['Acme.Broken'].Error | Should -BeLike '*simulated failure*'
  }
}

Describe 'Task status report export' -Tag Unit {
  BeforeEach {
    $Script:Storage = [hashtable]::Synchronized(@{})
    $Script:TaskStates = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $Script:OutputPath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
  }

  It 'merges task states with recorded details and writes both report files' {
    $Script:TaskStates['Acme.Widget'] = 'Succeeded'
    $Script:TaskStates['Acme.Broken'] = 'Failed'
    $Script:TaskStates['Acme.Dependent'] = 'Blocked'
    $Task = [pscustomobject]@{
      Config       = [ordered]@{ WinGetIdentifier = 'Acme.Widget' }
      CurrentState = [ordered]@{ Version = '1.2.3' }
      Status       = [System.Collections.Generic.List[string]]@('Updated')
      Logs         = [System.Collections.Generic.List[string]]@('Checked 1.2.3')
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Widget' -Task $Task
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Broken' -Task $null -InvocationError 'boom'

    $ReportPath = Export-DumplingsTaskStatusReport -TaskStates $Script:TaskStates -Storage $Script:Storage -OutputPath $Script:OutputPath -StopReason 'Completed'

    $Json = Get-Content -LiteralPath (Join-Path $ReportPath 'status.json') -Raw | ConvertFrom-Json
    $Json.schemaVersion | Should -Be 2
    $Json.stopReason | Should -Be 'Completed'
    $Json.summary.total | Should -Be 3
    $Json.summary.succeeded | Should -Be 1
    $Json.summary.failed | Should -Be 1
    $Json.summary.blocked | Should -Be 1
    $Json.summary.updated | Should -Be 1
    @($Json.tasks).Count | Should -Be 3
    $Json.tasks[0].name | Should -Be 'Acme.Broken'
    $Json.tasks[0].error | Should -Be 'boom'
    $Widget = @($Json.tasks | Where-Object -Property name -EQ -Value 'Acme.Widget')[0]
    $Widget.state | Should -Be 'Succeeded'
    $Widget.identifier | Should -Be 'Acme.Widget'
    $Widget.version | Should -Be '1.2.3'
    $Widget.updated | Should -BeTrue
    $Widget.submitted | Should -BeNullOrEmpty
    # Assert raw JSON array type WITHOUT wrapping in @() so single/empty flags never unroll to string/null
    ($Widget.statuses -is [array]) | Should -BeTrue
    $Widget.statuses.Count | Should -Be 1
    $Widget.statuses[0] | Should -BeExactly 'Updated'
    ($Widget.logs -is [array]) | Should -BeTrue
    $Widget.logs.Count | Should -Be 1
    $Widget.logs[0] | Should -BeExactly 'Checked 1.2.3'
    $Dependent = @($Json.tasks | Where-Object -Property name -EQ -Value 'Acme.Dependent')[0]
    $Dependent.state | Should -Be 'Blocked'
    $Dependent.version | Should -BeNullOrEmpty
    ($Dependent.statuses -is [array]) | Should -BeTrue
    $Dependent.statuses.Count | Should -Be 0
    ($Dependent.logs -is [array]) | Should -BeTrue
    $Dependent.logs.Count | Should -Be 0

    $Html = Get-Content -LiteralPath (Join-Path $ReportPath 'index.html') -Raw
    $Html | Should -BeLike "*loadReport('status.json'*"
    $Html | Should -BeLike "*fetch('history/index.json')*"
    $Html | Should -BeLike '*var loadSeq = 0*'
    $Html | Should -BeLike '*id="run-select"*'
    $Html | Should -BeLike '*id="expand-all"*'
    $Html | Should -BeLike '*id="collapse-all"*'
    $Html | Should -BeLike '*details.length >= 100*'
    $Html | Should -Not -BeLike '*Acme.Widget*'
  }

  It 'keeps a single task as a JSON array and does not embed task data in the page' {
    $Script:TaskStates['Acme.Broken'] = 'Failed'
    $Task = [pscustomobject]@{
      Config = [ordered]@{}
      Logs   = [System.Collections.Generic.List[string]]@('<script>alert(1)</script>')
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Broken' -Task $Task

    $ReportPath = Export-DumplingsTaskStatusReport -TaskStates $Script:TaskStates -Storage $Script:Storage -OutputPath $Script:OutputPath

    $Json = Get-Content -LiteralPath (Join-Path $ReportPath 'status.json') -Raw | ConvertFrom-Json
    @($Json.tasks).Count | Should -Be 1
    $Json.stopReason | Should -Be 'Completed'
    $Json.tasks[0].logs[0] | Should -Be '<script>alert(1)</script>'

    $Html = Get-Content -LiteralPath (Join-Path $ReportPath 'index.html') -Raw
    $Html | Should -Not -BeLike '*alert(1)*'
  }

  It 'writes an empty report when no task was planned' {
    $ReportPath = Export-DumplingsTaskStatusReport -TaskStates $Script:TaskStates -Storage $Script:Storage -OutputPath $Script:OutputPath

    $Json = Get-Content -LiteralPath (Join-Path $ReportPath 'status.json') -Raw | ConvertFrom-Json
    $Json.summary.total | Should -Be 0
    @($Json.tasks).Count | Should -Be 0
    Test-Path -LiteralPath (Join-Path $ReportPath 'index.html') -PathType Leaf | Should -BeTrue
  }

  It 'classifies rate-limit, timeout, network, validation, source, and task categories accurately without matching bare version numbers' {
    $Script:TaskStates['Acme.RateLimit'] = 'Failed'
    $Script:TaskStates['Acme.Timeout'] = 'Failed'
    $Script:TaskStates['Acme.Network'] = 'Failed'
    $Script:TaskStates['Acme.Validation'] = 'Failed'
    $Script:TaskStates['Acme.Source'] = 'Failed'
    $Script:TaskStates['Acme.SimpleLog'] = 'Failed'
    $Script:TaskStates['Acme.VersionNum'] = 'Failed'

    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.RateLimit' -Task $null -InvocationError 'You have exceeded a secondary rate limit. Retry-After: 300'
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Timeout' -Task $null -InvocationError 'Operation timed out after 60s'
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Network' -Task $null -InvocationError 'Response status code does not indicate success: 503 (Service Unavailable).'
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Validation' -Task $null -InvocationError 'Manifest validation failed: InvalidFieldValue.'
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Source' -Task $null -InvocationError '[Installer #1/1 (Architecture=x64)] Installer tracking requires a non-empty InstallerUrl.'
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.VersionNum' -Task $null -InvocationError 'Unexpected parser mismatch for release 500 or build 429 in feed'
    $SimpleTask = [pscustomobject]@{
      Config = [ordered]@{ Type = 'SimpleTask' }
      Logs   = [System.Collections.Generic.List[string]]@('Starting sync', '❌ No matching asset for selector')
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.SimpleLog' -Task $SimpleTask

    $Sampler = [pscustomobject]@{}
    $Sampler | Add-Member -MemberType ScriptMethod -Name GetSnapshot -Value {
      [pscustomobject]@{
        ElapsedMs              = 42500
        SlowTaskHeartbeatCount = 2
        HighMemoryAlertCount   = 1
        Peaks                  = [pscustomobject]@{ ManagedMB = 256.4 }
        DiskSummary            = [pscustomobject]@{ FreeGB = 120.5 }
        TopSlowTasks           = @([pscustomobject]@{ Task = 'Acme.Network'; Worker = 'DumplingsWok0'; ElapsedMs = 30200; Outcome = 'Failed' })
      }
    }
    $Script:Storage['__DumplingsTelemetrySampler'] = $Sampler

    $ReportPath = Export-DumplingsTaskStatusReport -TaskStates $Script:TaskStates -Storage $Script:Storage -OutputPath $Script:OutputPath -StopReason 'Completed'
    $Json = Get-Content -LiteralPath (Join-Path $ReportPath 'status.json') -Raw | ConvertFrom-Json

    ($Json.tasks | Where-Object name -EQ 'Acme.RateLimit').errorCategory | Should -BeExactly 'rate-limit'
    ($Json.tasks | Where-Object name -EQ 'Acme.Timeout').errorCategory | Should -BeExactly 'timeout'
    ($Json.tasks | Where-Object name -EQ 'Acme.Network').errorCategory | Should -BeExactly 'network'
    ($Json.tasks | Where-Object name -EQ 'Acme.Network').durationSeconds | Should -Be 30.2
    ($Json.tasks | Where-Object name -EQ 'Acme.Validation').errorCategory | Should -BeExactly 'validation'
    ($Json.tasks | Where-Object name -EQ 'Acme.Source').errorCategory | Should -BeExactly 'source'
    ($Json.tasks | Where-Object name -EQ 'Acme.VersionNum').errorCategory | Should -BeExactly 'task'
    $SimpleEntry = $Json.tasks | Where-Object name -EQ 'Acme.SimpleLog'
    $SimpleEntry.error | Should -BeExactly 'No matching asset for selector'
    $SimpleEntry.errorCategory | Should -BeExactly 'source'

    $Json.summary.failureCategories.'rate-limit' | Should -Be 1
    $Json.summary.failureCategories.timeout | Should -Be 1
    $Json.summary.failureCategories.network | Should -Be 1
    $Json.summary.failureCategories.validation | Should -Be 1
    $Json.summary.failureCategories.source | Should -Be 2
    $Json.summary.failureCategories.task | Should -Be 1
    $Json.telemetry.elapsedSeconds | Should -Be 42.5
  }

  It 'records RealVersion and effective PackageVersion in status.json' {
    $Script:TaskStates['Acme.Tagged'] = 'Succeeded'
    $Script:TaskStates['Acme.Plain'] = 'Succeeded'

    $TaggedTask = [pscustomobject]@{
      Config       = [ordered]@{ WinGetIdentifier = 'Acme.Tagged' }
      CurrentState = [ordered]@{ Version = 'gui-v192'; RealVersion = '192.0.0' }
    }
    $PlainTask = [pscustomobject]@{
      Config       = [ordered]@{ WinGetIdentifier = 'Acme.Plain' }
      CurrentState = [ordered]@{ Version = '3.4.5' }
    }
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Tagged' -Task $TaggedTask
    Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Acme.Plain' -Task $PlainTask

    $ReportPath = Export-DumplingsTaskStatusReport -TaskStates $Script:TaskStates -Storage $Script:Storage -OutputPath $Script:OutputPath -StopReason 'Completed'
    $Json = Get-Content -LiteralPath (Join-Path $ReportPath 'status.json') -Raw | ConvertFrom-Json

    $Tagged = $Json.tasks | Where-Object name -EQ 'Acme.Tagged'
    $Tagged.version | Should -BeExactly 'gui-v192'
    $Tagged.realVersion | Should -BeExactly '192.0.0'
    $Tagged.packageVersion | Should -BeExactly '192.0.0'

    $Plain = $Json.tasks | Where-Object name -EQ 'Acme.Plain'
    $Plain.version | Should -BeExactly '3.4.5'
    $Plain.realVersion | Should -BeNullOrEmpty
    $Plain.packageVersion | Should -BeExactly '3.4.5'
  }

  It 'exports SimpleTask logs, respects InvocationError precedence, and handles info-only failed tasks under StrictMode v3' {
    Set-StrictMode -Version 3.0
    try {
      $Script:TaskStates['Simple.InfoOnlyFail'] = 'Failed'
      $Script:TaskStates['Simple.ThrownAndLogged'] = 'Failed'
      $Script:TaskStates['Simple.Succeeded'] = 'Succeeded'
      $Script:TaskStates['Simple.Skipped'] = 'Skipped'

      $InfoOnly = [pscustomobject]@{
        Type                = 'SimpleTask'
        Config              = [ordered]@{ Type = 'SimpleTask' }
        Logs                = [Collections.Generic.List[string]]@('Starting provider sync', '⚠️ Minor warning')
        InvocationSucceeded = $false
        InvocationSkipped   = $false
      }
      $ThrownAndLogged = [pscustomobject]@{
        Type                = 'SimpleTask'
        Config              = [ordered]@{ Type = 'SimpleTask' }
        Logs                = [Collections.Generic.List[string]]@('Step 1', '❌ Logged secondary error', 'secret ghp_1234567890abcdef123456')
        InvocationSucceeded = $false
        InvocationSkipped   = $false
      }
      $SucceededSimple = [pscustomobject]@{
        Type                = 'SimpleTask'
        Config              = [ordered]@{ Type = 'SimpleTask' }
        Logs                = [Collections.Generic.List[string]]@('Fetched 42 entries')
        InvocationSucceeded = $true
        InvocationSkipped   = $false
      }
      $SkippedSimple = [pscustomobject]@{
        Type                = 'SimpleTask'
        Config              = [ordered]@{ Type = 'SimpleTask' }
        Logs                = [Collections.Generic.List[string]]::new()
        InvocationSucceeded = $false
        InvocationSkipped   = $true
      }

      Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Simple.InfoOnlyFail' -Task $InfoOnly
      Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Simple.ThrownAndLogged' -Task $ThrownAndLogged -InvocationError 'Primary thrown failure'
      Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Simple.Succeeded' -Task $SucceededSimple
      Register-DumplingsTaskStatus -Storage $Script:Storage -TaskName 'Simple.Skipped' -Task $SkippedSimple

      $ReportPath = Export-DumplingsTaskStatusReport -TaskStates $Script:TaskStates -Storage $Script:Storage -OutputPath $Script:OutputPath -StopReason 'Completed'
      $Json = Get-Content -LiteralPath (Join-Path $ReportPath 'status.json') -Raw | ConvertFrom-Json

      $InfoEntry = $Json.tasks | Where-Object name -EQ 'Simple.InfoOnlyFail'
      $InfoEntry.logs | Should -Be @('Starting provider sync', '⚠️ Minor warning')
      $InfoEntry.error | Should -BeNullOrEmpty
      $InfoEntry.errorCategory | Should -BeExactly 'task'

      $ThrownEntry = $Json.tasks | Where-Object name -EQ 'Simple.ThrownAndLogged'
      $ThrownEntry.error | Should -BeExactly 'Primary thrown failure'
      ($ThrownEntry.logs -join "`n") | Should -Not -Match 'ghp_1234567890'
      ($ThrownEntry.logs -join "`n") | Should -Match '<redacted>'

      $OkEntry = $Json.tasks | Where-Object name -EQ 'Simple.Succeeded'
      $OkEntry.logs | Should -Be @('Fetched 42 entries')
      $OkEntry.error | Should -BeNullOrEmpty

      $SkipEntry = $Json.tasks | Where-Object name -EQ 'Simple.Skipped'
      @($SkipEntry.logs).Count | Should -Be 0
      $SkipEntry.error | Should -BeNullOrEmpty
    } finally {
      Set-StrictMode -Off
    }
  }
}

Describe 'Status history merging, compaction, streaks, and sanitization' -Tag Unit {
  It 'merges runs idempotently, tiers full vs compact with cleanSucceededTasks, computes accurate streaks, scrubs legacy runs, and enforces byte/age pruning' {
    $Work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $HistDir = Join-Path $Work 'prior-history'
    $RunsDir = Join-Path $HistDir 'runs'
    $OutDir = Join-Path $Work 'pages-out'
    $null = New-Item -Path $RunsDir -ItemType Directory -Force

    # Run 1 (oldest, 10 days old -> pruned by MaxAgeDays = 7)
    $RunOld = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = '2026-12-01T00-00-00Z_run-100-a1'
      generatedAt = '2026-12-01T00:00:00Z'; stopReason = 'Completed'; run = @{ runId = '100'; runAttempt = '1' }
      summary = @{ total = 1; failed = 1; succeeded = 0 }; tasks = @(@{ name = 'Acme.OldOnly'; state = 'Failed'; error = 'old'; errorCategory = 'task' })
    }
    [IO.File]::WriteAllText((Join-Path $RunsDir "$($RunOld.runKey).json"), ($RunOld | ConvertTo-Json -Depth 8 -Compress))

    # Run 2 (pre-v2 unsanitized legacy run -> must be rejected/skipped cleanly by strict v2 enforcement!)
    $Run2 = [ordered]@{
      generatedAt = '2026-12-15T10-00-00Z'; stopReason = 'Completed'; run = @{ runId = '200'; runNumber = '200' }
      summary = @{ total = 3; failed = 1; succeeded = 2 }
      tasks = @(
        @{ name = 'Acme.Flaky'; state = 'Failed'; logs = @('raw secret ghp_1234567890abcdef123456'); error = 'err ghp_1234567890abcdef123456'; errorCategory = 'network' }
        @{ name = 'Acme.Recovered'; state = 'Failed'; logs = @('old fail'); error = 'fail once'; errorCategory = 'source' }
        @{ name = 'Acme.Clean'; state = 'Succeeded'; statuses = @(); logs = @() }
      )
    }
    [IO.File]::WriteAllText((Join-Path $RunsDir '2026-12-15T10-00-00Z_run-200.json'), ($Run2 | ConvertTo-Json -Depth 8 -Compress))

    # Run 2b (valid v2 run -> retained, compacted when beyond MaxFullRuns = 1, and secret scrubbed)
    $Run2v2 = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = '2026-12-15T10-30-00Z_run-200b-a1'
      generatedAt = '2026-12-15T10:30:00Z'; stopReason = 'Completed'; run = @{ runId = '200b'; runNumber = '200'; runAttempt = '1' }
      summary = @{ total = 3; failed = 2; succeeded = 1 }
      tasks = @(
        @{ name = 'Acme.Flaky'; state = 'Failed'; logs = @('log ghp_1234567890abcdef123456'); error = 'err ghp_1234567890abcdef123456'; errorCategory = 'network' }
        @{ name = 'Acme.Recovered'; state = 'Failed'; logs = @('old fail'); error = 'fail once'; errorCategory = 'source' }
        @{ name = 'Acme.Clean'; state = 'Succeeded'; statuses = @(); logs = @() }
      )
    }
    [IO.File]::WriteAllText((Join-Path $RunsDir "$($Run2v2.runKey).json"), ($Run2v2 | ConvertTo-Json -Depth 8 -Compress))

    # Run 3 (Incomplete placeholder -> must NOT break streaks or count as observation)
    $Run3 = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = '2026-12-15T11-00-00Z_run-201-a1'
      generatedAt = '2026-12-15T11:00:00Z'; stopReason = 'Incomplete'; run = @{ runId = '201'; runAttempt = '1' }
      summary = @{ total = 0; failed = 0; succeeded = 0 }; tasks = @()
    }
    [IO.File]::WriteAllText((Join-Path $RunsDir "$($Run3.runKey).json"), ($Run3 | ConvertTo-Json -Depth 8 -Compress))

    # Run 4 (Acme.Flaky Skipped -> suspends streak without breaking it; Acme.Recovered Succeeded -> resets streak!)
    $Run4 = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = '2026-12-15T12-00-00Z_run-202-a1'
      generatedAt = '2026-12-15T12:00:00Z'; stopReason = 'Completed'; run = @{ runId = '202'; runAttempt = '1' }
      summary = @{ total = 3; failed = 0; succeeded = 2; skipped = 1 }
      tasks = @(
        @{ name = 'Acme.Flaky'; state = 'Skipped'; statuses = @(); logs = @() }
        @{ name = 'Acme.Recovered'; state = 'Succeeded'; statuses = @(); logs = @() }
        @{ name = 'Acme.Clean'; state = 'Succeeded'; statuses = @(); logs = @() }
      )
    }
    [IO.File]::WriteAllText((Join-Path $RunsDir "$($Run4.runKey).json"), ($Run4 | ConvertTo-Json -Depth 8 -Compress))

    # Run 5 (Current newest run: Acme.Flaky Failed again -> streak=2 across Skipped+Incomplete! Acme.Recovered Failed -> streak=1 because Run 4 Succeeded!)
    $Run5 = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = '2026-12-15T13-00-00Z_run-203-a1'
      generatedAt = '2026-12-15T13:00:00Z'; stopReason = 'Completed'; run = @{ runId = '203'; runAttempt = '1' }
      summary = @{ total = 3; failed = 2; succeeded = 1 }
      tasks = @(
        @{ name = 'Acme.Flaky'; state = 'Failed'; error = 'timeout again'; errorCategory = 'timeout'; statuses = @(); logs = @('log') }
        @{ name = 'Acme.Recovered'; state = 'Failed'; error = 'new failure'; errorCategory = 'source'; statuses = @(); logs = @() }
        @{ name = 'Acme.Clean'; state = 'Succeeded'; statuses = @(); logs = @() }
      )
    }
    $CurrentFile = Join-Path $Work 'current-status.json'
    [IO.File]::WriteAllText($CurrentFile, ($Run5 | ConvertTo-Json -Depth 8 -Compress))

    $Now = [datetimeoffset]::Parse('2026-12-15T14:00:00Z')
    $Res = Merge-DumplingsStatusHistory -CurrentStatusFile $CurrentFile -HistoryDirectory $HistDir -OutputDirectory $OutDir -MaxFullRuns 1 -MaxCompactRuns 10 -MaxAgeDays 7 -NowUtc $Now

    $Res.RetainedRuns | Should -Be 4
    $Res.FullRuns | Should -Be 1
    $Res.CompactRuns | Should -Be 3
    $Res.LatestRunKey | Should -BeExactly '2026-12-15T13-00-00Z_run-203-a1'

    $Index = Get-Content -LiteralPath (Join-Path $OutDir 'history/index.json') -Raw | ConvertFrom-Json -DateKind String
    $Index.runCount | Should -Be 4
    $Index.runs[0].runKey | Should -BeExactly '2026-12-15T13-00-00Z_run-203-a1'
    $Index.runs[0].compacted | Should -BeFalse
    $Index.runs[0].sha256 | Should -Match '\A[0-9a-f]{64}\z'
    $Index.runs[1].compacted | Should -BeTrue

    # Compacted Run 4 retains cleanSucceededTasks so membership is never lost
    $Compacted4 = Get-Content -LiteralPath (Join-Path $OutDir 'history/runs/2026-12-15T12-00-00Z_run-202-a1.json') -Raw | ConvertFrom-Json -DateKind String
    $Compacted4.compacted | Should -BeTrue
    @($Compacted4.cleanSucceededTasks) | Should -Contain 'Acme.Recovered'
    @($Compacted4.cleanSucceededTasks) | Should -Contain 'Acme.Clean'

    # Pre-v2 Run 2 was skipped cleanly; v2 Run 2b was retained with secrets scrubbed
    (Test-Path -LiteralPath (Join-Path $OutDir 'history/runs/2026-12-15T10-00-00Z_run-200.json')) | Should -BeFalse
    $V2Snap = Get-Content -LiteralPath (Join-Path $OutDir 'history/runs/2026-12-15T10-30-00Z_run-200b-a1.json') -Raw | ConvertFrom-Json -DateKind String
    $V2Flaky = $V2Snap.tasks | Where-Object name -EQ 'Acme.Flaky'
    $V2Flaky.error | Should -Not -Match 'ghp_1234567890'
    $V2Flaky.error | Should -Match '<redacted>'
    ($V2Flaky.logs -join "`n") | Should -Not -Match 'ghp_1234567890'

    # Failure streaks: Acme.Flaky = 2 consecutive (Failed -> Skipped -> Incomplete -> Failed), Acme.Recovered = 1 consecutive / 2 total (Failed -> Succeeded -> Incomplete -> Failed)
    $Failures = Get-Content -LiteralPath (Join-Path $OutDir 'history/failures.json') -Raw | ConvertFrom-Json -DateKind String
    $Flaky = $Failures.tasks | Where-Object name -EQ 'Acme.Flaky'
    $Recov = $Failures.tasks | Where-Object name -EQ 'Acme.Recovered'
    ($Failures.tasks | Where-Object name -EQ 'Acme.OldOnly') | Should -BeNullOrEmpty
    $Flaky.failureCount | Should -Be 2
    $Flaky.consecutiveFailures | Should -Be 2
    $Flaky.skippedOrBlockedCount | Should -Be 1
    $Flaky.lastErrorCategory | Should -BeExactly 'timeout'
    $Recov.failureCount | Should -Be 2
    $Recov.consecutiveFailures | Should -Be 1
    $Recov.lastState | Should -BeExactly 'Failed'

    # Redeploying an older run MUST NOT regress root status.json or duplicate entries
    $OlderFile = Join-Path $Work 'older-redeploy.json'
    [IO.File]::WriteAllText($OlderFile, ($Run4 | ConvertTo-Json -Depth 8 -Compress))
    $Res2 = Merge-DumplingsStatusHistory -CurrentStatusFile $OlderFile -HistoryDirectory (Join-Path $OutDir 'history') -OutputDirectory $OutDir -MaxFullRuns 1 -MaxCompactRuns 10 -MaxAgeDays 7 -NowUtc $Now
    $Res2.RetainedRuns | Should -Be 4
    $Res2.LatestRunKey | Should -BeExactly '2026-12-15T13-00-00Z_run-203-a1'
    $RootStatus = Get-Content -LiteralPath (Join-Path $OutDir 'status.json') -Raw | ConvertFrom-Json -DateKind String
    $RootStatus.runKey | Should -BeExactly '2026-12-15T13-00-00Z_run-203-a1'
    Test-Path -LiteralPath (Join-Path $OutDir 'index.html') -PathType Leaf | Should -BeTrue
  }

  It 'rejects unsafe run keys and prunes oldest runs to stay within MaxTotalBytes' {
    Test-DumplingsStatusRunKey -RunKey '../escape' | Should -BeFalse
    Test-DumplingsStatusRunKey -RunKey '.hidden' | Should -BeFalse
    Test-DumplingsStatusRunKey -RunKey 'ghp_1234567890abcdef123456' | Should -BeFalse
    Test-DumplingsStatusRunKey -RunKey 'prefix_ghp_1234567890abcdef123456' | Should -BeFalse
    Test-DumplingsStatusRunKey -RunKey 'ghp_1234567890abcdef123456-test' | Should -BeFalse
    Test-DumplingsStatusRunKey -RunKey 'prefix_ghp_1234567890abcdef123456-build' | Should -BeFalse
    (Protect-DumplingsStatusText -Text 'prefix_ghp_1234567890abcdef123456-build') | Should -BeExactly 'prefix_<redacted>-build'
    (Protect-DumplingsStatusText -Text 'ghp_1234567890abcdef123456=value') | Should -BeExactly '<redacted>=value'
    Test-DumplingsStatusRunKey -RunKey '2026-12-15T13-00-00Z_run-203-a1' | Should -BeTrue

    $Work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $HistDir = Join-Path $Work 'hist'
    $RunsDir = Join-Path $HistDir 'runs'
    $OutDir = Join-Path $Work 'out'
    $null = New-Item -Path $RunsDir -ItemType Directory -Force
    $BigPad = 'z' * 40000
    foreach ($idx in 1..3) {
      $r = [ordered]@{
        schemaVersion = 2; sanitized = $true; runKey = "2026-12-15T1${idx}-00-00Z_run-30${idx}-a1"
        generatedAt = "2026-12-15T1${idx}:00:00Z"; stopReason = 'Completed'; run = @{ runId = "30${idx}"; runAttempt = '1' }
        summary = @{ total = 1; failed = 1; succeeded = 0 }
        tasks = @(@{ name = "Acme.Big${idx}"; state = 'Failed'; error = $BigPad; errorCategory = 'task' })
      }
      $path = if ($idx -lt 3) { Join-Path $RunsDir "$($r.runKey).json" } else { Join-Path $Work 'cur.json' }
      [IO.File]::WriteAllText($path, ($r | ConvertTo-Json -Depth 8 -Compress))
    }
    $Res = Merge-DumplingsStatusHistory -CurrentStatusFile (Join-Path $Work 'cur.json') -HistoryDirectory $HistDir -OutputDirectory $OutDir -MaxFullRuns 3 -MaxCompactRuns 5 -MaxTotalBytes 90000 -NowUtc ([datetimeoffset]::Parse('2026-12-15T15:00:00Z'))
    $Res.RetainedRuns | Should -Be 1
    $Res.LatestRunKey | Should -BeExactly '2026-12-15T13-00-00Z_run-303-a1'
  }

  It 'enforces strict boolean sanitized flag, scrubs historical fields, preserves updated tasks in compaction, prevents runKey collisions, uses deterministic failures timestamp, and counts index.html in TotalBytes' {
    $Work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $HistDir = Join-Path $Work 'hist'
    $RunsDir = Join-Path $HistDir 'runs'
    $OutDir = Join-Path $Work 'out'
    $OutNoHtml = Join-Path $Work 'out-nohtml'
    $null = New-Item -Path $RunsDir -ItemType Directory -Force

    # Older run with string "false" sanitized marker -> must be REJECTED/skipped cleanly by strict v2 enforcement!
    $RejectedKey = '2026-12-15T09-30-00Z_rejected-string-false'
    $RejectedPrior = [ordered]@{
      schemaVersion = 2; sanitized = 'false'; runKey = $RejectedKey
      generatedAt = '2026-12-15T09:30:00Z'; stopReason = 'Completed'
      run = @{ runId = '500'; runAttempt = '1' }
      summary = @{ total = 1; succeeded = 1; failed = 0 }
      tasks = @(@{ name = 'Acme.Rejected'; state = 'Succeeded'; logs = @('must-reject-string-false') })
    }
    [IO.File]::WriteAllText((Join-Path $RunsDir "${RejectedKey}.json"), ($RejectedPrior | ConvertTo-Json -Depth 8 -Compress))

    # Valid v2 run with secret in version & extra telemetry field, updated=true with empty statuses, AND colliding runKey with another runId
    $SharedKey = '2026-12-15T10-00-00Z_shared-key'
    $Prior = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = $SharedKey
      generatedAt = '2026-12-15T10:00:00Z'; stopReason = 'Completed'
      run = @{ runId = '501'; runAttempt = '1'; secretExtra = 'ghp_1111111111abcdef111111' }
      telemetry = @{ elapsedSeconds = 12.5; leakedExtra = 'ghp_2222222222abcdef222222' }
      summary = @{ total = 1; succeeded = 1; failed = 0 }
      tasks = @(
        @{
          name = 'Acme.UpdatedSilent'; state = 'Succeeded'; updated = $true; statuses = @()
          version = '1.0-ghp_3333333333abcdef333333'; logs = @('log-token ghp_3333333333abcdef333333')
        }
      )
    }
    [IO.File]::WriteAllText((Join-Path $RunsDir "${SharedKey}.json"), ($Prior | ConvertTo-Json -Depth 8 -Compress))

    # Second historical run with DIFFERENT runId but SAME runKey -> must deduplicate so index never contains duplicate filename
    $Collider = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = '2026-12-15T11-00-00Z_run-502-a1'
      generatedAt = '2026-12-15T11:00:00Z'; stopReason = 'Completed'
      run = @{ runId = '502'; runAttempt = '1' }
      summary = @{ total = 1; succeeded = 1; failed = 0 }
      tasks = @(@{ name = 'Acme.UpdatedSilent'; state = 'Succeeded'; updated = $true; statuses = @(); version = '1.0-ghp_4444444444abcdef444444'; logs = @() })
    }
    # Write a file whose embedded runKey collides with SharedKey but has a different runId
    $Collider2 = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = $SharedKey
      generatedAt = '2026-12-15T10:00:00Z'; stopReason = 'Completed'
      run = @{ runId = '599'; runAttempt = '1'; secretExtra = 'ghp_1111111111abcdef111111' }
      telemetry = @{ elapsedSeconds = 12.5; leakedExtra = 'ghp_2222222222abcdef222222' }
      summary = @{ total = 1; succeeded = 1; failed = 0 }
      tasks = @(
        @{
          name = 'Acme.UpdatedSilent'; state = 'Succeeded'; updated = $true; statuses = @()
          version = '1.0-ghp_3333333333abcdef333333'; logs = @('log-token ghp_3333333333abcdef333333')
        }
      )
    }
    [IO.File]::WriteAllText((Join-Path $RunsDir '2026-12-15T10-00-00Z_collider-alt.json'), ($Collider2 | ConvertTo-Json -Depth 8 -Compress))
    [IO.File]::WriteAllText((Join-Path $RunsDir "$($Collider.runKey).json"), ($Collider | ConvertTo-Json -Depth 8 -Compress))

    $Cur = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = '2026-12-15T12-00-00Z_run-503-a1'
      generatedAt = '2026-12-15T12:00:00Z'; stopReason = 'Completed'
      run = @{ runId = '503'; runAttempt = '1' }
      summary = @{ total = 1; succeeded = 1; failed = 0 }
      tasks = @(@{ name = 'Acme.Ok'; state = 'Succeeded'; statuses = @(); logs = @() })
    }
    $CurFile = Join-Path $Work 'cur.json'
    [IO.File]::WriteAllText($CurFile, ($Cur | ConvertTo-Json -Depth 8 -Compress))

    $FixedNow = [datetimeoffset]::Parse('2026-12-15T15:30:00Z')
    $ResHtml = Merge-DumplingsStatusHistory -CurrentStatusFile $CurFile -HistoryDirectory $HistDir -OutputDirectory $OutDir -MaxFullRuns 1 -MaxCompactRuns 5 -NowUtc $FixedNow
    $ResNoHtml = Merge-DumplingsStatusHistory -CurrentStatusFile $CurFile -HistoryDirectory $HistDir -OutputDirectory $OutNoHtml -MaxFullRuns 1 -MaxCompactRuns 5 -NowUtc $FixedNow -NoHtml

    # Rejected string-"false" run was skipped; colliding valid v2 runKey resolved to 1 entry (3 retained total)
    (Test-Path -LiteralPath (Join-Path $OutDir "history/runs/${RejectedKey}.json")) | Should -BeFalse
    $ResHtml.RetainedRuns | Should -Be 3
    $Index = Get-Content -LiteralPath (Join-Path $OutDir 'history/index.json') -Raw | ConvertFrom-Json -DateKind String
    @($Index.runs | Where-Object runKey -EQ $SharedKey).Count | Should -Be 1

    # Failures index uses deterministic NowUtc timestamp and empty tasks is a real JSON array
    $Failures = Get-Content -LiteralPath (Join-Path $OutDir 'history/failures.json') -Raw | ConvertFrom-Json -DateKind String
    $Failures.generatedAt | Should -BeExactly '2026-12-15T15:30:00Z'
    $Failures.taskCount | Should -Be 0
    ($Failures.tasks -is [array]) | Should -BeTrue
    $Failures.tasks.Count | Should -Be 0

    # Compacted snapshot kept updated=true task, scrubbed version/logs, stripped extra keys
    $CompRaw = Get-Content -LiteralPath (Join-Path $OutDir "history/runs/${SharedKey}.json") -Raw
    $CompRaw | Should -Not -Match 'ghp_1111111111|ghp_2222222222|ghp_3333333333|must-reject-string-false|secretExtra|leakedExtra'
    $Comp = $CompRaw | ConvertFrom-Json -DateKind String
    $Comp.compacted | Should -BeTrue
    $Comp.tasks.Count | Should -Be 1
    $Comp.tasks[0].name | Should -BeExactly 'Acme.UpdatedSilent'
    $Comp.tasks[0].logs.Count | Should -Be 1
    $Comp.tasks[0].logs[0] | Should -Match '<redacted>'

    # TotalBytes includes index.html bytes accurately
    $HtmlBytes = [IO.File]::ReadAllBytes((Join-Path $OutDir 'index.html')).Length
    ($ResHtml.TotalBytes - $ResNoHtml.TotalBytes) | Should -Be $HtmlBytes

    # Historical snapshot with implausible future timestamp (2099) must be skipped and not displace current run
    $FutureWork = Join-Path $Work 'future-test'
    $FutureHist = Join-Path $FutureWork 'hist/runs'
    $FutureOut = Join-Path $FutureWork 'out'
    $null = New-Item -Path $FutureHist -ItemType Directory -Force
    $FutureRun = [ordered]@{
      schemaVersion = 2; sanitized = $true; runKey = '2099-01-01T00-00-00Z_run-9999-a1'
      generatedAt = '2099-01-01T00:00:00Z'; stopReason = 'Completed'; run = @{ runId = '9999'; runAttempt = '1' }
      summary = @{ total = 0; succeeded = 0; failed = 0 }; tasks = @()
    }
    [IO.File]::WriteAllText((Join-Path $FutureHist "$($FutureRun.runKey).json"), ($FutureRun | ConvertTo-Json -Depth 8 -Compress))
    $ResFuture = Merge-DumplingsStatusHistory -CurrentStatusFile $CurFile -HistoryDirectory (Join-Path $FutureWork 'hist') -OutputDirectory $FutureOut -NowUtc $FixedNow
    $ResFuture.LatestRunKey | Should -BeExactly '2026-12-15T12-00-00Z_run-503-a1'
    $ResFuture.RetainedRuns | Should -Be 1

    # Current snapshot with implausible future timestamp (2099) must throw
    $FutureCurFile = Join-Path $FutureWork 'future-cur.json'
    [IO.File]::WriteAllText($FutureCurFile, ($FutureRun | ConvertTo-Json -Depth 8 -Compress))
    { Merge-DumplingsStatusHistory -CurrentStatusFile $FutureCurFile -HistoryDirectory (Join-Path $FutureWork 'hist') -OutputDirectory $FutureOut -NowUtc $FixedNow } | Should -Throw '*implausible future timestamp*'
  }
}
