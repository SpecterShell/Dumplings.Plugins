# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  $Script:HttpModulePath = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../Libraries/Networking/Http.psm1')).ProviderPath
  $Script:HttpModule = Import-Module -Name $Script:HttpModulePath -Force -PassThru -ErrorAction Stop
  $null = Get-NetworkRateLimiter

  function New-FakeNetworkClock {
    param ([long]$InitialMonotonicMs = 1000, [datetimeoffset]$InitialUtc = [datetimeoffset]::new(2026, 12, 15, 12, 0, 0, [timespan]::Zero))
    $State = [pscustomobject]@{
      NowMs      = $InitialMonotonicMs
      UtcNow     = $InitialUtc
      WaitsMs    = [Collections.Generic.List[long]]::new()
      OnWait     = $null
    }
    $Clock = [Dumplings.Networking.DelegateNetworkClock]::new(
      [Func[long]]{ $State.NowMs }.GetNewClosure(),
      [Func[datetimeoffset]]{ $State.UtcNow }.GetNewClosure(),
      [Action[timespan, Threading.CancellationToken]]{
        param($Delay, $Token)
        $Token.ThrowIfCancellationRequested()
        $Ms = [long][Math]::Ceiling($Delay.TotalMilliseconds)
        $State.WaitsMs.Add($Ms)
        $State.NowMs += $Ms
        $State.UtcNow = $State.UtcNow.AddMilliseconds($Ms)
        if ($null -ne $State.OnWait) { & $State.OnWait $Ms $State }
      }.GetNewClosure()
    )
    return [pscustomobject]@{ State = $State; Clock = $Clock }
  }
}

Describe 'Network.Http RetryAfterParser and WebSession guard' -Tag Unit {
  It 'parses delta-seconds, HTTP-date, Unix reset, and rejects negative values' {
    $Now = [datetimeoffset]::new(2026, 12, 15, 12, 0, 0, [timespan]::Zero)

    Resolve-HttpRetryAfterSeconds -HeaderValue '300' -UtcNow $Now | Should -Be 300.0
    Resolve-HttpRetryAfterSeconds -HeaderValue '1.5' -UtcNow $Now | Should -Be 1.5
    Resolve-HttpRetryAfterSeconds -HeaderValue 'Tue, 15 Dec 2026 12:02:00 GMT' -UtcNow $Now | Should -Be 120.0
    Resolve-HttpRetryAfterSeconds -HeaderValue '-5' -UtcNow $Now | Should -BeNullOrEmpty
    Resolve-HttpRetryAfterSeconds -HeaderValue 'not-a-date' -UtcNow $Now | Should -BeNullOrEmpty

    # Oversized integer exceeds normal budgets cleanly without throwing.
    $Huge = Resolve-HttpRetryAfterSeconds -HeaderValue '999999999999999999999999999999' -UtcNow $Now
    $Huge | Should -BeGreaterThan 86400
    Test-NetworkRetryDelayBudget -DelaySeconds $Huge -UsedSeconds 0 -MaximumSeconds 60 -MaximumTotalSeconds 120 | Should -BeFalse

    $ResetEpoch = [string]$Now.AddSeconds(45).ToUnixTimeSeconds()
    Resolve-HttpRateLimitResetSeconds -HeaderValue $ResetEpoch -UtcNow $Now | Should -Be 45.0
  }

  It 'clears positive MaximumRetryCount on a reused WebRequestSession' {
    $Session = [Microsoft.PowerShell.Commands.WebRequestSession]::new()
    $Session.MaximumRetryCount = 3

    Disable-WebSessionNativeRetry -WebSession $Session
    $Session.MaximumRetryCount | Should -Be 0
  }
}

