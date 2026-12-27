# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Describe 'Explicit task effects without class methods' -Tag Unit, Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package, Messaging.Telegram
    function global:Write-Log { param($Object, $Level) }
  }
  BeforeEach {
    $Global:DumplingsPreference = @{}
    $Global:DumplingsStorage = @{ __DumplingsWinGetSubmissionClaims = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase) }
    $Directory = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
    $null = New-Item (Join-Path $Directory.FullName 'Script.ps1')
    $TestPub = [pscustomobject]@{ Id = 'test-pub'; ManifestPath = 'manifests' }
    $Task = [pscustomobject]@{
      Name = 'Effects'; Path = $Directory.FullName; ScriptPath = (Join-Path $Directory.FullName 'Script.ps1')
      Config = @{ WinGetIdentifier = 'Example.Effects'; SkipInstallerAnalysis = $true }
      CurrentState = $null; LastState = [ordered]@{}; Status = @(); Logs = [Collections.Generic.List[string]]::new()
      MessageEnabled = $false; MessageSessionGeneration = 0; LastQueuedMessage = $null; LastQueuedSessionKey = $null; LastQueuedTicket = $null
      InstallerFiles = @{}; InstallerFileEvidence = @{}; InstallerSignatureRecords = [ordered]@{}
      InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}; InstallerSignatureBaseline = $null
      WrittenStatePath = $null; TaskData = $null; SavedTaskData = $null; SnapshotId = $null; IceSnapshot = $null; SourceInputCursor = $null
      Services = @{ publish = @($TestPub) }; PublicationResults = [Collections.Generic.List[object]]::new()
    }
    $Task.CurrentState = [ordered]@{
      Version = '1.1'; RealVersion = '1.1.0'; Installer = @(@{ Architecture = 'x64'; InstallerUrl = 'https://example.invalid/ambient.exe' })
      Locale = @(@{ Locale = 'en-US'; Key = 'ReleaseNotes'; Value = 'Ambient notes' })
    }
    $Task.Logs.Add('ambient log')
    $Candidate = [ordered]@{
      Version = '2.0'; ReleaseTime = '2026-02-01'
      Installer = @(@{ Architecture = 'x64'; InstallerUrl = 'https://example.invalid/override.exe' })
      Locale    = @(@{ Locale = 'en-US'; Key = 'ReleaseNotes'; Value = 'Override notes' })
    }
    $AmbientBefore = Copy-Object $Task.CurrentState
    $CandidateBefore = Copy-Object $Candidate
    $File = Join-Path $Directory.FullName 'borrowed.exe'
    [IO.File]::WriteAllBytes($File, [byte[]](1, 2, 3))
    $Files = @{ $Candidate.Installer[0].InstallerUrl = $File }
  }

  It 'writes <Severity> with the expected log marker and no pipeline output' -ForEach @(
    @{ Severity = 'default'; Recorded = 'message' }, @{ Severity = 'Log'; Recorded = 'message' }, @{ Severity = 'Info'; Recorded = 'message' },
    @{ Severity = 'Verbose'; Recorded = $null }, @{ Severity = 'Warning'; Recorded = '⚠️ message' }, @{ Severity = 'Error'; Recorded = '❌ message' }
  ) {
    $Options = if ($Severity -eq 'default') { @{} } else { @{ Level = $Severity } }
    @(Write-DumplingsTaskLog -Context $Task -Message 'message' @Options).Count | Should -Be 0
    $Expected = @('ambient log')
    if ($Recorded) { $Expected += $Recorded }
    $Task.Logs.ToArray() | Should -Be $Expected
  }

  It 'logs to the console on simple object and dictionary contexts without Logs' {
    Mock Write-Log -ModuleName TaskEffects {}
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { throw 'unexpected message' }
    foreach ($Simple in @([pscustomobject]@{ Name = 'simple' }, @{ Name = 'dictionary'; MessageEnabled = $true })) {
      @(Write-DumplingsTaskLog -Context $Simple -Message 'simple warning' -Level Warning).Count | Should -Be 0
    }
    Should -Invoke Write-Log -ModuleName TaskEffects -Times 2 -Exactly -ParameterFilter { $Object -eq 'simple warning' -and $Level -eq 'Warning' }
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
  }

  It 'preserves a nonterminating caught error at Error severity' {
    Mock Out-Host -ModuleName TaskEffects {}
    try { throw 'reader failed' } catch {
      $Original = $_
      $output = @(Write-DumplingsTaskLog -Context $Task -Level Error -ErrorRecord $_ -ErrorAction Stop)
    }
    $output.Count | Should -Be 0
    $Task.Logs[-1] | Should -BeExactly '❌ reader failed'
    Should -Invoke Out-Host -ModuleName TaskEffects -Times 1 -Exactly -ParameterFilter { $InputObject -eq $Original }
  }

  It 'logs a caught error once and writes the ErrorRecord to Out-Host without emitting verbose diagnostics by default' {
    $HostRecords = [Collections.Generic.List[object]]::new()
    Mock Out-Host -ModuleName TaskEffects { param($InputObject) $HostRecords.Add($InputObject) }
    try { throw 'fixture failure' } catch {
      $Original = $_
      $Output = @(Write-DumplingsTaskWarning -Context $Task -ErrorRecord $_ -Verbose:$false 4>&1)
    }
    $Output.Count | Should -Be 0
    $Task.Logs.Count | Should -Be 2
    $Task.Logs[-1] | Should -BeExactly '⚠️ fixture failure'
    $HostRecords.Count | Should -Be 1
    $HostRecords[0] | Should -Be $Original
  }

  It 'keeps the source location and stack on the verbose stream and multiline details out of the warning' {
    Mock Out-Host -ModuleName TaskEffects {}
    try { throw "fixture failure`nextra details" } catch {
      $Original = $_
      $Trace = @(Write-DumplingsTaskWarning -Context $Task -Message 'Could not read the release notes' -ErrorRecord $_ -Verbose 4>&1)
    }
    $Task.Logs.Count | Should -Be 2
    $Task.Logs[-1] | Should -BeExactly '⚠️ Could not read the release notes: fixture failure'
    $Trace.Count | Should -Be 2
    $Trace[0] | Should -BeOfType ([System.Management.Automation.VerboseRecord])
    $Trace[0].Message | Should -BeExactly "$($Original.InvocationInfo.ScriptName):$($Original.InvocationInfo.ScriptLineNumber):$($Original.InvocationInfo.OffsetInLine)"
    $Trace[1].Message | Should -BeExactly $Original.ScriptStackTrace
    Should -Invoke Out-Host -ModuleName TaskEffects -Times 1 -Exactly -ParameterFilter { $InputObject -eq $Original }
  }

  It 'applies all permission gates even with explicit inputs' {
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { throw 'unexpected message' }
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication { throw 'unexpected submission' }
    Write-DumplingsTaskState -Context $Task -CurrentState $Candidate
    Send-DumplingsTaskMessage -Context $Task -CurrentState $Candidate
    Submit-DumplingsTaskManifest -Context $Task -CurrentState $Candidate
    Test-Path (Join-Path $Task.Path 'State.yaml') | Should -BeFalse
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
    Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Times 0 -Exactly
  }

  It 'writes B with isolated signer history and leaves A and its log intact' {
    $Global:DumplingsPreference.EnableWrite = $true
    $Task.InstallerSignatureBaseline = @{ SchemaVersion = 1; Variants = @{ ambient = @{ Baseline = @{} } } }
    Write-DumplingsTaskState -Context $Task
    $AmbientBefore = Copy-Object $Task.CurrentState
    $PreviousLog = $Task.WrittenStatePath
    $PreviousText = Get-Content $PreviousLog -Raw
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      @{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }
    }
    Write-DumplingsTaskState -Context $Task -CurrentState $Candidate -LastState $null -InstallerFiles $Files
    $Saved = Get-Content (Join-Path $Task.Path 'Log_2.yaml') -Raw | ConvertFrom-Yaml -Ordered
    $Saved.State.Version | Should -BeExactly '2.0'
    $Saved.State.Contains('RealVersion') | Should -BeFalse
    $Saved.State.Contains('InstallerSignatures') | Should -BeFalse
    (Get-Content $PreviousLog -Raw) | Should -BeExactly $PreviousText
    Test-ObjectValueEqual $Candidate $CandidateBefore | Should -BeTrue
    Test-ObjectValueEqual $Task.CurrentState $AmbientBefore | Should -BeTrue
    Test-Path $File | Should -BeTrue
  }

  It 'queues rendered B without retaining caller data or enabling ambient log callbacks' {
    $Global:DumplingsPreference.EnableMessage = $true
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { [pscustomobject]@{ State = 'Pending' } }
    $Send = @{ Context = $Task; CurrentState = $Candidate; LastState = $null; Status = @('Updated', 'Changed'); Logs = @('explicit log') }
    Send-DumplingsTaskMessage @Send
    Send-DumplingsTaskMessage @Send
    $Candidate.Locale[0].Value = 'too late'
    Write-DumplingsTaskLog -Context $Task -Message 'later'
    $Task.LastQueuedMessage | Should -Match 'Override notes'
    $Task.LastQueuedMessage | Should -Match 'explicit log'
    $Task.LastQueuedMessage | Should -Not -Match 'ambient|RealVersion|later|too late'
    $Task.MessageEnabled | Should -BeFalse
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 1 -Exactly -ParameterFilter { $SessionKey -eq 'PackageState:Example.Effects:0' -and $AsMarkdown }
    Send-DumplingsTaskMessage -Context $Task
    $Task.LastQueuedMessage | Should -Match 'Ambient notes'
    $Task.LastQueuedMessage | Should -Match 'RealVersion'
  }

  It 'rejects following an explicit snapshot before enabling notifications or sending it' {
    $Global:DumplingsPreference.EnableMessage = $true
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { throw 'unexpected message' }
    { Send-DumplingsTaskMessage -Context $Task -CurrentState $Candidate -FollowLog } | Should -Throw '*requires the adopted task state*'
    Write-DumplingsTaskLog -Context $Task -Message 'later'
    $Task.MessageEnabled | Should -BeFalse
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
  }

  It 'refreshes the followed state only for normal log calls, not a silent callback or verbose logs' {
    $Global:DumplingsPreference.EnableMessage = $true
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { [pscustomobject]@{ State = 'Pending' } }
    Send-DumplingsTaskMessage -Context $Task -FollowLog
    $Logger = New-DumplingsTaskLogger -Context $Task -NoNotify
    $null = $Logger.Invoke('isolated diagnostic', 'Info')
    Write-DumplingsTaskLog -Context $Task -Level Verbose -Message 'console only'
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 1 -Exactly
    Write-DumplingsTaskLog -Context $Task -Message 'later'
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 2 -Exactly
    $Task.LastQueuedMessage | Should -Match 'Ambient notes'
    $Task.LastQueuedMessage | Should -Match 'later'
    $Task.LastQueuedMessage | Should -Not -Match 'console only'
  }

  It 'shows the supplied snapshot and leaves the release and log untouched' {
    Mock ConvertTo-PackageTaskMessage -ModuleName TaskEffects { 'markdown' }
    Mock Show-Markdown -ModuleName TaskEffects { 'rendered' }
    Mock Write-Log -ModuleName TaskEffects {}
    @(Show-DumplingsTaskState -Context $Task -CurrentState $Candidate -LastState $null -Logs @()).Count | Should -Be 0
    Should -Invoke ConvertTo-PackageTaskMessage -ModuleName TaskEffects -Times 1 -Exactly -ParameterFilter {
      $Format -eq 'Markdown' -and $Task.CurrentState.Version -eq '2.0' -and $null -eq $Task.LastState -and $Task.Logs.Count -eq 0
    }
    Should -Invoke Write-Log -ModuleName TaskEffects -Times 1 -Exactly -ParameterFilter { $Object -eq 'rendered' }
    $Task.Logs.ToArray() | Should -Be @('ambient log')
    Test-ObjectValueEqual $Task.CurrentState $AmbientBefore | Should -BeTrue
  }

  It 'passes the selected prior state, overlapping status flags and empty logs to the renderer' {
    $Global:DumplingsPreference.EnableMessage = $true
    Mock ConvertTo-PackageTaskMessage -ModuleName TaskEffects { 'rendered' }
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { [pscustomobject]@{ State = 'Pending' } }
    Send-DumplingsTaskMessage -Context $Task -CurrentState $Candidate -LastState @{ Version = 'prior' } -StatusFlags Updated, Changed -Logs @()
    Should -Invoke ConvertTo-PackageTaskMessage -ModuleName TaskEffects -Times 1 -Exactly -ParameterFilter {
      $Task.CurrentState.Version -eq '2.0' -and $Task.LastState.Version -eq 'prior' -and ($Task.Status -join '|') -ceq 'Updated|Changed' -and $Task.Logs.Count -eq 0
    }
  }

  It 'generates B manifests through dry publication without changing either snapshot or publishing' {
    $Global:DumplingsPreference = @{ EnableSubmit = $true; EnableMessage = $true; Dry = $true }
    $Global:DumplingsOutput = Join-Path $Directory.FullName 'output'
    $Task.MessageEnabled = $true
    $CapturedView = $null
    Mock Get-DumplingsTaskDeliveryProvider -ModuleName TaskEffects {
      @{
        InvokePublication = {
          param($Publication, $ViewTask, [bool]$Dry, [string]$OutputPath, [bool]$SkipAnalysis, $Logger)
          $Script:CapturedView = [pscustomobject]@{
            Version = $ViewTask.CurrentState.Version
            Url     = $ViewTask.CurrentState.Installer[0].InstallerUrl
            HasFile = $ViewTask.InstallerFiles.Contains($ViewTask.CurrentState.Installer[0].InstallerUrl)
            Dry     = $Dry
          }
          [ordered]@{ Status = 'Planned'; TargetId = $Publication.Id; PackageIdentifier = 'Example.Effects'; PackageVersion = $ViewTask.CurrentState.Version }
        }
        SaveReceipt = { param($ViewTask, $Receipt) }
      }
    }
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { throw 'unexpected message' }
    Submit-DumplingsTaskManifest -Context $Task -CurrentState $Candidate -InstallerFiles $Files -LastState $null
    $Script:CapturedView.Version | Should -BeExactly '2.0'
    $Script:CapturedView.Url | Should -BeExactly $Candidate.Installer[0].InstallerUrl
    $Script:CapturedView.HasFile | Should -BeTrue
    $Script:CapturedView.Dry | Should -BeTrue
    Test-ObjectValueEqual $Task.CurrentState $AmbientBefore | Should -BeTrue
    Test-ObjectValueEqual $Candidate $CandidateBefore | Should -BeTrue
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    Test-Path $File | Should -BeTrue
    $Task.Logs | Should -Contain 'Planned (dry run)'
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
  }

  It 'applies -SubmissionOptions without mutating Context.Config' {
    $Global:DumplingsPreference = @{ EnableSubmit = $true; Dry = $true }
    $Captured = [Collections.Generic.List[object]]::new()
    Mock Get-DumplingsTaskDeliveryProvider -ModuleName TaskEffects {
      @{
        InvokePublication = {
          param($Publication, $ViewTask, [bool]$Dry, [string]$OutputPath, [bool]$SkipAnalysis, $Logger)
          $Captured.Add([pscustomobject]@{ Name = $ViewTask.Name; IgnorePRCheck = [bool]$ViewTask.Config['IgnorePRCheck']; NewId = $ViewTask.Config['WinGetNewPackageIdentifier'] })
          [ordered]@{ Status = 'Planned'; TargetId = $Publication.Id }
        }
        SaveReceipt = { param($ViewTask, $Receipt) }
      }
    }

    # Unknown override key rejected
    { Submit-DumplingsTaskManifest -Context $Task -SubmissionOptions @{ BadKey = $true } } | Should -Throw '*Unsupported submission override*'

    # Parent submits with overrides; Config remains immutable
    Submit-DumplingsTaskManifest -Context $Task -SubmissionOptions @{ IgnorePRCheck = $true; WinGetNewPackageIdentifier = 'Example.Effects.V2' }
    $Task.Config.ContainsKey('IgnorePRCheck') | Should -BeFalse
    $Task.Config.ContainsKey('WinGetNewPackageIdentifier') | Should -BeFalse
    $Captured.Count | Should -Be 1
    $Captured[0].IgnorePRCheck | Should -BeTrue
    $Captured[0].NewId | Should -BeExactly 'Example.Effects.V2'
  }

  It 'isolates delivery provider scriptblocks per ThreadJob runspace' {
    $EffectsModulePath = (Get-Module TaskEffects).Path
    $Jobs = @(1..2 | ForEach-Object {
        $WorkerId = $_
        Start-ThreadJob -ArgumentList $EffectsModulePath, $WorkerId -ScriptBlock {
          param($ModPath, $Id)
          Import-Module $ModPath -Force -ErrorAction Stop
          $MyRunspaceId = [runspace]::DefaultRunspace.Id
          Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers @{
            Probe = { [pscustomobject]@{ Worker = $Id; DefiningRunspace = $MyRunspaceId; ExecutingRunspace = [runspace]::DefaultRunspace.Id } }.GetNewClosure()
          }
          Start-Sleep -Milliseconds 150
          $Provider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
          & $Provider['Probe']
        }
      })
    try {
      $Jobs | Wait-Job | Out-Null
      $Results = @($Jobs | Receive-Job)
      $Results.Count | Should -Be 2
      foreach ($Item in $Results) {
        $Item.DefiningRunspace | Should -Be $Item.ExecutingRunspace
      }
      @($Results.Worker | Sort-Object) | Should -Be @(1, 2)
    } finally {
      $Jobs | Remove-Job -Force
    }
  }

  It 'updates followed Telegram notifications on uncaught errors, redacts secrets including Values-shadowed keys and URI-encoded values, and honors FollowedOnly, Always, and Never' {
    $Global:DumplingsPreference = @{ EnableMessage = $true }
    $HadPrevSecret = $null -ne (Get-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore)
    $PrevSecretValue = if ($HadPrevSecret) { $Global:DumplingsSecret } else { $null }
    $Global:DumplingsSecret = @{
      Values       = 'not-a-method'
      CustomApiKey = 'super+secret/value=999'
      ShortApiKey  = 'k9z'
      NumericPin   = 654321
      Password     = 'pass word+1'
      Host         = 'example'
    }
    $Sent = [Collections.Generic.List[object]]::new()
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects {
      param($Message, $QueueKey, $SessionKey, [switch]$AsMarkdown)
      $Sent.Add([pscustomobject]@{ Message = $Message; QueueKey = $QueueKey; SessionKey = $SessionKey; AsMarkdown = [bool]$AsMarkdown })
      [pscustomobject]@{ State = 'Queued' }
    }

    try {
      # 1. Followed task receives sanitized ❌ error edit redacting raw, lowercase percent-encoded, form-encoded (+), short 3-char key, numeric PIN, while preserving unrelated hostname 'example.com'.
      Send-DumplingsTaskMessage -Context $Task -FollowLog
      $Sent.Count | Should -Be 1
      $LowerEncoded = [regex]::Replace([Uri]::EscapeDataString('super+secret/value=999'), '%[0-9A-F]{2}', { param($m) $m.Value.ToLowerInvariant() })
      $FormEncoded = [Net.WebUtility]::UrlEncode('pass word+1')
      $Err = [Management.Automation.ErrorRecord]::new(
        [InvalidOperationException]::new("Commit to https://example.com failed with Bearer secret-bearer-tok, ${LowerEncoded}, ${FormEncoded}, key=k9z, pin=654321, and ghp_1234567890abcdef123456"),
        'SubFail',
        [Management.Automation.ErrorCategory]::InvalidOperation,
        $null
      )
      Invoke-DumplingsTaskUncaughtErrorNotification -Task $Task -TaskName 'Effects' -InvocationError $Err -Policy 'FollowedOnly'
      $Sent.Count | Should -Be 2
      $Sent[1].SessionKey | Should -BeExactly $Sent[0].SessionKey
      $Sent[1].Message | Should -Match 'Task failed'
      $Sent[1].Message | Should -Match 'example'
      $Sent[1].Message | Should -Not -Match 'super\+secret'
      $Sent[1].Message | Should -Not -Match ([regex]::Escape($LowerEncoded))
      $Sent[1].Message | Should -Not -Match ([regex]::Escape($FormEncoded))
      $Sent[1].Message | Should -Not -Match 'k9z'
      $Sent[1].Message | Should -Not -Match '654321'
      $Sent[1].Message | Should -Not -Match 'secret-bearer-tok'
      $Sent[1].Message | Should -Not -Match 'ghp_1234567890abcdef123456'

      # 2. Policy Never suppresses notification even on a followed task.
      $NeverTask = [pscustomobject]@{
        Name = 'NeverTask'; Config = @{ WinGetIdentifier = 'Example.Never' }
        CurrentState = $Candidate; LastState = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
        Status = [Collections.Generic.List[string]]::new(); Logs = [Collections.Generic.List[string]]::new()
        MessageEnabled = $true; MessageSessionGeneration = 0L; LastQueuedSessionKey = $null; LastQueuedMessage = $null; LastQueuedTicket = $null
      }
      Invoke-DumplingsTaskUncaughtErrorNotification -Task $NeverTask -TaskName 'NeverTask' -InvocationError $Err -Policy 'Never'
      $Sent.Count | Should -Be 2

      # 3. Unfollowed task (or SimpleTask) is skipped under FollowedOnly and notified under Always (sanitizing prefix/label too).
      $Simple = [pscustomobject]@{ Type = 'SimpleTask'; Name = 'SimpleCrash-654321'; Config = @{} }
      Invoke-DumplingsTaskUncaughtErrorNotification -Task $Simple -TaskName 'SimpleCrash-654321' -InvocationError $Err -Policy 'FollowedOnly'
      $Sent.Count | Should -Be 2

      Invoke-DumplingsTaskUncaughtErrorNotification -Task $Simple -TaskName 'SimpleCrash-654321' -InvocationError $Err -Policy 'Always'
      $Sent.Count | Should -Be 3
      $Sent[2].QueueKey | Should -BeExactly 'TaskError:SimpleCrash-654321'
      $Sent[2].Message | Should -Not -Match '654321'

      # 4. Publication AggregateException refreshes followed message without duplicate generic line when warning already logged (single-target, multi-target, and legacy formats),
      #    but does NOT suppress generic Task failed line when 'Publication failed' only appears in an informational log!
      $AggErr = [Management.Automation.ErrorRecord]::new(
        [AggregateException]::new('One or more manifest publications failed; successful target receipts were retained.', @([InvalidOperationException]::new('HTTP 403'))),
        'PubAgg',
        [Management.Automation.ErrorCategory]::InvalidOperation,
        $null
      )
      $ExpectedSent = 3
      foreach ($WarnLine in @(
          "`u{26A0}`u{FE0F} Publication failed: HTTP 403",
          "`u{26A0}`u{FE0F} [github] Publication failed: HTTP 403",
          "`u{26A0}`u{FE0F} Publication 'github' failed: HTTP 403"
        )) {
        $PubTask = [pscustomobject]@{
          Name = 'PubTask'; Config = @{ WinGetIdentifier = 'Example.Pub' }
          CurrentState = $Candidate; LastState = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
          Status = [Collections.Generic.List[string]]::new(); Logs = [Collections.Generic.List[string]]::new()
          MessageEnabled = $true; MessageSessionGeneration = 0L; LastQueuedSessionKey = $null; LastQueuedMessage = $null; LastQueuedTicket = $null
        }
        $PubTask.Logs.Add($WarnLine)
        Invoke-DumplingsTaskUncaughtErrorNotification -Task $PubTask -TaskName 'PubTask' -InvocationError $AggErr -Policy 'FollowedOnly'
        $ExpectedSent++
        $Sent.Count | Should -Be $ExpectedSent
        @($PubTask.Logs).Count | Should -Be 1 -Because "matching warning '$WarnLine' must suppress duplicate Task failed line"
      }
      $InfoOnlyPubTask = [pscustomobject]@{
        Name = 'PubTaskInfo'; Config = @{ WinGetIdentifier = 'Example.Pub' }
        CurrentState = $Candidate; LastState = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
        Status = [Collections.Generic.List[string]]::new(); Logs = [Collections.Generic.List[string]]::new()
        MessageEnabled = $true; MessageSessionGeneration = 0L; LastQueuedSessionKey = $null; LastQueuedMessage = $null; LastQueuedTicket = $null
      }
      $InfoOnlyPubTask.Logs.Add('Pull request submitted: "Fix Publication failed handling" - https://github.com/microsoft/winget-pkgs/pull/1')
      Invoke-DumplingsTaskUncaughtErrorNotification -Task $InfoOnlyPubTask -TaskName 'PubTaskInfo' -InvocationError $AggErr -Policy 'FollowedOnly'
      $ExpectedSent++
      $Sent.Count | Should -Be $ExpectedSent
      @($InfoOnlyPubTask.Logs).Count | Should -Be 2 -Because 'informational text mentioning Publication failed must not suppress generic Task failed error line'
      $InfoOnlyPubTask.Logs[1] | Should -Match 'Task failed'
    } finally {
      if ($HadPrevSecret) { $Global:DumplingsSecret = $PrevSecretValue }
      else { Remove-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore }
    }
  }

  It 'delivers multi-transport Telegram and Matrix task messages with independent dedup, failure isolation, reset, and uncaught error fan-out' {
    $Global:DumplingsPreference = @{ EnableMessage = $true }
    $TaskEffectsMod = Get-Module -Name TaskEffects
    $PrevConfig = & $TaskEffectsMod { $Script:DumplingsPluginConfiguration }
    $TestConfig = @{}
    foreach ($K in $PrevConfig.Keys) { $TestConfig[$K] = $PrevConfig[$K] }
    $TestConfig['Transports'] = @('Telegram', 'Matrix')

    $TgSent = [Collections.Generic.List[object]]::new()
    $MtSent = [Collections.Generic.List[object]]::new()
    $script:FailTelegram = $false

    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects {
      param($Message, $QueueKey, $SessionKey, [switch]$AsMarkdown)
      if ($script:FailTelegram) { throw 'Simulated Telegram failure' }
      $Ticket = [pscustomobject]@{ State = 'Queued' }
      $TgSent.Add([pscustomobject]@{ Message = $Message; QueueKey = $QueueKey; SessionKey = $SessionKey; AsMarkdown = [bool]$AsMarkdown; Ticket = $Ticket })
      return $Ticket
    }
    Mock Send-QueuedMatrixMessage -ModuleName TaskEffects {
      param($Message, $QueueKey, $SessionKey, [switch]$AsMarkdown)
      $Ticket = [pscustomobject]@{ State = 'Queued' }
      $MtSent.Add([pscustomobject]@{ Message = $Message; QueueKey = $QueueKey; SessionKey = $SessionKey; AsMarkdown = [bool]$AsMarkdown; Ticket = $Ticket })
      return $Ticket
    }

    & $TaskEffectsMod { param($Cfg) $Script:DumplingsPluginConfiguration = $Cfg } $TestConfig
    try {
      # 1. Both Telegram (MarkdownV2) and Matrix (Markdown) receive the release message once (duplicate transport entry deduped).
      Send-DumplingsTaskMessage -Context $Task -FollowLog
      $TgSent.Count | Should -Be 1
      $MtSent.Count | Should -Be 1
      $TgSent[0].AsMarkdown | Should -BeTrue
      $MtSent[0].AsMarkdown | Should -BeTrue
      $TgSent[0].SessionKey | Should -BeExactly 'PackageState:Example.Effects:0'
      $MtSent[0].SessionKey | Should -BeExactly 'PackageState:Example.Effects:0'

      # 2. Identical state suppresses both transports independently.
      Send-DumplingsTaskMessage -Context $Task -FollowLog
      $TgSent.Count | Should -Be 1
      $MtSent.Count | Should -Be 1

      # 3. Failing only Telegram ticket causes re-send to retry Telegram ONLY without duplicating Matrix!
      $TgSent[0].Ticket.State = 'Failed'
      Send-DumplingsTaskMessage -Context $Task -FollowLog
      $TgSent.Count | Should -Be 2
      $MtSent.Count | Should -Be 1

      # 4. Reset advances generation across both transports and clears per-transport dedup state.
      Reset-DumplingsTaskMessage -Context $Task
      Send-DumplingsTaskMessage -Context $Task -FollowLog
      $TgSent.Count | Should -Be 3
      $MtSent.Count | Should -Be 2
      $TgSent[2].SessionKey | Should -BeExactly 'PackageState:Example.Effects:1'
      $MtSent[1].SessionKey | Should -BeExactly 'PackageState:Example.Effects:1'

      # 5. Single-transport failure isolation: Telegram throws, Matrix still delivers!
      Reset-DumplingsTaskMessage -Context $Task
      $script:FailTelegram = $true
      Send-DumplingsTaskMessage -Context $Task -FollowLog
      $TgSent.Count | Should -Be 3
      $MtSent.Count | Should -Be 3
      $MtSent[2].SessionKey | Should -BeExactly 'PackageState:Example.Effects:2'
      $script:FailTelegram = $false

      # 6. Always uncaught error policy fans out to both Telegram and Matrix.
      $Simple = [pscustomobject]@{ Type = 'SimpleTask'; Name = 'DualCrash'; Config = @{} }
      $Err = [Management.Automation.ErrorRecord]::new(
        [InvalidOperationException]::new('Dual transport crash'),
        'DualFail',
        [Management.Automation.ErrorCategory]::InvalidOperation,
        $null
      )
      Invoke-DumplingsTaskUncaughtErrorNotification -Task $Simple -TaskName 'DualCrash' -InvocationError $Err -Policy 'Always'
      $TgSent.Count | Should -Be 4
      $MtSent.Count | Should -Be 4
      $TgSent[3].QueueKey | Should -BeExactly 'TaskError:DualCrash'
      $MtSent[3].QueueKey | Should -BeExactly 'TaskError:DualCrash'

      # 7. Matrix-only configuration populates legacy primary-ticket fields (LastQueuedTicket/SessionKey/Message) and resets cleanly.
      $MatrixOnlyCfg = @{}
      foreach ($K in $PrevConfig.Keys) { $MatrixOnlyCfg[$K] = $PrevConfig[$K] }
      $MatrixOnlyCfg['Transports'] = @('Matrix')
      & $TaskEffectsMod { param($Cfg) $Script:DumplingsPluginConfiguration = $Cfg } $MatrixOnlyCfg

      $MatrixOnlyTask = [pscustomobject]@{
        Name = 'MatrixOnly'; Config = @{ WinGetIdentifier = 'Example.MatrixOnly' }
        CurrentState = $Candidate; LastState = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
        Status = [Collections.Generic.List[string]]::new(); Logs = [Collections.Generic.List[string]]::new()
        MessageEnabled = $false; MessageSessionGeneration = 0L; LastQueuedSessionKey = $null; LastQueuedMessage = $null; LastQueuedTicket = $null
      }
      Send-DumplingsTaskMessage -Context $MatrixOnlyTask -FollowLog
      $TgSent.Count | Should -Be 4
      $MtSent.Count | Should -Be 5
      $MatrixOnlyTask.LastQueuedSessionKey | Should -BeExactly 'PackageState:Example.MatrixOnly:0'
      $MatrixOnlyTask.LastQueuedMessage | Should -Not -BeNullOrEmpty
      $MatrixOnlyTask.LastQueuedTicket | Should -Be $MtSent[4].Ticket
      $MatrixOnlyTask.LastQueuedByTransport['Matrix'].Ticket | Should -Be $MtSent[4].Ticket

      # Identical resend is suppressed; Reset advances generation and re-enqueues Matrix.
      Send-DumplingsTaskMessage -Context $MatrixOnlyTask -FollowLog
      $MtSent.Count | Should -Be 5
      Reset-DumplingsTaskMessage -Context $MatrixOnlyTask
      Send-DumplingsTaskMessage -Context $MatrixOnlyTask -FollowLog
      $MtSent.Count | Should -Be 6
      $MatrixOnlyTask.LastQueuedSessionKey | Should -BeExactly 'PackageState:Example.MatrixOnly:1'

      # 8. Remote ticket failure in ProcessWorker mode is detected via coordinator ticket-state refresh before suppressing dedup!
      Import-Module (Join-Path $PSScriptRoot '../../../../Core/Libraries/CoordinatorRpc.psm1') -Force -ErrorAction Stop
      $RemoteReqId = [guid]::NewGuid()
      $RemoteTicket = [Dumplings.Messaging.MessageQueueTicket]::CreateRemote($RemoteReqId, 'Matrix', 'target', 'PackageState:Example.Remote:0', 'PackageState:Example.Remote:0')
      $RemoteTask = [pscustomobject]@{
        Name = 'RemoteFail'; Config = @{ WinGetIdentifier = 'Example.Remote' }
        CurrentState = $Candidate; LastState = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
        Status = [Collections.Generic.List[string]]::new(); Logs = [Collections.Generic.List[string]]::new()
        MessageEnabled = $false; MessageSessionGeneration = 0L; LastQueuedSessionKey = $null; LastQueuedMessage = $null; LastQueuedTicket = $null
      }
      $script:ReturnRemoteOnce = $true
      Mock Send-QueuedMatrixMessage -ModuleName TaskEffects {
        param($Message, $QueueKey, $SessionKey, [switch]$AsMarkdown)
        if ($script:ReturnRemoteOnce) {
          $script:ReturnRemoteOnce = $false
          $MtSent.Add([pscustomobject]@{ Message = $Message; QueueKey = $QueueKey; SessionKey = $SessionKey; AsMarkdown = [bool]$AsMarkdown; Ticket = $RemoteTicket })
          return $RemoteTicket
        }
        $T = [pscustomobject]@{ State = 'Queued' }
        $MtSent.Add([pscustomobject]@{ Message = $Message; QueueKey = $QueueKey; SessionKey = $SessionKey; AsMarkdown = [bool]$AsMarkdown; Ticket = $T })
        return $T
      }
      Mock Test-DumplingsCoordinatorRpc -ModuleName TaskEffects { $true }
      Mock Invoke-DumplingsCoordinatorRpc -ModuleName TaskEffects {
        param($Method, $Params)
        if ($Method -ceq 'messaging.ticket-state' -and $Params['RequestId'] -ceq $RemoteReqId.ToString()) {
          return @{ Found = $true; State = 'Failed'; ErrorMessage = 'async delivery failure' }
        }
        throw "Unexpected RPC call: $Method"
      }

      Send-DumplingsTaskMessage -Context $RemoteTask -FollowLog
      $MtSent.Count | Should -Be 7
      $RemoteTicket.State | Should -Be 'Pending'
      # Second identical send refreshes the remote ticket via coordinator RPC, sees Failed, and re-enqueues!
      Send-DumplingsTaskMessage -Context $RemoteTask -FollowLog
      $MtSent.Count | Should -Be 8
      $RemoteTicket.State | Should -Be 'Failed'
    } finally {
      & $TaskEffectsMod { param($Cfg) $Script:DumplingsPluginConfiguration = $Cfg } $PrevConfig
    }
  }

  It 'returns early from Write-DumplingsTaskState without running verification when Dry or EnableWrite is false' -ForEach @(
    @{ EnableWrite = $true; Dry = $true }
    @{ EnableWrite = $false; Dry = $false }
  ) {
    $Global:DumplingsPreference = @{ EnableWrite = $EnableWrite; Dry = $Dry; EnableMessage = $false; EnableSubmit = $false }
    $VerifyCalls = 0
    Mock Invoke-PackageTaskInstallerVerification -ModuleName TaskEffects { $VerifyCalls++; throw 'Verifier must not run when state writes are disabled.' }
    $Task.Config = @{ WinGetIdentifier = 'Example.Effects'; InstallerVerification = @{ Mode = 'Required' } }
    $Task | Add-Member -NotePropertyName InstallerVerifications -NotePropertyValue ([ordered]@{ 'https://example.invalid/setup.exe' = @{ InstallerUrl = 'https://example.invalid/setup.exe' } }) -Force
    Write-DumplingsTaskState -Context $Task
    $VerifyCalls | Should -Be 0
    Should -Invoke Invoke-PackageTaskInstallerVerification -ModuleName TaskEffects -Times 0 -Exactly
  }

  It 'supports generic Dictionary[string, object] Config in Write-DumplingsTaskState and Submit-DumplingsTaskManifest' {
    $GenDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $GenDir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $GenDir 'Script.ps1') -Value ''

    $GenCfg = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $GenCfg['WinGetIdentifier'] = 'Example.GenericDict'

    $GenPubCfg = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $GenPubCfg['Mode'] = 'Commit'
    $GenPubCfg['Branch'] = 'master'
    $GenPub = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $GenPub['Id'] = 'generic-pub'
    $GenPub['ManifestPath'] = 'manifests'
    $GenPub['Config'] = $GenPubCfg

    $GenServices = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $GenServices['publish'] = @($GenPub)

    $GenTask = [pscustomobject]@{
      Name                      = 'Example.GenericDict'
      Path                      = $GenDir
      ScriptPath                = (Join-Path $GenDir 'Script.ps1')
      Config                    = $GenCfg
      Services                  = $GenServices
      CurrentState              = [ordered]@{ Version = '2.0'; Installer = @([ordered]@{ InstallerUrl = 'https://example.invalid/app.exe' }); Locale = @() }
      LastState                 = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
      Status                    = [Collections.Generic.List[string]]@('Updated')
      Logs                      = [Collections.Generic.List[string]]::new()
      InstallerFiles            = [ordered]@{}
      InstallerFileEvidence     = [ordered]@{}
      InstallerSignatureRecords = [ordered]@{}
      PublicationResults        = [Collections.Generic.List[object]]::new()
      SnapshotId                = 0L
      WrittenStatePath          = $null
      MessageEnabled            = $false
      MessageSessionGeneration  = 0L
    }

    $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false; EnableMessage = $false; EnableSubmit = $true }
    Mock Register-PackageTaskCachedInstallerSignature -ModuleName TaskEffects {}
    $SavedPub = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    $SubmittedIds = [Collections.Generic.List[string]]::new()
    try {
      Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers @{
        SelectPublications     = { param($Pubs, $Cfg) @($Pubs) }
        InvokePublication      = {
          param($Pub, $T, $Dry, $OutPath, $Skip, $Logger, $IsRec)
          $SubmittedIds.Add([string]$T.Config['WinGetIdentifier'])
          [ordered]@{ Status = 'Committed'; TargetId = [string]$Pub['Id'] }
        }
        SaveReceipt            = {}
        ResumePublicationPlan  = {}
        GetDestinationClaimKey = { param($K, $O, $R, $Id, $M, $P, $Mo, $B) "$P" }
      }

      { Write-DumplingsTaskState -Context $GenTask } | Should -Not -Throw
      $GenTask.SnapshotId | Should -Be 1
      [IO.File]::Exists((Join-Path $GenDir 'Log_1.yaml')) | Should -BeTrue

      { Submit-DumplingsTaskManifest -Context $GenTask } | Should -Not -Throw
      $SubmittedIds.Count | Should -Be 1
      $SubmittedIds[0] | Should -BeExactly 'Example.GenericDict'

      # Path-only disk-backed context (no ScriptPath) retains StateOwner on effect views; inline ScriptText sets StateOwner = $null.
      $PathOnlyView = InModuleScope TaskEffects -Parameters @{ Dir = $GenDir; Cfg = $GenCfg } {
        $Ctx = [ordered]@{
          Name                  = 'Example.PathOnly'
          Path                  = $Dir
          Config                = $Cfg
          TaskData              = $null
          CurrentState          = [ordered]@{ Version = '2.0'; Installer = @() }
          LastState             = [ordered]@{ Version = '1.0'; Installer = @() }
          InstallerFiles        = [ordered]@{}
          InstallerFileEvidence = [ordered]@{}
          Logs                  = [Collections.Generic.List[string]]::new()
        }
        Get-TaskEffectView -Context $Ctx -Arguments @{ LastState = [ordered]@{ Version = '1.0'; Installer = @() } }
      }
      $PathOnlyView.StateOwner | Should -Not -BeNullOrEmpty

      $InlineView = InModuleScope TaskEffects -Parameters @{ Dir = $GenDir; Cfg = $GenCfg } {
        $Ctx = [ordered]@{
          Name                  = 'Example.InlineOnly'
          Path                  = $Dir
          ScriptText            = 'param($Context)'
          Config                = $Cfg
          TaskData              = $null
          CurrentState          = [ordered]@{ Version = '2.0'; Installer = @() }
          LastState             = [ordered]@{ Version = '1.0'; Installer = @() }
          InstallerFiles        = [ordered]@{}
          InstallerFileEvidence = [ordered]@{}
          Logs                  = [Collections.Generic.List[string]]::new()
        }
        Get-TaskEffectView -Context $Ctx -Arguments @{ LastState = [ordered]@{ Version = '1.0'; Installer = @() } }
      }
      $InlineView.StateOwner | Should -BeNullOrEmpty
    } finally {
      if ($SavedPub) { Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers $SavedPub }
    }

    # Also exercise the REAL registered WinGet.Publication provider (no mocked InvokePublication) in dry mode.
    $PubPluginRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication'))
    $PubManifest = Import-PowerShellDataFile -LiteralPath (Join-Path $PubPluginRoot 'Plugin.psd1')
    foreach ($RelMod in @($PubManifest.Modules)) {
      $null = Import-Module (Join-Path $PubPluginRoot $RelMod) -Global -ErrorAction Stop
    }
    $RealRefRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $RealRefRoot -ItemType Directory -Force
    New-WinGetManifestModel -PackageIdentifier 'Example.GenericDict' -PackageVersion '1.0' -ManifestVersion '1.12.0' -InstallerDefaults @{} -Installers @(
      @{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = 'https://example.invalid/app-1.0.exe'; InstallerSha256 = ('A' * 64) }
    ) -DefaultLocalization @{ PackageLocale = 'en-US'; Publisher = 'Offline'; PackageName = 'GenericDict'; License = 'MIT'; ShortDescription = 'Offline test' } |
      ConvertTo-WinGetManifestYaml | Add-WinGetLocalManifests -PackageIdentifier 'Example.GenericDict' -PackageVersion '1.0' -RootPath (Join-Path $RealRefRoot 'manifests')
    $LocalRepoMod = Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Repository.Local/Libraries/WinGet/WinGetLocalManifestRepository.psm1') -Global -PassThru -ErrorAction Stop
    $RealReader = & $LocalRepoMod { param($c, $b) [WinGetLocalRepositoryReader]::new($c, $b) } @{ Path = $RealRefRoot; ManifestPath = 'manifests' } $RealRefRoot
    $RealDesc = @{ Kind = 'GitHub'; Owner = 'offline'; Repository = 'winget-pkgs'; RepositoryId = 1; ManifestPath = 'manifests' }
    $RealWriter = [pscustomobject]@{}
    $RealWriter | Add-Member ScriptMethod GetDescriptor { $RealDesc.Clone() }.GetNewClosure() -Force
    $RealWriter | Add-Member ScriptMethod GetIdentity { $RealDesc.Clone() }.GetNewClosure() -Force
    $RealWriter | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40; TreeSha = '2' * 40 } } -Force
    $RealWriter | Add-Member ScriptMethod ReadManifestsAt { param($id, $v, $r) $RealReader.ReadManifests($id, $v) }.GetNewClosure() -Force
    $RealWriter | Add-Member ScriptMethod ReadVersionFiles { param($id, $v, $r) @() } -Force
    $RealPub = [pscustomobject]@{ Id = 'real-offline-pub'; ManifestPath = 'manifests'; Reader = $RealReader; Writer = $RealWriter; PullRequest = $null; Config = [ordered]@{ Mode = 'Commit'; Branch = 'master' } }

    $RealGenCfg = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $RealGenCfg['WinGetIdentifier'] = 'Example.GenericDict'
    $RealGenCfg['WinGetInstallerAcquisitionPolicy'] = 'CachedOnly'
    $RealGenServices = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $RealGenServices['publish'] = @($RealPub)
    $RealGenTask = [pscustomobject]@{
      Name                      = 'Example.GenericDict'
      Path                      = $GenDir
      ScriptPath                = (Join-Path $GenDir 'Script.ps1')
      Config                    = $RealGenCfg
      Services                  = $RealGenServices
      CurrentState              = [ordered]@{ Version = '2.0'; ReleaseTime = '2026-12-16'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.invalid/app-2.0.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      LastState                 = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
      Status                    = [Collections.Generic.List[string]]@('Updated')
      Logs                      = [Collections.Generic.List[string]]::new()
      InstallerFiles            = [ordered]@{}
      InstallerFileEvidence     = [ordered]@{}
      InstallerSignatureRecords = [ordered]@{}
      PublicationResults        = [Collections.Generic.List[object]]::new()
      SnapshotId                = 1L
      WrittenStatePath          = $null
      MessageEnabled            = $false
      MessageSessionGeneration  = 0L
    }
    $Global:DumplingsOutput = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $Global:DumplingsPreference = @{ EnableWrite = $false; Dry = $true; EnableMessage = $false; EnableSubmit = $true; SkipInstallerAnalysis = $true }
    { Submit-DumplingsTaskManifest -Context $RealGenTask } | Should -Not -Throw
    $RealGenTask.PublicationResults.Count | Should -Be 1
    $RealGenTask.PublicationResults[0].Status | Should -BeExactly 'Planned'

    # Real non-dry Commit mode with warm generic Dictionary TaskData must return a single receipt (no leaked booleans from Dictionary.Remove).
    $RealWriter | Add-Member ScriptMethod EnsureBranch { param($b, $s) $b } -Force
    $RealWriter | Add-Member ScriptMethod FastForward { param($b, $s) } -Force
    $RealWriter | Add-Member ScriptMethod Commit { param($r, $s, $c) '3' * 40 } -Force
    $CommitDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $CommitDir -ItemType Directory -Force
    $WarmCommitData = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $CommitTask = [pscustomobject]@{
      Name                      = 'Example.GenericCommit'
      Path                      = $CommitDir
      ScriptPath                = (Join-Path $CommitDir 'Script.ps1')
      Config                    = $RealGenCfg
      Services                  = $RealGenServices
      TaskData                  = $WarmCommitData
      CurrentState              = [ordered]@{ Version = '2.0'; ReleaseTime = '2026-12-16'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.invalid/app-2.0.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      LastState                 = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
      Status                    = [Collections.Generic.List[string]]@('Updated')
      Logs                      = [Collections.Generic.List[string]]::new()
      InstallerFiles            = [ordered]@{}
      InstallerFileEvidence     = [ordered]@{}
      InstallerSignatureRecords = [ordered]@{}
      PublicationResults        = [Collections.Generic.List[object]]::new()
      SnapshotId                = 1L
      WrittenStatePath          = $null
      MessageEnabled            = $false
      MessageSessionGeneration  = 0L
    }
    $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false; EnableMessage = $false; EnableSubmit = $true; SkipInstallerAnalysis = $true }
    $CommitOut = @(Submit-DumplingsTaskManifest -Context $CommitTask)
    $CommitOut.Count | Should -Be 0
    $CommitTask.PublicationResults.Count | Should -Be 1
    $CommitTask.PublicationResults[0] -is [Collections.IDictionary] | Should -BeTrue
    $CommitTask.PublicationResults[0].Status | Should -BeExactly 'Committed'
    ([Collections.IDictionary]$WarmCommitData).Contains('PendingPublicationPlans') | Should -BeFalse
    ([Collections.IDictionary]$WarmCommitData).Contains('Publications') | Should -BeTrue

    # Explicitly detached context (StateOwner = $null) must remain detached even when -SubmissionOptions is supplied.
    $DetachedDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DetachedDir -ItemType Directory -Force
    $DetachedData = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $DetachedCfg = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $DetachedCfg['WinGetIdentifier'] = 'Example.GenericDict'
    $DetachedCfg['WinGetInstallerAcquisitionPolicy'] = 'CachedOnly'
    $DetachedTask = [pscustomobject]@{
      Name                      = 'Example.DetachedOverride'
      Path                      = $DetachedDir
      ScriptPath                = (Join-Path $DetachedDir 'Script.ps1')
      StateOwner                = $null
      Config                    = $DetachedCfg
      Services                  = $RealGenServices
      TaskData                  = $DetachedData
      CurrentState              = [ordered]@{ Version = '2.0'; ReleaseTime = '2026-12-16'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.invalid/app-2.0.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      LastState                 = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
      Status                    = [Collections.Generic.List[string]]@('Updated')
      Logs                      = [Collections.Generic.List[string]]::new()
      InstallerFiles            = [ordered]@{}
      InstallerFileEvidence     = [ordered]@{}
      InstallerSignatureRecords = [ordered]@{}
      PublicationResults        = [Collections.Generic.List[object]]::new()
      SnapshotId                = 1L
      WrittenStatePath          = $null
      MessageEnabled            = $false
      MessageSessionGeneration  = 0L
    }
    $Global:DumplingsStorage = @{ __DumplingsWinGetDestinationClaims = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new() }
    { Submit-DumplingsTaskManifest -Context $DetachedTask -SubmissionOptions @{ IgnorePRCheck = $true } } | Should -Not -Throw
    [IO.File]::Exists((Join-Path $DetachedDir 'Data.yaml')) | Should -BeFalse
    $DetachedData.Count | Should -Be 0
  }

  It 'validates WinGetInstallerAcquisitionPolicy in SubmissionOptions and proves Full default, Mozilla CachedOnly EXE, and uncached MSIX in one cold-cache run' {
    $PubPluginRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication'))
    $PubManifest = Import-PowerShellDataFile -LiteralPath (Join-Path $PubPluginRoot 'Plugin.psd1')
    foreach ($RelMod in @($PubManifest.Modules)) {
      $null = Import-Module (Join-Path $PubPluginRoot $RelMod) -Global -ErrorAction Stop
    }

    $RefRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $RefRoot -ItemType Directory -Force
    $Refs = @(
      @{ Id = 'Contoso.Hashless'; Type = 'nullsoft'; Url = 'https://example.invalid/hashless-1.0.exe' },
      @{ Id = 'Mozilla.Firefox.zh-CN'; Type = 'nullsoft'; Url = 'https://example.invalid/firefox-1.0-zh-CN.exe' },
      @{ Id = 'Mozilla.Firefox.MSIX'; Type = 'msix'; Url = 'https://example.invalid/firefox-1.0-multi.msix' }
    )
    foreach ($Ref in $Refs) {
      New-WinGetManifestModel -PackageIdentifier $Ref.Id -PackageVersion '1.0' -ManifestVersion '1.12.0' -InstallerDefaults @{} -Installers @(
        @{ Architecture = 'x64'; InstallerType = $Ref.Type; InstallerUrl = $Ref.Url; InstallerSha256 = ('A' * 64) }
      ) -DefaultLocalization @{ PackageLocale = 'en-US'; Publisher = 'Offline'; PackageName = $Ref.Id; License = 'MIT'; ShortDescription = 'Stage 7.6 test' } |
        ConvertTo-WinGetManifestYaml | Add-WinGetLocalManifests -PackageIdentifier $Ref.Id -PackageVersion '1.0' -RootPath (Join-Path $RefRoot 'manifests')
    }
    $LocalRepoMod = Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Repository.Local/Libraries/WinGet/WinGetLocalManifestRepository.psm1') -Global -PassThru -ErrorAction Stop
    $Reader = & $LocalRepoMod { param($c, $b) [WinGetLocalRepositoryReader]::new($c, $b) } @{ Path = $RefRoot; ManifestPath = 'manifests' } $RefRoot
    $Desc = @{ Kind = 'GitHub'; Owner = 'offline'; Repository = 'winget-pkgs'; RepositoryId = 76; ManifestPath = 'manifests' }
    $Writer = [pscustomobject]@{}
    $Writer | Add-Member ScriptMethod GetDescriptor { $Desc.Clone() }.GetNewClosure() -Force
    $Writer | Add-Member ScriptMethod GetIdentity { $Desc.Clone() }.GetNewClosure() -Force
    $Writer | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40; TreeSha = '2' * 40 } } -Force
    $Writer | Add-Member ScriptMethod ReadManifestsAt { param($id, $v, $r) $Reader.ReadManifests($id, $v) }.GetNewClosure() -Force
    $Writer | Add-Member ScriptMethod ReadVersionFiles { param($id, $v, $r) @() } -Force
    $Pub = [pscustomobject]@{ Id = 'stage76-pub'; ManifestPath = 'manifests'; Reader = $Reader; Writer = $Writer; PullRequest = $null; Config = [ordered]@{ Mode = 'Commit'; Branch = 'master' } }

    $DownloadedUrls = [Collections.Generic.List[string]]::new()
    $FakeDownloader = {
      param($Uri, $DestinationPath)
      $DownloadedUrls.Add([string]$Uri)
      [IO.File]::WriteAllText($DestinationPath, "payload:$Uri")
      [pscustomobject]@{ DestinationPath = $DestinationPath; HttpStatusCode = 200; IsComplete = $true }
    }.GetNewClosure()

    $TaskDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $TaskDir -ItemType Directory -Force
    $SvcMap = @{
      publish          = @($Pub)
      'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $FakeDownloader }
    }
    $BaseTask = [pscustomobject]@{
      Name                      = 'Stage76.ColdCache'
      Path                      = $TaskDir
      ScriptPath                = (Join-Path $TaskDir 'Script.ps1')
      Config                    = [ordered]@{ WinGetIdentifier = 'Contoso.Hashless' }
      Services                  = $SvcMap
      TaskData                  = $null
      CurrentState              = [ordered]@{ Version = '2.0'; ReleaseTime = '2026-12-17'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.invalid/hashless-2.0.exe' }); Locale = @() }
      LastState                 = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
      Status                    = [Collections.Generic.List[string]]@('Updated')
      Logs                      = [Collections.Generic.List[string]]::new()
      InstallerFiles            = [ordered]@{}
      InstallerFileEvidence     = [ordered]@{}
      InstallerSignatureRecords = [ordered]@{}
      PublicationResults        = [Collections.Generic.List[object]]::new()
      SnapshotId                = 1L
      WrittenStatePath          = $null
      MessageEnabled            = $false
      MessageSessionGeneration  = 0L
    }

    $Global:DumplingsOutput = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $Global:DumplingsPreference = @{ EnableWrite = $false; Dry = $true; EnableMessage = $false; EnableSubmit = $true; SkipInstallerAnalysis = $true }

    # Reject Legacy, empty, and non-string values in SubmissionOptions.
    { Submit-DumplingsTaskManifest -Context $BaseTask -SubmissionOptions @{ WinGetInstallerAcquisitionPolicy = 'Legacy' } } | Should -Throw '*Full, CachedOnly*'
    { Submit-DumplingsTaskManifest -Context $BaseTask -SubmissionOptions @{ WinGetInstallerAcquisitionPolicy = '' } } | Should -Throw '*must be Full or CachedOnly*'
    { Submit-DumplingsTaskManifest -Context $BaseTask -SubmissionOptions @{ WinGetInstallerAcquisitionPolicy = $null } } | Should -Throw '*must be Full or CachedOnly*'

    # 1. Ordinary cold-cache, hashless submission with policy omitted -> acquires bytes via Full default.
    { Submit-DumplingsTaskManifest -Context $BaseTask } | Should -Not -Throw
    @($DownloadedUrls) | Should -Be @('https://example.invalid/hashless-2.0.exe')
    $BaseTask.PublicationResults[-1].Status | Should -BeExactly 'Planned'

    # 2. Vendor-hashed Mozilla EXE locale with explicit CachedOnly -> 0 downloads in the same cold-cache run.
    $MozExeState = [ordered]@{
      Version     = '150.0'
      ReleaseTime = '2026-12-17'
      Installer   = @([ordered]@{ Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = 'https://example.invalid/firefox-150.0-zh-CN.exe'; InstallerSha256 = ('C' * 64) })
      Locale      = @()
    }
    { Submit-DumplingsTaskManifest -Context $BaseTask -CurrentState $MozExeState -SubmissionOptions @{ WinGetIdentifier = 'Mozilla.Firefox.zh-CN'; WinGetInstallerAcquisitionPolicy = 'cachedonly' } } | Should -Not -Throw
    @($DownloadedUrls) | Should -Be @('https://example.invalid/hashless-2.0.exe')
    $BaseTask.PublicationResults[-1].Status | Should -BeExactly 'Planned'

    # 3. Uncached Mozilla MSIX (policy omitted -> Full default) in the same cold-cache run -> acquires MSIX bytes.
    $MozMsixState = [ordered]@{
      Version     = '150.0'
      ReleaseTime = '2026-12-17'
      Installer   = @([ordered]@{ Architecture = 'x64'; InstallerType = 'msix'; InstallerUrl = 'https://example.invalid/firefox-150.0-multi.msix' })
      Locale      = @()
    }
    { Submit-DumplingsTaskManifest -Context $BaseTask -CurrentState $MozMsixState -SubmissionOptions @{ WinGetIdentifier = 'Mozilla.Firefox.MSIX' } } | Should -Not -Throw
    @($DownloadedUrls) | Should -Be @('https://example.invalid/hashless-2.0.exe', 'https://example.invalid/firefox-150.0-multi.msix')
    $BaseTask.PublicationResults[-1].Status | Should -BeExactly 'Planned'

    # Reject YAML-array config value like @('CachedOnly') uniformly across Resolve-InstallerAcquisitionPolicy and New-WinGetPublicationManifest.
    $ArrTask = [pscustomobject]@{
      Name   = 'Contoso.ArrayPolicy'
      Config = [ordered]@{ WinGetIdentifier = 'Contoso.Hashless'; WinGetInstallerAcquisitionPolicy = @('CachedOnly') }
      CurrentState = [ordered]@{ Version = '2.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.invalid/hashless-2.0.exe'; InstallerSha256 = ('C' * 64) }); Locale = @() }
    }
    $RefModel = $Reader.ReadManifests('Contoso.Hashless', '1.0').Documents | ConvertFrom-WinGetManifestYaml
    { New-WinGetPublicationManifest -Task $ArrTask -Manifest $RefModel -SkipInstallerAnalysis } | Should -Throw '*Full, CachedOnly*'
  }

  It 'applies SubmissionOptions WinGetInstallerAcquisitionPolicy before verification/write/message in Complete-DumplingsTaskUpdate and supports generic Dictionary config' {
    $BinPath = Join-Path $TestDrive 'complete-verified.exe'
    [IO.File]::WriteAllText($BinPath, 'complete-verified-payload')
    $BinSha = (Get-FileHash -LiteralPath $BinPath -Algorithm SHA256).Hash
    $InstUrl = 'https://example.invalid/protected-2.0.exe'

    $VerDownloads = [Collections.Generic.List[string]]::new()
    $VerDownloader = {
      param($Uri, $DestinationPath)
      $VerDownloads.Add([string]$Uri)
      [IO.File]::Copy($BinPath, $DestinationPath, $true)
      [pscustomobject]@{ DestinationPath = $DestinationPath; HttpStatusCode = 200; IsComplete = $true }
    }.GetNewClosure()

    $Counters = @{ Write = 0; Msg = 0; Sub = 0 }
    Mock Show-DumplingsTaskState -ModuleName TaskUpdate {}
    Mock Write-DumplingsTaskState -ModuleName TaskUpdate { $Counters.Write++ }
    Mock Send-DumplingsTaskMessage -ModuleName TaskUpdate { $Counters.Msg++ }
    Mock Submit-DumplingsTaskManifest -ModuleName TaskUpdate { $Counters.Sub++ }

    function New-ProtectedCompletionPair {
      param ([string]$BasePolicy)
      $Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir -ItemType Directory -Force
      $Cfg = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $Cfg['WinGetIdentifier'] = 'Contoso.Protected'
      $Cfg['WinGetInstallerAcquisitionPolicy'] = $BasePolicy
      $Cfg['InstallerVerification'] = [ordered]@{ Required = $true }
      $Ctx = [pscustomobject]@{
        Name                      = 'Contoso.Protected'
        Path                      = $Dir
        ScriptPath                = (Join-Path $Dir 'Script.ps1')
        Config                    = $Cfg
        Services                  = @{ 'WinGet.Download' = @{ 'Invoke-WinGetInstallerDownload' = $VerDownloader } }
        TaskData                  = $null
        CurrentState              = [ordered]@{ Version = '2.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $InstUrl; InstallerSha256 = $BinSha }); Locale = @() }
        LastState                 = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
        Status                    = [Collections.Generic.List[string]]::new()
        Logs                      = [Collections.Generic.List[string]]::new()
        InstallerFiles            = [ordered]@{}
        InstallerFileEvidence     = [ordered]@{}
        InstallerSignatureRecords = [ordered]@{}
        InstallerSignatureFiles   = [ordered]@{}
        InstallerSignatureSources = [ordered]@{}
        InstallerVerifications    = [ordered]@{
          $InstUrl = [ordered]@{
            ExpectedHash = $BinSha
          }
        }
        WrittenStatePath          = $null
        MessageEnabled            = $false
        MessageSessionGeneration  = 0L
      }
      $Upd = [pscustomobject]@{
        Completed             = $false
        Accepted              = $true
        NeedsMetadata         = $true
        ShouldWrite           = $true
        ShouldMessage         = $true
        ShouldSubmit          = $true
        StatusFlags           = @('Updated')
        CheckedVersion        = '2.0'
        CheckedUrls           = @($InstUrl)
        CheckedTracking       = $null
        CandidateState        = Copy-Object $Ctx.CurrentState
        LastState             = Copy-Object $Ctx.LastState
        LogEntries            = @()
        LogOffset             = 0
        TrackingOwner         = $null
        Files                 = [ordered]@{}
        FileEvidence          = [ordered]@{}
        ResolvedVerifications = [ordered]@{}
      }
      $Ctx | Add-Member -NotePropertyName PendingTaskUpdate -NotePropertyValue $Upd -Force
      return @{ Context = $Ctx; Update = $Upd }
    }

    # 1. Invalid SubmissionOptions (including shadowed Count/Keys entries) throws BEFORE verification, write, message, or submit.
    $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false; EnableMessage = $true; EnableSubmit = $true }
    $P0 = New-ProtectedCompletionPair -BasePolicy 'Full'
    { Complete-DumplingsTaskUpdate -Context $P0.Context -Update $P0.Update -SubmissionOptions @{ WinGetInstallerAcquisitionPolicy = 'Legacy' } } | Should -Throw '*Full, CachedOnly*'
    $PShadowCount = New-ProtectedCompletionPair -BasePolicy 'Full'
    { Complete-DumplingsTaskUpdate -Context $PShadowCount.Context -Update $PShadowCount.Update -SubmissionOptions @{ Count = 0; WinGetInstallerAcquisitionPolicy = 'CachedOnly' } } | Should -Throw "*Unsupported submission override 'Count'*"
    $PShadowKeys = New-ProtectedCompletionPair -BasePolicy 'Full'
    { Complete-DumplingsTaskUpdate -Context $PShadowKeys.Context -Update $PShadowKeys.Update -SubmissionOptions @{ Keys = 'WinGetIdentifier'; WinGetIdentifier = 'Example.App'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' } } | Should -Throw "*Unsupported submission override 'Keys'*"
    $PShadowKeysLegacy = New-ProtectedCompletionPair -BasePolicy 'Full'
    { Complete-DumplingsTaskUpdate -Context $PShadowKeysLegacy.Context -Update $PShadowKeysLegacy.Update -SubmissionOptions @{ Keys = 'WinGetIdentifier'; WinGetIdentifier = 'Example.App'; WinGetInstallerAcquisitionPolicy = 'Legacy' } } | Should -Throw '*Unsupported*'
    $VerDownloads.Count | Should -Be 0
    $Counters.Write | Should -Be 0
    $Counters.Msg | Should -Be 0
    $Counters.Sub | Should -Be 0

    # 2. Base Full + SubmissionOptions CachedOnly -> protected cache miss rejects WITHOUT downloading, writing, messaging, or submitting!
    $P1 = New-ProtectedCompletionPair -BasePolicy 'Full'
    { Complete-DumplingsTaskUpdate -Context $P1.Context -Update $P1.Update -SubmissionOptions @{ WinGetInstallerAcquisitionPolicy = 'CachedOnly' } } | Should -Throw "*AcquisitionPolicy 'CachedOnly'*"
    $VerDownloads.Count | Should -Be 0
    $Counters.Write | Should -Be 0
    $Counters.Msg | Should -Be 0
    $Counters.Sub | Should -Be 0

    # 3. With EnableSubmit = $false, SubmissionOptions Full must NOT authorize a download over base CachedOnly.
    $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false; EnableMessage = $true; EnableSubmit = $false }
    $PDis = New-ProtectedCompletionPair -BasePolicy 'CachedOnly'
    { Complete-DumplingsTaskUpdate -Context $PDis.Context -Update $PDis.Update -SubmissionOptions @{ WinGetInstallerAcquisitionPolicy = 'Full' } } | Should -Throw "*AcquisitionPolicy 'CachedOnly'*"
    $VerDownloads.Count | Should -Be 0
    $Counters.Write | Should -Be 0
    $Counters.Msg | Should -Be 0
    $Counters.Sub | Should -Be 0

    # 4. Base CachedOnly + SubmissionOptions Full (with EnableSubmit = $true) -> protected cache miss acquires bytes, verifies, writes, messages, and submits!
    $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false; EnableMessage = $true; EnableSubmit = $true }
    $P2 = New-ProtectedCompletionPair -BasePolicy 'CachedOnly'
    { Complete-DumplingsTaskUpdate -Context $P2.Context -Update $P2.Update -SubmissionOptions @{ WinGetInstallerAcquisitionPolicy = 'Full' } } | Should -Not -Throw
    $VerDownloads.Count | Should -Be 1
    $Counters.Write | Should -Be 1
    $Counters.Msg | Should -Be 1
    $Counters.Sub | Should -Be 1

    # 5. Malformed array policy values (@('CachedOnly') and @()) in generic Dictionary Config must be rejected uniformly
    #    across Complete-DumplingsTaskUpdate, Write-DumplingsTaskState, Write-DumplingsTaskSnapshot, and Get-DumplingsInstallerUpdate.
    foreach ($BadPolicy in @(@('CachedOnly'), @())) {
      $PArr = New-ProtectedCompletionPair -BasePolicy 'Full'
      $PArr.Context.Config['WinGetInstallerAcquisitionPolicy'] = $BadPolicy
      $ArrOwner = New-DumplingsTaskArtifactOwner
      $PArr.Context.InstallerFiles = $ArrOwner.InstallerFiles
      $PArr.Context | Add-Member -NotePropertyName ArtifactOwner -NotePropertyValue $ArrOwner -Force
      try {
        { Complete-DumplingsTaskUpdate -Context $PArr.Context -Update $PArr.Update } | Should -Throw '*Full, CachedOnly*'
        { Write-DumplingsTaskState -Context $PArr.Context } | Should -Throw '*Full, CachedOnly*'
        { Write-DumplingsTaskSnapshot -Context $PArr.Context -CurrentState $PArr.Context.CurrentState } | Should -Throw '*Full, CachedOnly*'
        { Get-DumplingsTaskUpdate -Context $PArr.Context -InstallerTracking @{ Validator = 'ETag'; ReadVersion = { param($p, $i) '2.0' } } } | Should -Throw '*Full, CachedOnly*'
      } finally {
        $ArrOwner.Dispose()
      }
    }
  }

  It 'validates WinGetPruneUnmatchedInstallers in SubmissionOptions and replays it through Resume-DumplingsTaskSubmission' {
    $BaseCtx = [pscustomobject]@{
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.PruneOpt' }
    }
    { Get-TaskEffectConfigView -Context $BaseCtx -SubmissionOptions @{ WinGetPruneUnmatchedInstallers = 'true' } } | Should -Throw '*WinGetPruneUnmatchedInstallers must be a boolean*'
    { Get-TaskEffectConfigView -Context $BaseCtx -SubmissionOptions @{ WinGetPruneUnmatchedInstallers = 1 } } | Should -Throw '*WinGetPruneUnmatchedInstallers must be a boolean*'
    $Effective = Get-TaskEffectConfigView -Context $BaseCtx -SubmissionOptions @{ WinGetPruneUnmatchedInstallers = $true }
    $Effective['WinGetPruneUnmatchedInstallers'] | Should -BeTrue

    $Dir = Join-Path $TestDrive ("prune-replay-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    $Pub = [pscustomobject]@{
      Id     = 'pub-prune'
      Config = @{ Mode = 'PullRequest'; BaseRef = 'master' }
      Writer = [pscustomobject]@{}
      PullRequest = [pscustomobject]@{}
    }
    $Pub.Writer | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 2001; Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $Pub.PullRequest | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 1001; Owner = 'upstream'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $Binding = [ordered]@{
      TargetId = 'pub-prune'; Mode = 'PullRequest'; BaseRef = 'master'
      Writer = [ordered]@{ Kind = 'GitHub'; RepositoryId = 2001; Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
      Destination = [ordered]@{ Kind = 'GitHub'; RepositoryId = 1001; Owner = 'upstream'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
    }
    $PrevProvider = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    $Capture = @{ PruneReplay = $null }
    try {
      Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers @{
        GetIceBinding      = { param($Publication) $Binding }.GetNewClosure()
        SelectPublications = { param($Pubs, $Cfg) @($Pubs) }
        InvokePublication  = {
          param($Publication, $Task, [bool]$Dry, [string]$OutputPath, [bool]$SkipAnalysis, $Logger, [bool]$IsRecovery)
          $Capture.PruneReplay = $Task.Config['WinGetPruneUnmatchedInstallers']
          [ordered]@{ TargetId = $Publication.Id; Status = 'Submitted'; PackageIdentifier = 'Contoso.PruneOpt'; PackageVersion = '2.0.0' }
        }.GetNewClosure()
        SaveReceipt        = { param($Task, $Receipt) }
      }
      $ReplayCtx = [pscustomobject]@{
        Name        = 'Contoso.PruneOpt'
        Path        = $Dir
        SnapshotId  = 2L
        TaskData    = [ordered]@{}
        Config      = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.PruneOpt'; StateFormat = 2 }
        Services    = @{ publish = @($Pub) }
        Logs        = [Collections.Generic.List[string]]::new()
        Status      = [Collections.Generic.List[string]]::new()
        PublicationResults = [Collections.Generic.List[object]]::new()
        InstallerFiles = [ordered]@{}
        LastState   = [ordered]@{
          Version = '2.0.0'
          Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.0.0.exe' })
          Locale = @()
          FullSubmissionIntent = [ordered]@{
            ReferenceIdentifier = 'Contoso.PruneOpt'
            PackageIdentifier   = 'Contoso.PruneOpt'
            PackageVersion      = '2.0.0'
            PublicationBindings = @($Binding)
            SubmissionOptions   = [ordered]@{ WinGetPruneUnmatchedInstallers = $true }
          }
        }
        CurrentState = [ordered]@{
          Version = '2.0.0'
          Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.0.0.exe' })
          Locale = @()
        }
      }
      $Global:DumplingsPreference = @{ EnableWrite = $true; Dry = $false; EnableMessage = $false; EnableSubmit = $true; SkipInstallerAnalysis = $true }
      $Handled = Resume-DumplingsTaskSubmission -Context $ReplayCtx -SourceVersion '2.0.0' -InstallerUrl 'https://example.test/app-2.0.0.exe'
      $Handled | Should -BeTrue
      $Capture.PruneReplay | Should -BeTrue
    } finally {
      if ($PrevProvider) { Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers $PrevProvider }
    }
  }

  It 'routes follow-log submission notifications through NotificationOwner for -SubmissionOptions across Telegram and Matrix without splitting sessions' {
    $Global:DumplingsPreference = @{ EnableWrite = $false; EnableSubmit = $true; EnableMessage = $true; Dry = $false }
    $Global:DumplingsOutput = Join-Path $Directory.FullName 'output'
    $TaskEffectsMod = Get-Module -Name TaskEffects
    $PrevConfig = & $TaskEffectsMod { $Script:DumplingsPluginConfiguration }
    $TestConfig = @{}
    foreach ($K in $PrevConfig.Keys) { $TestConfig[$K] = $PrevConfig[$K] }
    $TestConfig['Transports'] = @('Telegram', 'Matrix')

    $TgSent = [Collections.Generic.List[object]]::new()
    $MtSent = [Collections.Generic.List[object]]::new()
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects {
      param($Message, $QueueKey, $SessionKey, [switch]$AsMarkdown)
      $Ticket = [pscustomobject]@{ State = 'Queued' }
      $TgSent.Add([pscustomobject]@{ Message = $Message; QueueKey = $QueueKey; SessionKey = $SessionKey; Ticket = $Ticket })
      return $Ticket
    }
    Mock Send-QueuedMatrixMessage -ModuleName TaskEffects {
      param($Message, $QueueKey, $SessionKey, [switch]$AsMarkdown)
      $Ticket = [pscustomobject]@{ State = 'Queued' }
      $MtSent.Add([pscustomobject]@{ Message = $Message; QueueKey = $QueueKey; SessionKey = $SessionKey; Ticket = $Ticket })
      return $Ticket
    }
    Mock ConvertTo-PackageTaskMessage -ModuleName TaskEffects {
      param($Task, [switch]$Markdown)
      "ID=$($Task.Config['WinGetIdentifier'])|LOGS=$($Task.Logs -join '; ')"
    }

    Mock Get-DumplingsTaskDeliveryProvider -ModuleName TaskEffects {
      @{
        InvokePublication = {
          param($Publication, $ViewTask, [bool]$Dry, [string]$OutputPath, [bool]$SkipAnalysis, $Logger)
          & $Logger 'Analysis warning from publication logger' 'Warning'
          $SigMod = Get-Module -Name InstallerSignature
          $SigLogger = & $SigMod { param($T) Get-InstallerSignatureLogger -Task $T } $ViewTask
          & $SigLogger 'Signature warning via host adapter view' 'Warning'
          $PkgId = [string]($ViewTask.Config['WinGetNewPackageIdentifier'] ?? $ViewTask.Config['WinGetIdentifier'])
          [ordered]@{
            Status            = 'Submitted'
            TargetId          = $Publication.Id
            PackageIdentifier = $PkgId
            PackageVersion    = [string]$ViewTask.CurrentState.Version
            PullRequestTitle  = "Update: $PkgId version $($ViewTask.CurrentState.Version)"
            PullRequestUrl    = 'https://github.com/microsoft/winget-pkgs/pull/514177'
          }
        }
        SaveReceipt = { param($ViewTask, $Receipt) }
      }
    }

    & $TaskEffectsMod { param($Cfg) $Script:DumplingsPluginConfiguration = $Cfg } $TestConfig
    try {
      # 1. Start follow-log notification (same lifecycle as Complete-DumplingsTaskUpdate on Changed)
      $Task.Logs.Add('Installer URLs changed')
      Send-DumplingsTaskMessage -Context $Task -FollowLog
      $TgSent.Count | Should -Be 1
      $MtSent.Count | Should -Be 1
      $InitTgKey = $TgSent[0].SessionKey
      $InitTgQueue = $TgSent[0].QueueKey
      $InitMtKey = $MtSent[0].SessionKey
      $InitMtQueue = $MtSent[0].QueueKey
      $InitTgKey | Should -BeExactly 'PackageState:Example.Effects:0'
      $InitMtKey | Should -BeExactly 'PackageState:Example.Effects:0'

      # 2. Submit with non-empty -SubmissionOptions (IgnorePRCheck): logger warning, adapter warning, and receipt all refresh in place
      Submit-DumplingsTaskManifest -Context $Task -SubmissionOptions @{ IgnorePRCheck = $true }
      $Task.Config.ContainsKey('IgnorePRCheck') | Should -BeFalse
      $TgSent.Count | Should -Be 4
      $MtSent.Count | Should -Be 4
      $TgSent[1].Message | Should -Match 'Analysis warning from publication logger'
      $TgSent[2].Message | Should -Match 'Signature warning via host adapter view'
      $TgSent[3].Message | Should -Match 'Pull request submitted: "Update: Example\.Effects version 1\.1" - https://github\.com/microsoft/winget-pkgs/pull/514177'
      $MtSent[3].Message | Should -Match 'Pull request submitted: "Update: Example\.Effects version 1\.1" - https://github\.com/microsoft/winget-pkgs/pull/514177'
      foreach ($Item in $TgSent) {
        $Item.SessionKey | Should -BeExactly $InitTgKey
        $Item.QueueKey | Should -BeExactly $InitTgQueue
      }
      foreach ($Item in $MtSent) {
        $Item.SessionKey | Should -BeExactly $InitMtKey
        $Item.QueueKey | Should -BeExactly $InitMtQueue
      }

      # 3. Overridden WinGetIdentifier / WinGetNewPackageIdentifier keeps original SessionKey and QueueKey across both transports
      Submit-DumplingsTaskManifest -Context $Task -SubmissionOptions @{ WinGetIdentifier = 'Other.Pkg'; WinGetNewPackageIdentifier = 'Other.Pkg.V2' }
      $Task.Config['WinGetIdentifier'] | Should -BeExactly 'Example.Effects'
      $Task.Config.ContainsKey('WinGetNewPackageIdentifier') | Should -BeFalse
      $TgSent.Count | Should -Be 7
      $MtSent.Count | Should -Be 7
      $TgSent[6].Message | Should -Match 'ID=Example\.Effects'
      $TgSent[6].Message | Should -Match 'Update: Other\.Pkg\.V2 version 1\.1'
      $MtSent[6].Message | Should -Match 'Update: Other\.Pkg\.V2 version 1\.1'
      $TgSent[6].SessionKey | Should -BeExactly $InitTgKey
      $TgSent[6].QueueKey | Should -BeExactly $InitTgQueue
      $MtSent[6].SessionKey | Should -BeExactly $InitMtKey
      $MtSent[6].QueueKey | Should -BeExactly $InitMtQueue

      # 4. Failure path with -SubmissionOptions queues failure warning under the same SessionKey and still throws AggregateException
      Mock Get-DumplingsTaskDeliveryProvider -ModuleName TaskEffects {
        @{
          InvokePublication = { param($Publication, $ViewTask, [bool]$Dry, [string]$OutputPath, [bool]$SkipAnalysis, $Logger) throw 'Simulated publication failure' }
          SaveReceipt       = { param($ViewTask, $Receipt) }
        }
      }
      { Submit-DumplingsTaskManifest -Context $Task -SubmissionOptions @{ IgnorePRCheck = $true } } | Should -Throw -ExpectedMessage '*One or more manifest publications failed*' -ExceptionType ([AggregateException])
      $TgSent.Count | Should -Be 8
      $MtSent.Count | Should -Be 8
      $TgSent[7].Message | Should -Match 'Publication failed: Simulated publication failure'
      $MtSent[7].Message | Should -Match 'Publication failed: Simulated publication failure'
      $TgSent[7].SessionKey | Should -BeExactly $InitTgKey
      $MtSent[7].SessionKey | Should -BeExactly $InitMtKey
    } finally {
      & $TaskEffectsMod { param($Cfg) $Script:DumplingsPluginConfiguration = $Cfg } $PrevConfig
    }
  }

  It 'keeps detached snapshot overrides (and nested views) silent even with MessageEnabled and -SubmissionOptions, and respects MessageEnabled = false' {
    $Global:DumplingsPreference = @{ EnableSubmit = $true; EnableMessage = $true; Dry = $true }
    $Global:DumplingsOutput = Join-Path $Directory.FullName 'output'
    $TaskEffectsMod = Get-Module -Name TaskEffects
    $Task.MessageEnabled = $true
    $CapturedView = $null

    Mock Get-DumplingsTaskDeliveryProvider -ModuleName TaskEffects {
      @{
        InvokePublication = {
          param($Publication, $ViewTask, [bool]$Dry, [string]$OutputPath, [bool]$SkipAnalysis, $Logger)
          $Script:CapturedView = $ViewTask
          & $Logger 'Detached warning' 'Warning'
          [ordered]@{ Status = 'Planned'; TargetId = $Publication.Id; PackageIdentifier = 'Example.Effects'; PackageVersion = [string]$ViewTask.CurrentState.Version }
        }
        SaveReceipt = { param($ViewTask, $Receipt) }
      }
    }
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { throw 'unexpected message' }

    # 1. Mixed detached snapshot + -SubmissionOptions on followed parent stays strictly silent
    Submit-DumplingsTaskManifest -Context $Task -CurrentState $Candidate -InstallerFiles $Files -LastState $null -SubmissionOptions @{ IgnorePRCheck = $true }
    $Script:CapturedView.NotificationOwner | Should -BeNullOrEmpty
    $Task.Logs | Should -Contain 'Planned (dry run)'
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly

    # 2. A nested submission-options view built from a detached view stays strictly silent
    $NestedView = & $TaskEffectsMod { param($Ctx) Get-TaskEffectView $Ctx @{ SubmissionOptions = @{ IgnorePRCheck = $true } } } $Script:CapturedView
    $NestedView.NotificationOwner | Should -BeNullOrEmpty
    Write-DumplingsTaskLog -Context $NestedView -Message 'Nested detached log' -Level Info
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly

    # 3. Non-followed parent (MessageEnabled = $false) with -SubmissionOptions stays silent
    $Task.MessageEnabled = $false
    Submit-DumplingsTaskManifest -Context $Task -SubmissionOptions @{ IgnorePRCheck = $true }
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
  }

  It 'invalidates cached task notification secrets on nested, case-only, and env-var mutations' {
    $HadPrevSecret = $null -ne (Get-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore)
    $PrevSecretValue = if ($HadPrevSecret) { $Global:DumplingsSecret } else { $null }
    $PrevGhToken = $env:GITHUB_TOKEN
    try {
      $Inner = @{ ApiKey = 'TaskKeyAlpha+1' }
      $Global:DumplingsSecret = @{ Nested = $Inner; ShortApiKey = 'x7q' }
      $env:GITHUB_TOKEN = 'EnvTokAlpha999'

      $R1 = InModuleScope TaskEffects { Protect-DumplingsNotificationText -Text 'a=TaskKeyAlpha+1 b=x7q c=EnvTokAlpha999' }
      $R1 | Should -BeExactly 'a=<redacted> b=<redacted> c=<redacted>'

      # Nested mutation
      $Inner['ApiKey'] = 'TaskKeyBeta+2'
      $R2 = InModuleScope TaskEffects { Protect-DumplingsNotificationText -Text 'a=TaskKeyBeta+2 enc=TaskKeyBeta%2b2' }
      $R2 | Should -BeExactly 'a=<redacted> enc=<redacted>'

      # Case-only mutation
      $Inner['ApiKey'] = 'taskkeybeta+2'
      $R3 = InModuleScope TaskEffects { Protect-DumplingsNotificationText -Text 'a=taskkeybeta+2' }
      $R3 | Should -BeExactly 'a=<redacted>'

      # Env-var mutation
      $env:GITHUB_TOKEN = 'EnvTokGamma888'
      $R4 = InModuleScope TaskEffects { Protect-DumplingsNotificationText -Text 'c=EnvTokGamma888' }
      $R4 | Should -BeExactly 'c=<redacted>'
    } finally {
      if ($HadPrevSecret) { $Global:DumplingsSecret = $PrevSecretValue }
      else { Remove-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore }
      if ($null -eq $PrevGhToken) { Remove-Item Env:GITHUB_TOKEN -ErrorAction Ignore }
      else { $env:GITHUB_TOKEN = $PrevGhToken }
    }
  }

  AfterAll {
    Remove-Item -Path Function:\Write-Log -ErrorAction Ignore
  }
}
