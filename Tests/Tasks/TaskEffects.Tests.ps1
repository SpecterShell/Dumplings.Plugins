# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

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
    $Task = [pscustomobject]@{
      Name = 'Effects'; Path = $Directory.FullName; Config = @{ WinGetIdentifier = 'Example.Effects'; SkipInstallerAnalysis = $true }
      CurrentState = $null; LastState = [ordered]@{}; Status = @(); Logs = [Collections.Generic.List[string]]::new()
      MessageEnabled = $false; MessageSessionGeneration = 0; LastQueuedMessage = $null; LastQueuedSessionKey = $null; LastQueuedTicket = $null
      InstallerFiles = @{}; InstallerFileEvidence = @{}; InstallerSignatureRecords = [ordered]@{}
      InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}; WrittenStatePath = $null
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
    Mock Send-WinGetManifest -ModuleName WinGetSubmission { throw 'unexpected submission' }
    Write-DumplingsTaskState -Context $Task -CurrentState $Candidate
    Send-DumplingsTaskMessage -Context $Task -CurrentState $Candidate
    Submit-DumplingsTaskManifest -Context $Task -CurrentState $Candidate
    Test-Path (Join-Path $Task.Path 'State.yaml') | Should -BeFalse
    $Global:DumplingsStorage.__DumplingsWinGetSubmissionClaims.Count | Should -Be 0
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
    Should -Invoke Send-WinGetManifest -ModuleName WinGetSubmission -Times 0 -Exactly
  }

  It 'writes B with isolated signer history and leaves A and its log intact' {
    $Global:DumplingsPreference.EnableWrite = $true
    # This case tests signer isolation, not the host's symlink privilege policy.
    Mock New-Item -ModuleName TaskEffects {
      $LinkPath = @($Path)[0]
      Copy-Item -LiteralPath (Join-Path (Split-Path $LinkPath) ([string]$Value)) -Destination ([string]$LinkPath) -Force
      Get-Item -LiteralPath $LinkPath
    } -ParameterFilter { $ItemType -eq 'SymbolicLink' }
    Mock Get-Date -ModuleName TaskEffects { '20260101T000000Z' }
    $Task.LastState['InstallerSignatures'] = @{ SchemaVersion = 1; Variants = @{ ambient = @{ Baseline = @{} } } }
    Write-DumplingsTaskState -Context $Task
    $AmbientBefore = Copy-Object $Task.CurrentState
    $PreviousLog = $Task.WrittenStatePath
    $PreviousText = Get-Content $PreviousLog -Raw
    Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
      @{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }
    }
    Write-DumplingsTaskState -Context $Task -CurrentState $Candidate -LastState $null -InstallerFiles $Files
    $Saved = Get-Content (Join-Path $Task.Path 'State.yaml') -Raw | ConvertFrom-Yaml -Ordered
    $Saved.Version | Should -BeExactly '2.0'
    $Saved.Contains('RealVersion') | Should -BeFalse
    $Saved.InstallerSignatures.Variants.Count | Should -Be 1
    $Saved.InstallerSignatures.Variants.Contains('ambient') | Should -BeFalse
    $Task.WrittenStatePath | Should -BeExactly $PreviousLog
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

  It 'generates B manifests through dry submission without changing either snapshot or publishing' {
    $Global:DumplingsPreference = @{ EnableSubmit = $true; EnableMessage = $true; Dry = $true; WinGetOriginRepoOwner = 'TestOwner'; LocalRepoPath = $Directory.FullName }
    $Global:DumplingsOutput = Join-Path $Directory.FullName 'output'
    $Task.MessageEnabled = $true
    $Root = Join-Path $Directory.FullName 'manifests'
    $Model = New-WinGetManifestModel -PackageIdentifier 'Example.Effects' -PackageVersion '1.0' -ManifestVersion '1.12.0' -InstallerDefaults @{} -Installers @(@{
        Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = 'https://example.invalid/ref.exe'; InstallerSha256 = 'A' * 64
      }) -DefaultLocalization @{ PackageLocale = 'en-US'; PackageName = 'Example'; Publisher = 'Example'; License = 'MIT'; ShortDescription = 'Example' }
    $Model | ConvertTo-WinGetManifestYaml | Add-WinGetLocalManifests -PackageIdentifier 'Example.Effects' -PackageVersion '1.0' -RootPath $Root
    Mock Get-WinGetGitHubApiTokenUser -ModuleName WinGetSubmission { @{ login = 'test' } }
    Mock Test-WinGetManifest -ModuleName WinGetSubmission {}
    Mock New-WinGetGitHubBranch -ModuleName WinGetSubmission { throw 'unexpected push' }
    Mock Invoke-WinGetInstallerDownload -ModuleName WinGetManifestUpdate { throw 'unexpected download' }
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects { throw 'unexpected message' }
    Submit-DumplingsTaskManifest -Context $Task -CurrentState $Candidate -InstallerFiles $Files -LastState $null
    $Manifests = Join-Path $Global:DumplingsOutput 'WinGet/Example.Effects/2.0'
    $Result = Read-WinGetLocalManifests -PackageIdentifier 'Example.Effects' -Path $Manifests | ConvertFrom-WinGetManifestYaml
    $Result.PackageVersion | Should -BeExactly '2.0'
    $Result.Installers[0].InstallerUrl | Should -BeExactly $Candidate.Installer[0].InstallerUrl
    $Result.Installers[0].InstallerSha256 | Should -BeExactly (Get-FileHash $File).Hash
    $Result.DefaultLocalization.ReleaseNotes | Should -BeExactly 'Override notes'
    Test-ObjectValueEqual $Task.CurrentState $AmbientBefore | Should -BeTrue
    Test-ObjectValueEqual $Candidate $CandidateBefore | Should -BeTrue
    $Task.InstallerSignatureRecords.Count | Should -Be 0
    Test-Path $File | Should -BeTrue
    $Task.Logs -join ' ' | Should -Match 'Submitting WinGet manifests.*Running in dry mode'
    Should -Invoke Test-WinGetManifest -ModuleName WinGetSubmission -Times 1 -Exactly
    Should -Invoke New-WinGetGitHubBranch -ModuleName WinGetSubmission -Times 0 -Exactly
    Should -Invoke Send-QueuedTelegramMessage -ModuleName TaskEffects -Times 0 -Exactly
  }

  It 'applies -SubmissionOptions without mutating Context.Config and shares parent submission claims with dynamic child tasks' {
    $Global:DumplingsPreference = @{ EnableSubmit = $true; Dry = $true }
    $Captured = [Collections.Generic.List[object]]::new()
    Mock Send-WinGetManifest -ModuleName WinGetSubmission {
      param($Task)
      $Captured.Add([pscustomobject]@{ Name = $Task.Name; IgnorePRCheck = [bool]$Task.Config['IgnorePRCheck']; NewId = $Task.Config['WinGetNewPackageIdentifier'] })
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

    # Dynamic child spawned by parent inherits parent claim for same identifier
    $Child = [pscustomobject]@{
      Name = 'Effects#archive-1.0'; Path = $null; IsDynamic = $true; ParentTask = 'Effects'
      Config = @{ WinGetIdentifier = 'Example.Effects'; IgnorePRCheck = $true }
      CurrentState = $Candidate; LastState = [ordered]@{}; InstallerFiles = @{}; InstallerFileEvidence = @{}
      InstallerSignatureRecords = [ordered]@{}; InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}
      WrittenStatePath = $null; Logs = [Collections.Generic.List[string]]::new(); MessageEnabled = $false
    }
    Submit-DumplingsTaskManifest -Context $Child
    $Captured.Count | Should -Be 2
    $Captured[1].Name | Should -BeExactly 'Effects#archive-1.0'
    $Captured[1].IgnorePRCheck | Should -BeTrue

    # Unrelated task is still blocked by parent's claim
    $Other = [pscustomobject]@{
      Name = 'Unrelated.Task'; Path = $null; IsDynamic = $false; ParentTask = $null
      Config = @{ WinGetIdentifier = 'Example.Effects' }
      CurrentState = $Candidate; LastState = [ordered]@{}; InstallerFiles = @{}; InstallerFileEvidence = @{}
      InstallerSignatureRecords = [ordered]@{}; InstallerSignatureFiles = @{}; InstallerSignatureSources = @{}
      WrittenStatePath = $null; Logs = [Collections.Generic.List[string]]::new(); MessageEnabled = $false
    }
    Submit-DumplingsTaskManifest -Context $Other
    $Captured.Count | Should -Be 2
    $Other.Logs -join ' ' | Should -Match "already owns the submission claim"
  }

  It 'isolates delivery provider scriptblocks per ThreadJob runspace' {
    $EffectsModulePath = (Get-Module TaskEffects).Path
    $Jobs = @(1..2 | ForEach-Object {
        $WorkerId = $_
        Start-ThreadJob -ArgumentList $EffectsModulePath, $WorkerId -ScriptBlock {
          param($ModPath, $Id)
          Import-Module $ModPath -Force -ErrorAction Stop
          $MyRunspaceId = [runspace]::DefaultRunspace.Id
          Register-DumplingsTaskDeliveryProvider -Kind 'Legacy' -Handlers @{
            Probe = { [pscustomobject]@{ Worker = $Id; DefiningRunspace = $MyRunspaceId; ExecutingRunspace = [runspace]::DefaultRunspace.Id } }.GetNewClosure()
          }
          Start-Sleep -Milliseconds 150
          $Provider = Get-DumplingsTaskDeliveryProvider -Kind 'Legacy'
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

      # 4. Publication AggregateException refreshes followed message without duplicate generic line when warning already logged.
      $PubTask = [pscustomobject]@{
        Name = 'PubTask'; Config = @{ WinGetIdentifier = 'Example.Pub' }
        CurrentState = $Candidate; LastState = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
        Status = [Collections.Generic.List[string]]::new(); Logs = [Collections.Generic.List[string]]::new()
        MessageEnabled = $true; MessageSessionGeneration = 0L; LastQueuedSessionKey = $null; LastQueuedMessage = $null; LastQueuedTicket = $null
      }
      $PubTask.Logs.Add("⚠️ Publication 'github' failed: HTTP 403")
      $AggErr = [Management.Automation.ErrorRecord]::new(
        [AggregateException]::new('One or more manifest publications failed; successful target receipts were retained.', @([InvalidOperationException]::new('HTTP 403'))),
        'PubAgg',
        [Management.Automation.ErrorCategory]::InvalidOperation,
        $null
      )
      Invoke-DumplingsTaskUncaughtErrorNotification -Task $PubTask -TaskName 'PubTask' -InvocationError $AggErr -Policy 'FollowedOnly'
      $Sent.Count | Should -Be 4
      @($PubTask.Logs).Count | Should -Be 1
    } finally {
      if ($HadPrevSecret) { $Global:DumplingsSecret = $PrevSecretValue }
      else { Remove-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore }
    }
  }

  AfterAll {
    Remove-Item -Path Function:\Write-Log -ErrorAction Ignore
  }
}