Describe 'Network.Http NetworkRateLimiter atomic multi-bucket admission' -Tag Unit {
  It 'reserves all buckets atomically so a throttled target never blocks unrelated targets sharing an account' {
    $Fake = New-FakeNetworkClock
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)

    $AccountBucket = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @('bot-token') -Suffix 'account'
    $GroupBucket = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @('bot-token', '-100123') -Suffix 'target'
    $PrivateBucket = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @('bot-token', '42') -Suffix 'target'

    # Put group in 45s cooldown.
    $Limiter.ReportCooldown(@($GroupBucket), 45.0)

    # Attempt on group is denied without reserving the account bucket.
    $GroupReq = @(
      [Dumplings.Networking.NetworkBucketRequest]::new($AccountBucket, [Dumplings.Networking.NetworkBucketPolicy]::new(1, 50, [Dumplings.Networking.NetworkSpacingMode]::StartToStart, 0, 0))
      [Dumplings.Networking.NetworkBucketRequest]::new($GroupBucket, [Dumplings.Networking.NetworkBucketPolicy]::new(1, 1000, [Dumplings.Networking.NetworkSpacingMode]::CompletionToStart, 0, 0))
    )
    $Denied = $Limiter.TryAcquire($GroupReq, 'worker-1', 30000)
    $Denied.Granted | Should -BeFalse
    $Denied.IsCooldown | Should -BeTrue
    $Denied.CooldownRemainingMs | Should -Be 45000
    $Limiter.GetBucketSnapshot($AccountBucket).ActiveLeases | Should -Be 0

    # Private chat sharing the same account still acquires immediately.
    $PrivateReq = @(
      [Dumplings.Networking.NetworkBucketRequest]::new($AccountBucket, [Dumplings.Networking.NetworkBucketPolicy]::new(1, 50, [Dumplings.Networking.NetworkSpacingMode]::StartToStart, 0, 0))
      [Dumplings.Networking.NetworkBucketRequest]::new($PrivateBucket, [Dumplings.Networking.NetworkBucketPolicy]::new(1, 1000, [Dumplings.Networking.NetworkSpacingMode]::CompletionToStart, 0, 0))
    )
    $Granted = $Limiter.TryAcquire($PrivateReq, 'worker-2', 30000)
    $Granted.Granted | Should -BeTrue
    $Limiter.CompleteAttempt($Granted.LeaseId, @(), $null, $true) | Should -BeTrue
  }

  It 'enforces completion-to-start spacing, rolling windows, cooldown wait caps, and cooldown extension' {
    $Fake = New-FakeNetworkClock
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)
    $Bucket = 'github:cred:abc:lane:mutation'

    # Acquire & complete with 1.5s CompletionToStart spacing.
    $Lease1 = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $Bucket; MaxConcurrency = 1; MinimumIntervalSeconds = 1.5; SpacingMode = 'CompletionToStart' }) -Limiter $Limiter
    $Fake.State.NowMs += 200
    Complete-NetworkRateLimitLease -Lease $Lease1

    # Immediate next acquire waits exactly 1500ms.
    $Lease2 = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $Bucket; MaxConcurrency = 1; MinimumIntervalSeconds = 1.5; SpacingMode = 'CompletionToStart' }) -Limiter $Limiter
    $Fake.State.WaitsMs | Should -Contain 1500
    Complete-NetworkRateLimitLease -Lease $Lease2

    # Rolling window: 2 requests per 10s; 3rd waits until oldest leaves window.
    $WinBucket = 'github:cred:abc:resource:search'
    $L1 = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $WinBucket; MaxRequestsPerWindow = 2; WindowSeconds = 10 }) -Limiter $Limiter
    Complete-NetworkRateLimitLease -Lease $L1
    $Fake.State.NowMs += 1000
    $L2 = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $WinBucket; MaxRequestsPerWindow = 2; WindowSeconds = 10 }) -Limiter $Limiter
    Complete-NetworkRateLimitLease -Lease $L2
    $Fake.State.WaitsMs.Clear()
    $L3 = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $WinBucket; MaxRequestsPerWindow = 2; WindowSeconds = 10 }) -Limiter $Limiter
    $Fake.State.WaitsMs[0] | Should -Be 9000
    Complete-NetworkRateLimitLease -Lease $L3

    # Cooldown exceeding MaximumRetryDelaySeconds fails fast immediately without waiting.
    $Limiter.ReportCooldown(@($Bucket), 300.0)
    $Fake.State.WaitsMs.Clear()
    { Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $Bucket; MaxConcurrency = 1 }) -MaximumRetryDelaySeconds 60 -MaximumTotalRetryDelaySeconds 120 -Limiter $Limiter } |
      Should -Throw '*exceeds configured wait limit*'
    $Fake.State.WaitsMs.Count | Should -Be 0

    # Cooldown extension during waiting exceeding MaximumTotalRetryDelaySeconds fails fast on wake.
    $ExtBucket = 'github:cred:ext:global'
    $Limiter.ReportCooldown(@($ExtBucket), 40.0)
    $Fake.State.OnWait = {
      param($Ms, $St)
      # Another worker extends cooldown by another 40s while we were waiting.
      $Limiter.ReportCooldown(@($ExtBucket), 40.0)
    }.GetNewClosure()
    try {
      { Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $ExtBucket }) -MaximumRetryDelaySeconds 50 -MaximumTotalRetryDelaySeconds 60 -Limiter $Limiter } |
        Should -Throw '*exceeds configured wait limit*'
    } finally {
      $Fake.State.OnWait = $null
    }
  }

  It 'reclaims leases on worker crash and on expiry, and applies cooldown even on stale completion' {
    $Fake = New-FakeNetworkClock
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)
    $Bucket = 'github:cred:crash:lane:mutation'
    $Req = @([Dumplings.Networking.NetworkBucketRequest]::new($Bucket, [Dumplings.Networking.NetworkBucketPolicy]::new(1, 0, [Dumplings.Networking.NetworkSpacingMode]::CompletionToStart, 0, 0)))

    $Lease = $Limiter.TryAcquire($Req, 'dead-worker-1', 10000)
    $Lease.Granted | Should -BeTrue
    $Limiter.TryAcquire($Req, 'live-worker-2', 10000).Granted | Should -BeFalse

    # Worker exits/killed -> immediate reclamation.
    $Reclaimed = Invoke-NetworkRateLimitReclaimWorker -WorkerInstanceId 'dead-worker-1' -Limiter $Limiter
    $Reclaimed | Should -Be 1
    $Limiter.GetBucketSnapshot($Bucket).ActiveLeases | Should -Be 0

    # Stale completion on already-reclaimed lease still propagates cooldown monotonically.
    $Limiter.CompleteAttempt($Lease.LeaseId, @($Bucket), 120.0, $true) | Should -BeFalse
    $Limiter.GetBucketSnapshot($Bucket).CooldownRemainingMs | Should -Be 120000

    # Lease expiry fallback reclaims uncompleted lease after deadline.
    $Fake.State.NowMs += 130000
    $Lease2 = $Limiter.TryAcquire($Req, 'hung-worker-3', 5000)
    $Lease2.Granted | Should -BeTrue
    $Fake.State.NowMs += 6000
    $Lease3 = $Limiter.TryAcquire($Req, 'live-worker-4', 5000)
    $Lease3.Granted | Should -BeTrue
    $Limiter.CompleteAttempt($Lease3.LeaseId, @(), $null, $true) | Should -BeTrue
  }

  It 'honors cancellation tokens during waits and serializes 6 concurrent ThreadJob workers safely' {
    $Fake = New-FakeNetworkClock
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)
    $Bucket = 'github:cred:cancel:global'
    $Limiter.ReportCooldown(@($Bucket), 20.0)
    $Cts = [Threading.CancellationTokenSource]::new()
    $Cts.Cancel()
    { Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $Bucket }) -MaximumRetryDelaySeconds 60 -MaximumTotalRetryDelaySeconds 120 -Limiter $Limiter -CancellationToken $Cts.Token } |
      Should -Throw -ExceptionType ([OperationCanceledException])
    $Cts.Dispose()

    # 6 concurrent ThreadJob workers competing for a MaxConcurrency=1 mutation bucket never overlap.
    $SharedStorage = [hashtable]::Synchronized(@{})
    $null = Get-NetworkRateLimiter -Storage $SharedStorage
    $OverlapState = [hashtable]::Synchronized(@{ Active = 0; MaxObserved = 0; Completed = 0 })
    $Jobs = @(1..6 | ForEach-Object {
        Start-ThreadJob -ArgumentList $Script:HttpModulePath, $SharedStorage, $OverlapState, $_ -ScriptBlock {
          param($ModPath, $Storage, $State, $Idx)
          $Global:DumplingsStorage = $Storage
          Import-Module $ModPath -Force -ErrorAction Stop
          $Lease = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = 'test:concurrent:mutation'; MaxConcurrency = 1; MinimumIntervalSeconds = 0.01 }) -WorkerInstanceId "w-$Idx"
          try {
            [Threading.Monitor]::Enter($State.SyncRoot)
            try {
              $State.Active++
              if ($State.Active -gt $State.MaxObserved) { $State.MaxObserved = $State.Active }
            } finally {
              [Threading.Monitor]::Exit($State.SyncRoot)
            }
            Start-Sleep -Milliseconds 15
            [Threading.Monitor]::Enter($State.SyncRoot)
            try {
              $State.Active--
              $State.Completed++
            } finally {
              [Threading.Monitor]::Exit($State.SyncRoot)
            }
          } finally {
            Complete-NetworkRateLimitLease -Lease $Lease
          }
        }
      })
    try {
      $null = $Jobs | Wait-Job -Timeout 30
      $Jobs | Receive-Job -ErrorAction Stop
      $OverlapState.Completed | Should -Be 6
      $OverlapState.MaxObserved | Should -Be 1
    } finally {
      $Jobs | Remove-Job -Force
    }
  }

  It 'registers non-blocking coordinator RPC handlers and reclaims leases on worker:process-exited' {
    $CoreRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../../../Core'))
    Import-Module (Join-Path $CoreRoot 'Libraries/Framework.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/PluginRuntime.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/CoordinatorRpc.psm1') -Force -ErrorAction Stop

    $RuntimePath = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../Runtime.ps1')).ProviderPath
    $Def = & $RuntimePath
    $Hooks = [Collections.Generic.Dictionary[string, Collections.Generic.List[scriptblock]]]::new([StringComparer]::OrdinalIgnoreCase)
    $Cleanups = [Collections.Generic.List[scriptblock]]::new()
    $MockContext = [pscustomobject]@{
      Id          = 'test-network-http'
      IsTaskScope = $false
      Items       = @{}
    }
    $MockContext | Add-Member -MemberType ScriptMethod -Name On -Value {
      param([string]$Name, [scriptblock]$Handler)
      if (-not $Hooks.ContainsKey($Name)) { $Hooks[$Name] = [Collections.Generic.List[scriptblock]]::new() }
      $Hooks[$Name].Add($Handler)
    }.GetNewClosure() -Force
    $MockContext | Add-Member -MemberType ScriptMethod -Name Effect -Value {
      param([scriptblock]$Setup)
      $Dispose = & $Setup $MockContext
      if ($Dispose -is [scriptblock]) { $Cleanups.Add($Dispose) }
    }.GetNewClosure() -Force

    $Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../Defaults.psd1')
    try {
      & $Def.Apply $MockContext $Defaults

      $Broker = [pscustomobject]@{
        Handlers = [Collections.Concurrent.ConcurrentDictionary[string, scriptblock]]::new([StringComparer]::OrdinalIgnoreCase)
      }
      $Storage = [hashtable]::Synchronized(@{})

      foreach ($H in $Hooks['runner:starting']) { & $H @{ Storage = $Storage; CoordinatorRpc = $Broker } }

      $Broker.Handlers.ContainsKey('network.ratelimit.try-acquire') | Should -BeTrue
      $Broker.Handlers.ContainsKey('network.ratelimit.complete-attempt') | Should -BeTrue
      $Broker.Handlers.ContainsKey('network.ratelimit.reclaim-worker') | Should -BeTrue

      $ReqBuckets = @(@{ BucketId = 'rpc:mutation:1'; MaxConcurrency = 1; MinimumIntervalMs = 0; SpacingMode = 'CompletionToStart'; MaxRequestsPerWindow = 0; WindowMs = 0 })

      # Worker A acquires slot.
      $A = & $Broker.Handlers['network.ratelimit.try-acquire'] @{ Buckets = $ReqBuckets; WorkerInstanceId = 'proc-A'; LeaseDurationMs = 60000L }
      $A.Granted | Should -BeTrue

      # Worker B tries to acquire -> immediately denied (non-blocking!) so coordinator can still serve Worker A's release.
      $B = & $Broker.Handlers['network.ratelimit.try-acquire'] @{ Buckets = $ReqBuckets; WorkerInstanceId = 'proc-B'; LeaseDurationMs = 60000L }
      $B.Granted | Should -BeFalse
      $B.RetryAfterMs | Should -BeGreaterThan 0

      # Simulate Worker A crashing -> worker:process-exited reclaims its lease immediately.
      foreach ($H in $Hooks['worker:process-exited']) { & $H @{ Storage = $Storage; WorkerInstanceId = 'proc-A'; WorkerName = 'DumplingsProc0'; TaskName = 'T1'; Outcome = 'TimedOut' } }

      # Worker B now succeeds immediately.
      $B2 = & $Broker.Handlers['network.ratelimit.try-acquire'] @{ Buckets = $ReqBuckets; WorkerInstanceId = 'proc-B'; LeaseDurationMs = 60000L }
      $B2.Granted | Should -BeTrue
      $Rel = & $Broker.Handlers['network.ratelimit.complete-attempt'] @{ LeaseId = $B2.LeaseId; CooldownBucketIds = @(); CooldownSeconds = $null; RecordCompletionSpacing = $true }
      $Rel.Released | Should -BeTrue
    } finally {
      foreach ($Cleanup in $Cleanups) { & $Cleanup $MockContext }
    }
  }

  It 'separates cooldown budget from spacing waits, enforces cumulative budgets across calls, validates duplicate policies, and saturates Int64 deadlines' {
    $Fake = New-FakeNetworkClock
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)

    # 1. 1s cooldown + 20s spacing + 2s cooldown cap -> cooldown charged as 1s (not 20s), spacing waits 20s and succeeds!
    $Bucket = 'test:sep:bucket'
    $L0 = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $Bucket; MaxConcurrency = 1; MinimumIntervalSeconds = 20; SpacingMode = 'CompletionToStart' }) -Limiter $Limiter
    Complete-NetworkRateLimitLease -Lease $L0 -CooldownBucketIds @($Bucket) -CooldownSeconds 1.0
    $Fake.State.WaitsMs.Clear()
    $L1 = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $Bucket; MaxConcurrency = 1; MinimumIntervalSeconds = 20; SpacingMode = 'CompletionToStart' }) -MaximumRetryDelaySeconds 2 -MaximumTotalRetryDelaySeconds 2 -Limiter $Limiter
    $L1.WaitedCooldownSec | Should -Be 1.0
    $L1.TotalCooldownWaitedSec | Should -Be 1.0
    $Fake.State.WaitsMs | Should -Be @(1000, 19000)
    Complete-NetworkRateLimitLease -Lease $L1

    # 2. Cumulative UsedCooldownSeconds carried across calls enforces MaximumTotalRetryDelaySeconds strictly.
    $CumBucket = 'test:cum:bucket'
    $Limiter.ReportCooldown(@($CumBucket), 40.0)
    $C1 = Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $CumBucket }) -MaximumRetryDelaySeconds 60 -MaximumTotalRetryDelaySeconds 90 -UsedCooldownSeconds 0 -Limiter $Limiter
    $C1.TotalCooldownWaitedSec | Should -Be 40.0
    Complete-NetworkRateLimitLease -Lease $C1 -CooldownBucketIds @($CumBucket) -CooldownSeconds 60.0
    { Request-NetworkRateLimitLease -Buckets @(@{ BucketId = $CumBucket }) -MaximumRetryDelaySeconds 60 -MaximumTotalRetryDelaySeconds 90 -UsedCooldownSeconds $C1.TotalCooldownWaitedSec -Limiter $Limiter } |
      Should -Throw '*exceeds configured wait limit*'

    # 3. Duplicate bucket with explicit StartToStart + concurrency-only preserves StartToStart; incompatible modes throw.
    $DupBucket = 'test:dup:start'
    $DupReqs = @(
      [Dumplings.Networking.NetworkBucketRequest]::new($DupBucket, [Dumplings.Networking.NetworkBucketPolicy]::new(0, 5000, [Dumplings.Networking.NetworkSpacingMode]::StartToStart, 0, 0))
      [Dumplings.Networking.NetworkBucketRequest]::new($DupBucket, [Dumplings.Networking.NetworkBucketPolicy]::new(2, 0, [Dumplings.Networking.NetworkSpacingMode]::CompletionToStart, 0, 0))
    )
    $D1 = $Limiter.TryAcquire($DupReqs, 'w1', 30000)
    $D1.Granted | Should -BeTrue
    $D2 = $Limiter.TryAcquire($DupReqs, 'w2', 30000)
    $D2.Granted | Should -BeFalse
    $D2.OtherDelayMs | Should -Be 5000
    $Limiter.CompleteAttempt($D1.LeaseId, @(), $null, $true) | Should -BeTrue

    $BadDup = @(
      [Dumplings.Networking.NetworkBucketRequest]::new('test:dup:bad', [Dumplings.Networking.NetworkBucketPolicy]::new(0, 1000, [Dumplings.Networking.NetworkSpacingMode]::StartToStart, 0, 0))
      [Dumplings.Networking.NetworkBucketRequest]::new('test:dup:bad', [Dumplings.Networking.NetworkBucketPolicy]::new(0, 1000, [Dumplings.Networking.NetworkSpacingMode]::CompletionToStart, 0, 0))
    )
    { $Limiter.TryAcquire($BadDup, 'w1', 30000) } | Should -Throw '*Incompatible spacing modes*'

    # 4. Saturating Int64 addition prevents overflow on Int64.MaxValue spacing, and GetBucketSnapshot prunes expired windows.
    $MaxReq = @([Dumplings.Networking.NetworkBucketRequest]::new('test:sat:max', [Dumplings.Networking.NetworkBucketPolicy]::new(1, [long]::MaxValue, [Dumplings.Networking.NetworkSpacingMode]::StartToStart, 0, 0)))
    $M1 = $Limiter.TryAcquire($MaxReq, 'w1', 30000)
    $M1.Granted | Should -BeTrue
    $Limiter.GetBucketSnapshot('test:sat:max').SpacingRemainingMs | Should -BeGreaterThan 0
    $Limiter.CompleteAttempt($M1.LeaseId, @(), $null, $true) | Should -BeTrue

    $WinReq = @([Dumplings.Networking.NetworkBucketRequest]::new('test:snap:win', [Dumplings.Networking.NetworkBucketPolicy]::new(0, 0, [Dumplings.Networking.NetworkSpacingMode]::StartToStart, 5, 1000)))
    $W1 = $Limiter.TryAcquire($WinReq, 'w1', 30000)
    $Limiter.CompleteAttempt($W1.LeaseId, @(), $null, $true) | Should -BeTrue
    $Limiter.GetBucketSnapshot('test:snap:win').WindowRequestCount | Should -Be 1
    $Fake.State.NowMs += 2000
    $Limiter.GetBucketSnapshot('test:snap:win').WindowRequestCount | Should -Be 0
  }

  It 'rejects queued try-acquire RPC from an exited worker drained after worker:process-exited over the real IPC broker and cancels active waits' {
    $CoreRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../../../Core'))
    Import-Module (Join-Path $CoreRoot 'Libraries/Framework.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/PluginRuntime.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/CoordinatorRpc.psm1') -Force -ErrorAction Stop

    # 1. Real active-wait cancellation (cancel while actively waiting, not pre-canceled).
    $RealLimiter = [Dumplings.Networking.NetworkRateLimiter]::new([Dumplings.Networking.SystemNetworkClock]::new(), 50)
    $RealLimiter.ReportCooldown(@('test:active-cancel'), 30.0)
    $Cts = [Threading.CancellationTokenSource]::new(150)
    try {
      { Request-NetworkRateLimitLease -Buckets @(@{ BucketId = 'test:active-cancel' }) -MaximumRetryDelaySeconds 60 -MaximumTotalRetryDelaySeconds 60 -Limiter $RealLimiter -CancellationToken $Cts.Token } |
        Should -Throw -ExceptionType ([OperationCanceledException])
    } finally {
      $Cts.Dispose()
    }

    # 2. Real named-pipe IPC broker disconnect-before-drain race: Worker A queues try-acquire, exits, coordinator reclaims BEFORE draining.
    $Broker = New-DumplingsCoordinatorRpcBroker
    $RuntimePath = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../Runtime.ps1')).ProviderPath
    $Def = & $RuntimePath
    $Hooks = [Collections.Generic.Dictionary[string, Collections.Generic.List[scriptblock]]]::new([StringComparer]::OrdinalIgnoreCase)
    $Cleanups = [Collections.Generic.List[scriptblock]]::new()
    $MockContext = [pscustomobject]@{ Id = 'test-ipc-revoke'; IsTaskScope = $false; Items = @{} }
    $MockContext | Add-Member -MemberType ScriptMethod -Name On -Value {
      param([string]$Name, [scriptblock]$Handler)
      if (-not $Hooks.ContainsKey($Name)) { $Hooks[$Name] = [Collections.Generic.List[scriptblock]]::new() }
      $Hooks[$Name].Add($Handler)
    }.GetNewClosure() -Force
    $MockContext | Add-Member -MemberType ScriptMethod -Name Effect -Value {
      param([scriptblock]$Setup)
      $Dispose = & $Setup $MockContext
      if ($Dispose -is [scriptblock]) { $Cleanups.Add($Dispose) }
    }.GetNewClosure() -Force

    $Storage = [hashtable]::Synchronized(@{})
    $Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../Defaults.psd1')
    $ReqBuckets = @(@{ BucketId = 'ipc:race:mutation'; MaxConcurrency = 1; MinimumIntervalMs = 0; SpacingMode = 'CompletionToStart'; MaxRequestsPerWindow = 0; WindowMs = 0 })

    try {
      & $Def.Apply $MockContext $Defaults
      foreach ($H in $Hooks['runner:starting']) { & $H @{ Storage = $Storage; CoordinatorRpc = $Broker } }

      # Send try-acquire with a 15s deadline (so the broker does NOT expire it before drain)
      # on FRESH coordinator storage where the limiter has never been initialized yet.
      $ClientJob = Start-ThreadJob -ArgumentList $CoreRoot, $Broker.PipeName, $Broker.AuthToken, $ReqBuckets -ScriptBlock {
        param($Core, $Pipe, $Token, $Buckets)
        Import-Module (Join-Path $Core 'Libraries/CoordinatorRpc.psm1') -Force -ErrorAction Stop
        Set-DumplingsCoordinatorRpcClient -PipeName $Pipe -AuthToken $Token
        try {
          return Invoke-DumplingsCoordinatorRpc -Method 'network.ratelimit.try-acquire' -Params @{
            Buckets          = $Buckets
            WorkerInstanceId = 'exited-worker-A'
            LeaseDurationMs  = 180000L
          } -TimeoutMilliseconds 15000
        } catch {
          return @{ Error = $_.Exception.Message }
        }
      }
      $Broker.Server.WaitForRequest(5000) | Should -BeTrue

      # Coordinator processes worker:process-exited BEFORE draining the still-valid pending RPC request.
      foreach ($H in $Hooks['worker:process-exited']) {
        & $H @{ Storage = $Storage; WorkerInstanceId = 'exited-worker-A'; WorkerName = 'DumplingsProc0'; TaskName = 'T1'; Outcome = 'TimedOut' }
      }

      # Drain queued request -> assert the broker actually processed it (1) AND returned IsWorkerRevoked = $true!
      $DrainedCount = Invoke-DumplingsCoordinatorRpcDrain -Broker $Broker
      $DrainedCount | Should -Be 1
      $null = $ClientJob | Wait-Job -Timeout 10
      $ClientRes = $ClientJob | Receive-Job
      $ClientJob | Remove-Job -Force
      $ClientRes['Granted'] | Should -BeFalse
      $ClientRes['IsWorkerRevoked'] | Should -BeTrue

      # Worker B must immediately acquire the MaxConcurrency=1 slot (proving zero leaked lease).
      $B = & $Broker.Handlers['network.ratelimit.try-acquire'] @{ Buckets = $ReqBuckets; WorkerInstanceId = 'live-worker-B'; LeaseDurationMs = 60000L }
      $B.Granted | Should -BeTrue
      $null = & $Broker.Handlers['network.ratelimit.complete-attempt'] @{ LeaseId = $B.LeaseId; CooldownBucketIds = @(); CooldownSeconds = $null; RecordCompletionSpacing = $true }
    } finally {
      try { $Broker.Server.Dispose() } catch {}
      foreach ($Cleanup in $Cleanups) { & $Cleanup $MockContext }
    }
  }
}
