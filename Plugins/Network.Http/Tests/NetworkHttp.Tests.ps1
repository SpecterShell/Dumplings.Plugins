# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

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

Describe 'Network.Http HttpResilienceHandler and New-DumplingsHttpClient' -Tag Unit {
  BeforeAll {
    if (-not ([System.Management.Automation.PSTypeName]'DumplingsTestFakeClock').Type) {
      Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class DumplingsTestFakeClock
{
    private readonly object _sync = new object();
    private long _nowMs;
    private DateTimeOffset _utcNow;
    public List<double> WaitsMs { get; } = new List<double>();

    public DumplingsTestFakeClock(long initialMs = 0)
    {
        _nowMs = initialMs;
        _utcNow = DateTimeOffset.Parse("2026-12-15T12:00:00Z");
    }

    public long GetMonotonicMs() { lock (_sync) return _nowMs; }
    public DateTimeOffset GetUtcNow() { lock (_sync) return _utcNow; }

    public void Wait(TimeSpan delay, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        lock (_sync)
        {
            WaitsMs.Add(delay.TotalMilliseconds);
            long ms = (long)Math.Ceiling(delay.TotalMilliseconds);
            _nowMs += ms;
            _utcNow = _utcNow.Add(delay);
        }
    }

    public Func<long> GetMonotonicDelegate() { return GetMonotonicMs; }
    public Func<DateTimeOffset> GetUtcNowDelegate() { return GetUtcNow; }
    public Action<TimeSpan, CancellationToken> GetWaitDelegate() { return Wait; }
}

public sealed class DumplingsTestTrackingContent : StringContent
{
    public bool WasDisposed { get; private set; }
    public DumplingsTestTrackingContent(string content) : base(content) { }
    protected override void Dispose(bool disposing)
    {
        WasDisposed = true;
        base.Dispose(disposing);
    }
}

public sealed class DumplingsTestBlockedStream : Stream
{
    private readonly byte[] _data;
    private readonly ManualResetEventSlim _releaseGate;
    private readonly ManualResetEventSlim _readStarted;
    private int _offset;

    public DumplingsTestBlockedStream(string payload, ManualResetEventSlim releaseGate, ManualResetEventSlim readStarted)
    {
        _data = Encoding.UTF8.GetBytes(payload);
        _releaseGate = releaseGate;
        _readStarted = readStarted;
    }

    public override bool CanRead => true;
    public override bool CanSeek => false;
    public override bool CanWrite => false;
    public override long Length => _data.Length;
    public override long Position { get => _offset; set => throw new NotSupportedException(); }
    public override void Flush() { }
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override int Read(byte[] buffer, int offset, int count)
    {
        if (_offset >= _data.Length) return 0;
        _readStarted.Set();
        _releaseGate.Wait();
        int n = Math.Min(count, _data.Length - _offset);
        Buffer.BlockCopy(_data, _offset, buffer, offset, n);
        _offset += n;
        return n;
    }

    public override async Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
    {
        if (_offset >= _data.Length) return 0;
        _readStarted.Set();
        await Task.Run(() => _releaseGate.Wait(cancellationToken), cancellationToken).ConfigureAwait(false);
        int n = Math.Min(count, _data.Length - _offset);
        Buffer.BlockCopy(_data, _offset, buffer, offset, n);
        _offset += n;
        return n;
    }
}

public sealed class DumplingsTestBlockedStreamContent : HttpContent
{
    private readonly string _payload;
    private readonly ManualResetEventSlim _releaseGate;
    private readonly ManualResetEventSlim _readStarted;

    public DumplingsTestBlockedStreamContent(string payload, ManualResetEventSlim releaseGate, ManualResetEventSlim readStarted)
    {
        _payload = payload;
        _releaseGate = releaseGate;
        _readStarted = readStarted;
    }

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext context)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(_payload);
        return stream.WriteAsync(bytes, 0, bytes.Length);
    }

    protected override Task<Stream> CreateContentReadStreamAsync()
    {
        return Task.FromResult<Stream>(new DumplingsTestBlockedStream(_payload, _releaseGate, _readStarted));
    }

    protected override bool TryComputeLength(out long length)
    {
        length = Encoding.UTF8.GetByteCount(_payload);
        return true;
    }
}

public sealed class DumplingsTestStubHttpHandler : HttpMessageHandler
{
    private readonly object _sync = new object();
    private readonly Queue<Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>>> _steps =
        new Queue<Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>>>();
    public List<string> SeenMethods { get; } = new List<string>();
    public List<string> SeenHeaders { get; } = new List<string>();
    public List<string> SeenOptions { get; } = new List<string>();
    public List<string> SeenUris { get; } = new List<string>();
    public List<string> SeenAuthHeaders { get; } = new List<string>();
    public int SyncSendCalls { get; private set; }
    public int AsyncSendCalls { get; private set; }

    public void EnqueueResponse(int statusCode, string body, double? retryAfterSeconds, string location, HttpContent customContent)
    {
        lock (_sync)
        {
            _steps.Enqueue((req, ct) =>
            {
                HttpResponseMessage resp = new HttpResponseMessage((HttpStatusCode)statusCode);
                if (retryAfterSeconds.HasValue)
                {
                    resp.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(retryAfterSeconds.Value));
                }
                if (!string.IsNullOrEmpty(location))
                {
                    resp.Headers.Location = new Uri(location, UriKind.RelativeOrAbsolute);
                }
                if (customContent != null)
                {
                    resp.Content = customContent;
                }
                else if (body != null)
                {
                    resp.Content = new StringContent(body);
                }
                return Task.FromResult(resp);
            });
        }
    }

    public void EnqueueHttpRequestException(string message)
    {
        lock (_sync)
        {
            _steps.Enqueue((req, ct) => { throw new HttpRequestException(message); });
        }
    }

    public void EnqueueWaitForCancellation()
    {
        lock (_sync)
        {
            _steps.Enqueue(async (req, ct) =>
            {
                TaskCompletionSource<HttpResponseMessage> tcs = new TaskCompletionSource<HttpResponseMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
                using (ct.Register(() => tcs.TrySetCanceled(ct)))
                {
                    return await tcs.Task.ConfigureAwait(false);
                }
            });
        }
    }

    private Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> DequeueAndRecord(HttpRequestMessage request, bool isAsync)
    {
        lock (_sync)
        {
            if (isAsync) AsyncSendCalls++; else SyncSendCalls++;
            SeenMethods.Add(request.Method.Method);
            SeenUris.Add(request.RequestUri != null ? request.RequestUri.ToString() : "");
            string headerVal = request.Headers.Contains("X-Trace") ? string.Join(",", request.Headers.GetValues("X-Trace")) : "";
            SeenHeaders.Add(headerVal);
            string authVal = request.Headers.Authorization != null ? request.Headers.Authorization.ToString() : "";
            SeenAuthHeaders.Add(authVal);
            string optVal;
            request.Options.TryGetValue(new HttpRequestOptionsKey<string>("X-Opt"), out optVal);
            SeenOptions.Add(optVal ?? "");
            if (_steps.Count == 0) throw new InvalidOperationException("No stub response queued.");
            return _steps.Dequeue();
        }
    }

    protected override HttpResponseMessage Send(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> step = DequeueAndRecord(request, false);
        return step(request, cancellationToken).GetAwaiter().GetResult();
    }

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> step = DequeueAndRecord(request, true);
        await Task.Yield();
        return await step(request, cancellationToken).ConfigureAwait(false);
    }
}
'@ -ErrorAction Stop
    }

    function New-ThreadSafeFakeClock {
      param ([long]$InitialMs = 0)
      $Raw = [DumplingsTestFakeClock]::new($InitialMs)
      $Clock = [Dumplings.Networking.DelegateNetworkClock]::new($Raw.GetMonotonicDelegate(), $Raw.GetUtcNowDelegate(), $Raw.GetWaitDelegate())
      return [pscustomobject]@{ Raw = $Raw; Clock = $Clock }
    }
  }

  It 'retries transient 503 and 429 on SendAsync and Send, clones headers/options, and disposes intermediate responses' {
    $Fake = New-ThreadSafeFakeClock 0
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)
    $Stub = [DumplingsTestStubHttpHandler]::new()
    $FirstContent = [DumplingsTestTrackingContent]::new('busy')
    $SecondContent = [DumplingsTestTrackingContent]::new('rate-limited')
    $Stub.EnqueueResponse(503, $null, $null, $null, $FirstContent)
    $Stub.EnqueueResponse(429, $null, 3.0, $null, $SecondContent)
    $Stub.EnqueueResponse(200, 'ok-async', $null, $null, $null)

    $Client = New-DumplingsHttpClient -InnerHandler $Stub -Limiter $Limiter -MaxRetryCount 2 -RetryIntervalSec 1 -MaximumRetryDelaySeconds 10 -MaximumTotalRetryDelaySeconds 30
    try {
      $Req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://api.example.test/release')
      $Req.Headers.Add('X-Trace', 'trace-123')
      $Req.Options.Set([Net.Http.HttpRequestOptionsKey[string]]::new('X-Opt'), 'opt-456')
      $Resp = $Client.SendAsync($Req).GetAwaiter().GetResult()
      try {
        [int]$Resp.StatusCode | Should -Be 200
        $Resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() | Should -BeExactly 'ok-async'
      } finally {
        $Resp.Dispose()
        $Req.Dispose()
      }
      $Stub.AsyncSendCalls | Should -Be 3
      @($Stub.SeenHeaders) | Should -Be @('trace-123', 'trace-123', 'trace-123')
      @($Stub.SeenOptions) | Should -Be @('opt-456', 'opt-456', 'opt-456')
      $FirstContent.WasDisposed | Should -BeTrue
      $SecondContent.WasDisposed | Should -BeTrue
      $Fake.Raw.WaitsMs.Count | Should -Be 2
      $Fake.Raw.WaitsMs[0] | Should -Be 1000
      $Fake.Raw.WaitsMs[1] | Should -Be 3000

      # Verify synchronous Send() retries transient HttpRequestException as well.
      $Stub.EnqueueHttpRequestException('transient reset')
      $Stub.EnqueueResponse(200, 'ok-sync', $null, $null, $null)
      $SyncReq = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://api.example.test/sync')
      $SyncResp = $Client.Send($SyncReq)
      try {
        [int]$SyncResp.StatusCode | Should -Be 200
        $SyncResp.Content.ReadAsStringAsync().GetAwaiter().GetResult() | Should -BeExactly 'ok-sync'
      } finally {
        $SyncResp.Dispose()
        $SyncReq.Dispose()
      }
      $Stub.SyncSendCalls | Should -Be 2
    } finally {
      $Client.Dispose()
    }
  }

  It 'fails fast on Retry-After 86400, shares host cooldown across calls, isolates unrelated hosts, and never replays POST' {
    $Fake = New-ThreadSafeFakeClock 0
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)
    $Stub = [DumplingsTestStubHttpHandler]::new()
    $Stub.EnqueueResponse(429, 'slow down', 86400.0, $null, $null)
    $Stub.EnqueueResponse(200, 'ok', $null, $null, $null)
    $Stub.EnqueueResponse(503, 'down', $null, $null, $null)

    $Client = New-DumplingsHttpClient -InnerHandler $Stub -Limiter $Limiter -MaxRetryCount 2 -RetryIntervalSec 1 -MaximumRetryDelaySeconds 30 -MaximumTotalRetryDelaySeconds 60
    try {
      # 1. GET receives 429 Retry-After: 86400 -> throws NetworkRateLimitException immediately without sleeping.
      $ThrewFirst = $false
      try {
        $null = $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://slow.example.test/feed')).GetAwaiter().GetResult()
      } catch {
        $ThrewFirst = Test-NetworkRateLimitException -ErrorObject $_
      }
      $ThrewFirst | Should -BeTrue
      $Fake.Raw.WaitsMs.Count | Should -Be 0

      # 2. Second request to the same host fails fast before hitting inner handler (shared host cooldown).
      $ThrewSecond = $false
      try {
        $null = $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://slow.example.test/other')).GetAwaiter().GetResult()
      } catch {
        $ThrewSecond = Test-NetworkRateLimitException -ErrorObject $_
      }
      $ThrewSecond | Should -BeTrue
      $Stub.AsyncSendCalls | Should -Be 1

      # 3. Unrelated host succeeds immediately.
      $OtherResp = $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://fast.example.test/feed')).GetAwaiter().GetResult()
      try {
        [int]$OtherResp.StatusCode | Should -Be 200
      } finally { $OtherResp.Dispose() }

      # 4. Non-idempotent POST receiving 503 is NEVER auto-replayed.
      $PostReq = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, 'https://fast.example.test/submit')
      $PostReq.Content = [Net.Http.StringContent]::new('{}')
      $PostResp = $Client.SendAsync($PostReq).GetAwaiter().GetResult()
      try {
        [int]$PostResp.StatusCode | Should -Be 503
      } finally {
        $PostResp.Dispose()
        $PostReq.Dispose()
      }
      $Stub.AsyncSendCalls | Should -Be 3
    } finally {
      $Client.Dispose()
    }
  }

  It 'preserves SocketsHttpHandler PooledConnectionLifetime and Gitee disabled redirects/cookies via Runtime.ps1' {
    $CoreRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../../../Core'))
    Import-Module (Join-Path $CoreRoot 'Libraries/Framework.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot '../../Source.Core/Libraries/Source/SourceProvider.psm1') -Force -ErrorAction Stop

    $HandlerField = [Net.Http.HttpMessageInvoker].GetField('_handler', [Reflection.BindingFlags]'Instance,NonPublic')

    # Verify Source.GiteeRelease registers AllowAutoRedirect=$false and UseCookies=$false on SocketsHttpHandler.
    $GiteeHooks = @{}
    $GiteeCtx = [pscustomobject]@{}
    $GiteeCtx | Add-Member -MemberType ScriptMethod -Name On -Value { param($EventName, $Handler) $GiteeHooks[$EventName] = $Handler }.GetNewClosure() -Force
    $GiteeDef = & (Join-Path $PSScriptRoot '../../Source.GiteeRelease/Runtime.ps1')
    & $GiteeDef.Apply $GiteeCtx @{}

    $Registry = [Dumplings.Core.ProviderRegistry]::new()
    $Scope = [Dumplings.Core.ResourceScope]::new('test-gitee')
    try {
      & $GiteeHooks['providers:register'] @{ Registry = $Registry; Scope = $Scope; CredentialProviderId = 'test.token' }
      $Registry.Seal()
      $GiteeClient = $Registry.Resolve('http', 'Source.GiteeRelease')
      $GiteeClient.MaxResponseContentBufferSize | Should -Be 1MB
      $Resilience = $HandlerField.GetValue($GiteeClient)
      $Resilience.GetType().FullName | Should -BeExactly 'Dumplings.Networking.HttpResilienceHandler'
      $Resilience.Options.AllowAutoRedirect | Should -BeFalse
      $Sockets = $Resilience.InnerHandler
      $Sockets.GetType().FullName | Should -BeExactly 'System.Net.Http.SocketsHttpHandler'
      $Sockets.AllowAutoRedirect | Should -BeFalse
      $Sockets.UseCookies | Should -BeFalse
      $Sockets.PooledConnectionLifetime | Should -Be ([timespan]::FromMinutes(10))
    } finally {
      $Scope.Dispose()
    }

    # Verify Source.GitLabRelease handles redirects at HttpResilienceHandler boundary (AllowAutoRedirect=$true)
    # while disabling inner SocketsHttpHandler redirects and keeping UseCookies=$true.
    $GitLabHooks = @{}
    $GitLabCtx = [pscustomobject]@{}
    $GitLabCtx | Add-Member -MemberType ScriptMethod -Name On -Value { param($EventName, $Handler) $GitLabHooks[$EventName] = $Handler }.GetNewClosure() -Force
    $GitLabDef = & (Join-Path $PSScriptRoot '../../Source.GitLabRelease/Runtime.ps1')
    & $GitLabDef.Apply $GitLabCtx @{}

    $Registry2 = [Dumplings.Core.ProviderRegistry]::new()
    $Scope2 = [Dumplings.Core.ResourceScope]::new('test-gitlab')
    try {
      & $GitLabHooks['providers:register'] @{ Registry = $Registry2; Scope = $Scope2 }
      $Registry2.Seal()
      $GitLabClient = $Registry2.Resolve('http', 'Source.GitLabRelease')
      $GitLabClient.MaxResponseContentBufferSize | Should -Be 1MB
      $Resilience2 = $HandlerField.GetValue($GitLabClient)
      $Resilience2.GetType().FullName | Should -BeExactly 'Dumplings.Networking.HttpResilienceHandler'
      $Resilience2.Options.AllowAutoRedirect | Should -BeTrue
      $Sockets2 = $Resilience2.InnerHandler
      $Sockets2.GetType().FullName | Should -BeExactly 'System.Net.Http.SocketsHttpHandler'
      $Sockets2.AllowAutoRedirect | Should -BeFalse
      $Sockets2.UseCookies | Should -BeTrue
    } finally {
      $Scope2.Dispose()
    }
  }

  It 'holds concurrency lease through bounded response body completion, rejects buffer overflow without retrying, and releases lease on async cancellation' {
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new([Dumplings.Networking.SystemNetworkClock]::new(), 25)
    $Gate = [Threading.ManualResetEventSlim]::new($false)
    $Started = [Threading.ManualResetEventSlim]::new($false)
    $Stub = [DumplingsTestStubHttpHandler]::new()
    $Stub.EnqueueResponse(200, $null, $null, $null, [DumplingsTestBlockedStreamContent]::new('body-one', $Gate, $Started))
    $Stub.EnqueueResponse(200, 'body-two', $null, $null, $null)

    $Client = New-DumplingsHttpClient -InnerHandler $Stub -Limiter $Limiter -PerHostMaxConcurrency 1 -MaxRetryCount 2 -RetryIntervalSec 0 -MaxResponseContentBufferSize 64
    try {
      $T1 = $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://stream.example.test/one'))
      $Started.Wait(5000) | Should -BeTrue

      # While T1 is still reading its body, active lease must be 1 and T2 must NOT reach the inner handler.
      $Snap = $Limiter.GetBucketSnapshot('http:host:stream.example.test')
      $Snap.ActiveLeases | Should -Be 1
      $T2 = $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://stream.example.test/two'))
      [Threading.Thread]::Sleep(100)
      $Stub.AsyncSendCalls | Should -Be 1
      $T2.IsCompleted | Should -BeFalse

      # Release T1 body -> both T1 and T2 complete cleanly, leaving 0 active leases.
      $Gate.Set()
      $R1 = $T1.GetAwaiter().GetResult()
      $R2 = $T2.GetAwaiter().GetResult()
      try {
        $R1.Content.ReadAsStringAsync().GetAwaiter().GetResult() | Should -BeExactly 'body-one'
        $R2.Content.ReadAsStringAsync().GetAwaiter().GetResult() | Should -BeExactly 'body-two'
      } finally {
        $R1.Dispose(); $R2.Dispose()
      }
      $Stub.AsyncSendCalls | Should -Be 2
      $Limiter.GetBucketSnapshot('http:host:stream.example.test').ActiveLeases | Should -Be 0

      # Oversized response (>64 bytes) fails immediately on attempt 1 without retrying (including pre-buffered content).
      $Stub.EnqueueResponse(200, ('x' * 200), $null, $null, $null)
      { $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://stream.example.test/huge')).GetAwaiter().GetResult() } |
        Should -Throw '*maximum buffer size*'
      $Stub.AsyncSendCalls | Should -Be 3
      $Limiter.GetBucketSnapshot('http:host:stream.example.test').ActiveLeases | Should -Be 0

      $PreBuffered = [Net.Http.StringContent]::new('y' * 200)
      $PreBuffered.LoadIntoBufferAsync().GetAwaiter().GetResult()
      $Stub.EnqueueResponse(200, $null, $null, $null, $PreBuffered)
      { $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://stream.example.test/prebuffered-huge')).GetAwaiter().GetResult() } |
        Should -Throw '*maximum buffer size*'
      $Stub.AsyncSendCalls | Should -Be 4
      $Limiter.GetBucketSnapshot('http:host:stream.example.test').ActiveLeases | Should -Be 0

      # Mid-flight async cancellation releases the lease cleanly.
      $Stub.EnqueueWaitForCancellation()
      $Cts = [Threading.CancellationTokenSource]::new(80)
      try {
        { $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://stream.example.test/cancel'), $Cts.Token).GetAwaiter().GetResult() } |
          Should -Throw
      } finally {
        $Cts.Dispose()
      }
      $Limiter.GetBucketSnapshot('http:host:stream.example.test').ActiveLeases | Should -Be 0
    } finally {
      $Client.Dispose()
      $Gate.Dispose()
      $Started.Dispose()
    }
  }

  It 'handles redirects at the admission boundary, publishes cooldown to the responding host only, and strips cross-origin Authorization' {
    $Fake = New-ThreadSafeFakeClock 0
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)
    $Stub = [DumplingsTestStubHttpHandler]::new()
    # Host A redirects cross-origin to Host B; Host B returns 429 Retry-After: 90.
    $Stub.EnqueueResponse(302, '', $null, 'https://host-b.example.test/dest', $null)
    $Stub.EnqueueResponse(429, 'limit', 90.0, $null, $null)

    $Client = New-DumplingsHttpClient -InnerHandler $Stub -Limiter $Limiter -AllowAutoRedirect $true -MaxRetryCount 1 -MaximumRetryDelaySeconds 30 -MaximumTotalRetryDelaySeconds 60
    try {
      $Req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://host-a.example.test/start')
      $Req.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', 'secret-redir-tok')
      $Caught = $false
      try {
        $null = $Client.SendAsync($Req).GetAwaiter().GetResult()
      } catch {
        $Caught = Test-NetworkRateLimitException -ErrorObject $_
      } finally {
        $Req.Dispose()
      }
      $Caught | Should -BeTrue

      # Host A must have 0 ms cooldown; Host B must have 90,000 ms cooldown!
      $Limiter.GetBucketSnapshot('http:host:host-a.example.test').CooldownRemainingMs | Should -Be 0
      $Limiter.GetBucketSnapshot('http:host:host-b.example.test').CooldownRemainingMs | Should -Be 90000
      # Cross-origin redirect must have stripped Authorization header!
      $Stub.SeenAuthHeaders[0] | Should -BeExactly 'Bearer secret-redir-tok'
      $Stub.SeenAuthHeaders[1] | Should -BeExactly ''

      # HTTPS -> HTTP downgrade redirect MUST be rejected without hitting the insecure target!
      $Stub.EnqueueResponse(302, '', $null, 'http://insecure.example.test/feed', $null)
      $DowngradeCallsBefore = $Stub.AsyncSendCalls
      { $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://secure.example.test/start')).GetAwaiter().GetResult() } |
        Should -Throw '*HTTPS-to-HTTP*'
      $Stub.AsyncSendCalls | Should -Be ($DowngradeCallsBefore + 1)

      # Relative redirect resolves against current URI and succeeds.
      $Stub.EnqueueResponse(302, '', $null, '/v2/feed', $null)
      $Stub.EnqueueResponse(200, 'v2-ok', $null, $null, $null)
      $RelResp = $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://rel.example.test/v1/feed')).GetAwaiter().GetResult()
      try {
        [int]$RelResp.StatusCode | Should -Be 200
        $RelResp.Content.ReadAsStringAsync().GetAwaiter().GetResult() | Should -BeExactly 'v2-ok'
      } finally { $RelResp.Dispose() }
      $Stub.SeenUris[$Stub.SeenUris.Count - 1] | Should -BeExactly 'https://rel.example.test/v2/feed'
    } finally {
      $Client.Dispose()
    }
  }

  It 'skips buffering for HEAD and 304, preserves terminal 429 cooldown on buffer overflow, honors sync body timeout, and isolates completion IPC errors from HTTP retries' {
    $Fake = New-ThreadSafeFakeClock 0
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Fake.Clock, 50)
    $Stub = [DumplingsTestStubHttpHandler]::new()

    # 1. Real SocketsHttpHandler HEAD 200 and GET 304 with Content-Length: 4000000 (> 64 byte buffer cap) and 0 body bytes
    #    MUST succeed under DEFAULT ResponseContentRead completion (GetAsync / SendAsync without ResponseHeadersRead)!
    $HeadTcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $HeadTcp.Start()
    $HeadPort = ([Net.IPEndPoint]$HeadTcp.LocalEndpoint).Port
    $HeadServerJob = Start-ThreadJob -ArgumentList $HeadTcp -ScriptBlock {
      param($TcpSrv)
      try {
        for ($i = 1; $i -le 3; $i++) {
          $Cli = $TcpSrv.AcceptTcpClient()
          try {
            $Ns = $Cli.GetStream()
            $Buf = New-Object byte[] 4096
            $null = $Ns.Read($Buf, 0, $Buf.Length)
            $RawResp = if ($i -eq 1) {
              "HTTP/1.1 200 OK`r`nContent-Length: 4000000`r`nETag: `"h1`"`r`nConnection: close`r`n`r`n"
            } elseif ($i -eq 2) {
              "HTTP/1.1 304 Not Modified`r`nContent-Length: 4000000`r`nETag: `"e304`"`r`nConnection: close`r`n`r`n"
            } else {
              $BigBody = 'B' * 200
              "HTTP/1.1 200 OK`r`nContent-Length: 200`r`nConnection: close`r`n`r`n${BigBody}"
            }
            $Out = [Text.Encoding]::ASCII.GetBytes($RawResp)
            $Ns.Write($Out, 0, $Out.Length)
            $Ns.Flush()
          } finally { $Cli.Close() }
        }
      } catch { $null = $_ }
    }
    $RealBodylessClient = New-DumplingsHttpClient -Limiter $Limiter -MaxRetryCount 0 -MaxResponseContentBufferSize 64
    try {
      # Default ResponseContentRead HEAD 200 with Content-Length: 4000000 succeeds.
      $HeadResp = $RealBodylessClient.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Head, "http://127.0.0.1:${HeadPort}/file")).GetAwaiter().GetResult()
      try {
        [int]$HeadResp.StatusCode | Should -Be 200
        $HeadResp.Content.Headers.ContentLength | Should -Be 4000000
      } finally { $HeadResp.Dispose() }

      # Default GetAsync() (ResponseContentRead) GET 304 with Content-Length: 4000000 succeeds!
      $NotModResp = $RealBodylessClient.GetAsync("http://127.0.0.1:${HeadPort}/feed").GetAwaiter().GetResult()
      try {
        [int]$NotModResp.StatusCode | Should -Be 304
        $NotModResp.Headers.ETag.Tag | Should -BeExactly '"e304"'
        # SocketsHttpHandler Content-Length on 304 EmptyContent varies across .NET runtimes (4000000, 0, or $null).
        $NotModResp.Content.Headers.ContentLength | Should -BeIn @($null, 0L, 4000000L)
      } finally { $NotModResp.Dispose() }

      # Oversized genuine GET 200 body (> 64 bytes) MUST still be rejected!
      { $RealBodylessClient.GetAsync("http://127.0.0.1:${HeadPort}/big").GetAwaiter().GetResult() } |
        Should -Throw '*maximum buffer size*'
    } finally {
      $RealBodylessClient.Dispose()
      try { $HeadTcp.Stop() } catch {}
      $null = $HeadServerJob | Wait-Job -Timeout 5
      try { $HeadServerJob | Remove-Job -Force } catch {}
    }

    # 2. Terminal 429 (MaxRetryCount = 0) with Retry-After: 90 and oversized body (> 64 bytes) MUST still publish 90s cooldown!
    $Stub.EnqueueResponse(429, ('z' * 200), 90.0, $null, $null)
    $Client = New-DumplingsHttpClient -InnerHandler $Stub -Limiter $Limiter -MaxRetryCount 0 -MaxResponseContentBufferSize 64
    try {
      { $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, 'https://overflow429.example.test/feed')).GetAwaiter().GetResult() } |
        Should -Throw '*maximum buffer size*'
      $Snap429 = $Limiter.GetBucketSnapshot('http:host:overflow429.example.test')
      $Snap429.ActiveLeases | Should -Be 0
      $Snap429.CooldownRemainingMs | Should -Be 90000
    } finally {
      $Client.Dispose()
    }

    # 3. Synchronous Send() against a stalled partial-body loopback TCP server (headers + 1 byte written BEFORE stalling)
    #    honors HttpClient.Timeout promptly with a timeout/cancellation exception and releases its lease on Windows & Linux.
    $SlowTcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $SlowTcp.Start()
    $Port = ([Net.IPEndPoint]$SlowTcp.LocalEndpoint).Port
    $Prefix = "http://127.0.0.1:${Port}/"
    $SlowJob = Start-ThreadJob -ArgumentList $SlowTcp -ScriptBlock {
      param($Srv)
      try {
        $Cli = $Srv.AcceptTcpClient()
        try {
          $Ns = $Cli.GetStream()
          $Buf = New-Object byte[] 4096
          $null = $Ns.Read($Buf, 0, $Buf.Length)
          $Head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 10`r`nConnection: close`r`n`r`nX")
          $Ns.Write($Head, 0, $Head.Length)
          $Ns.Flush()
          [Threading.Thread]::Sleep(2500)
          $Rest = [Text.Encoding]::ASCII.GetBytes('123456789')
          $Ns.Write($Rest, 0, $Rest.Length)
          $Ns.Flush()
        } finally { $Cli.Close() }
      } catch { $null = $_ }
    }
    $RealLimiter = [Dumplings.Networking.NetworkRateLimiter]::new([Dumplings.Networking.SystemNetworkClock]::new(), 25)
    $SyncClient = New-DumplingsHttpClient -Limiter $RealLimiter -TimeoutSeconds 1 -MaxRetryCount 0
    try {
      $Sw = [Diagnostics.Stopwatch]::StartNew()
      $SyncErr = $null
      try {
        $null = $SyncClient.Send([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, "${Prefix}stalled"))
      } catch {
        $SyncErr = $_
      }
      $Sw.Stop()
      $SyncErr | Should -Not -BeNullOrEmpty
      ($SyncErr.Exception -is [OperationCanceledException] -or $SyncErr.Exception.InnerException -is [OperationCanceledException] -or $SyncErr.Exception.Message -match 'timed out|canceled|cancelled') | Should -BeTrue
      $Sw.ElapsedMilliseconds | Should -BeLessThan 1900
      $RealLimiter.GetBucketSnapshot("http:host:127.0.0.1:${Port}").ActiveLeases | Should -Be 0
    } finally {
      $SyncClient.Dispose()
      try { $SlowTcp.Stop() } catch {}
      try { $SlowJob | Remove-Job -Force } catch {}
    }

    # 4. Coordinator completion failure after HTTP 200 must NOT replay the HTTP request!
    $CoreRootComp = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../../../Core'))
    Import-Module (Join-Path $CoreRootComp 'Libraries/CoordinatorRpc.psm1') -Force -ErrorAction Stop
    $CompBroker = New-DumplingsCoordinatorRpcBroker
    $CompBroker.Handlers['network.ratelimit.try-acquire'] = {
      param($P)
      return @{ Granted = $true; LeaseId = 'comp-lease-1'; ExpiresAtMonotonicMs = 999999L; RetryAfterMs = 0L; OtherDelayMs = 0L; BlockingBucketId = $null; IsCooldown = $false; CooldownRemainingMs = 0L; IsWorkerRevoked = $false }
    }
    $CompBroker.Handlers['network.ratelimit.complete-attempt'] = {
      param($P)
      throw 'Simulated coordinator completion failure'
    }
    $CompTcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $CompTcp.Start()
    $CompPort = ([Net.IPEndPoint]$CompTcp.LocalEndpoint).Port
    $CompTcp.Stop()
    $CompPrefix = "http://127.0.0.1:${CompPort}/"
    $CompListener = [Net.HttpListener]::new()
    $CompListener.Prefixes.Add($CompPrefix)
    $CompListener.Start()
    $CompHttpJob = Start-ThreadJob -ArgumentList $CompListener -ScriptBlock {
      param($L)
      $Hits = 0
      try {
        while ($L.IsListening) {
          $Ctx = $L.GetContext()
          $Hits++
          $Resp = $Ctx.Response
          $Resp.StatusCode = 200
          $Bytes = [Text.Encoding]::UTF8.GetBytes('ok-once')
          $Resp.ContentLength64 = $Bytes.Length
          $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
          $Resp.OutputStream.Close()
        }
      } catch { $null = $_ }
      return $Hits
    }
    $CompBackend = [Dumplings.Networking.CoordinatorPipeAdmissionBackend]::new($CompBroker.PipeName, $CompBroker.AuthToken, 5000)
    $CompClient = New-DumplingsHttpClient -AdmissionBackend $CompBackend -MaxRetryCount 2 -RetryIntervalSec 0
    try {
      $CompTask = $CompClient.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, "${CompPrefix}once"))
      $CompDeadline = [DateTime]::UtcNow.AddSeconds(10)
      while (-not $CompTask.IsCompleted -and [DateTime]::UtcNow -lt $CompDeadline) {
        $null = Invoke-DumplingsCoordinatorRpcDrain -Broker $CompBroker
        $null = $CompBroker.Server.WaitForRequest(25)
      }
      { $CompTask.GetAwaiter().GetResult() } | Should -Throw '*Simulated coordinator completion failure*'
      $CompListener.Stop()
      $null = $CompHttpJob | Wait-Job -Timeout 5
      [int]($CompHttpJob | Receive-Job) | Should -Be 1
    } finally {
      $CompClient.Dispose()
      try { $CompListener.Stop(); $CompListener.Close() } catch {}
      try { $CompHttpJob | Remove-Job -Force } catch {}
      try { $CompBroker.Server.Dispose() } catch {}
    }
  }

  It 'enforces shared Coordinator IPC admission and 429 cooldown across two separate child processes for New-DumplingsHttpClient' {
    $CoreRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../../../Core'))
    Import-Module (Join-Path $CoreRoot 'Libraries/Framework.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/PluginRuntime.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/CoordinatorRpc.psm1') -Force -ErrorAction Stop
    $Broker = New-DumplingsCoordinatorRpcBroker
    $RuntimePath = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../Runtime.ps1')).ProviderPath
    $Def = & $RuntimePath

    $Hooks = [Collections.Generic.Dictionary[string, Collections.Generic.List[scriptblock]]]::new([StringComparer]::OrdinalIgnoreCase)
    $Cleanups = [Collections.Generic.List[scriptblock]]::new()
    $MockContext = [pscustomobject]@{ Id = 'test-two-proc-ipc'; IsTaskScope = $false; Items = @{} }
    $MockContext | Add-Member -MemberType ScriptMethod -Name On -Value {
      param([string]$EventName, [scriptblock]$Handler)
      if (-not $Hooks.ContainsKey($EventName)) { $Hooks[$EventName] = [Collections.Generic.List[scriptblock]]::new() }
      $Hooks[$EventName].Add($Handler)
    }.GetNewClosure() -Force
    $MockContext | Add-Member -MemberType ScriptMethod -Name Effect -Value {
      param([scriptblock]$Setup)
      $Dispose = & $Setup $MockContext
      if ($Dispose -is [scriptblock]) { $Cleanups.Add($Dispose) }
    }.GetNewClosure() -Force

    $Storage = [hashtable]::Synchronized(@{})
    $Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../Defaults.psd1')

    # Local HTTP server returning 429 Retry-After: 90 on first call.
    $Tcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $Tcp.Start()
    $Port = ([Net.IPEndPoint]$Tcp.LocalEndpoint).Port
    $Tcp.Stop()
    $Prefix = "http://127.0.0.1:${Port}/"
    $Listener = [Net.HttpListener]::new()
    $Listener.Prefixes.Add($Prefix)
    $Listener.Start()

    $HttpJob = Start-ThreadJob -ArgumentList $Listener -ScriptBlock {
      param($L)
      $Hits = 0
      try {
        while ($L.IsListening) {
          $Ctx = $L.GetContext()
          $Hits++
          $Resp = $Ctx.Response
          $Resp.StatusCode = 429
          $Resp.Headers.Add('Retry-After', '90')
          $Bytes = [Text.Encoding]::UTF8.GetBytes('rate limited')
          $Resp.ContentLength64 = $Bytes.Length
          $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
          $Resp.OutputStream.Close()
        }
      } catch {
        $null = $_
      }
      return $Hits
    }

    try {
      & $Def.Apply $MockContext $Defaults
      foreach ($H in $Hooks['runner:starting']) { & $H @{ Storage = $Storage; CoordinatorRpc = $Broker } }

      # 0. Cancellation-before-drain on CoordinatorPipeAdmissionBackend must NOT orphan a granted lease!
      $PipeBackend = [Dumplings.Networking.CoordinatorPipeAdmissionBackend]::new($Broker.PipeName, $Broker.AuthToken, 15000)
      $CancelBuckets = [Dumplings.Networking.NetworkBucketRequest[]]@([Dumplings.Networking.NetworkBucketRequest]::new(
          'http:host:cancel-ipc.example.test',
          [Dumplings.Networking.NetworkBucketPolicy]::new(1, 0, [Dumplings.Networking.NetworkSpacingMode]::CompletionToStart, 0, 0)
        ))
      $CancelCts = [Threading.CancellationTokenSource]::new()
      $CancelTask = $PipeBackend.TryAcquireAsync($CancelBuckets, 'cancel-worker', 60000L, $CancelCts.Token)
      $Broker.Server.WaitForRequest(5000) | Should -BeTrue
      # Cancel AFTER the try-acquire request is already queued on the Coordinator!
      $CancelCts.Cancel()
      # Drain the grant, then drain the automatic immediate release from the cancelled client.
      $DrainUntil = [DateTime]::UtcNow.AddSeconds(5)
      while (-not $CancelTask.IsCompleted -and [DateTime]::UtcNow -lt $DrainUntil) {
        $null = Invoke-DumplingsCoordinatorRpcDrain -Broker $Broker
        $null = $Broker.Server.WaitForRequest(25)
      }
      $null = Invoke-DumplingsCoordinatorRpcDrain -Broker $Broker
      $CancelTask.IsCanceled | Should -BeTrue
      $CancelCts.Dispose()
      $CoordLimiter = Get-NetworkRateLimiter -Storage $Storage -ExistingOnly
      $CoordLimiter.GetBucketSnapshot('http:host:cancel-ipc.example.test').ActiveLeases | Should -Be 0

      $WorkerScript = {
        param($Core, $HttpMod, $Pipe, $Url, $WorkerId)
        $env:DUMPLINGS_WORKER_INSTANCE_ID = $WorkerId
        $Tok = $env:DUMPLINGS_TEST_RPC_TOKEN
        Import-Module (Join-Path $Core 'Libraries/CoordinatorRpc.psm1') -Force -ErrorAction Stop
        Import-Module $HttpMod -Force -ErrorAction Stop
        Set-DumplingsCoordinatorRpcClient -PipeName $Pipe -AuthToken $Tok
        $Client = New-DumplingsHttpClient -MaxRetryCount 1 -MaximumRetryDelaySeconds 10 -MaximumTotalRetryDelaySeconds 20 -PerHostMaxConcurrency 1
        $HandlerField = [Net.Http.HttpMessageInvoker].GetField('_handler', [Reflection.BindingFlags]'Instance,NonPublic')
        $BackendName = $HandlerField.GetValue($Client).Backend.GetType().FullName
        try {
          $null = $Client.SendAsync([Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $Url)).GetAwaiter().GetResult()
          return "OK|$BackendName"
        } catch {
          $IsRl = Test-NetworkRateLimitException -ErrorObject $_
          return "ERR|$IsRl|$BackendName|$($_.Exception.Message)"
        } finally {
          $Client.Dispose()
        }
      }

      # Spawn Process 1 & Process 2 CONCURRENTLY with AuthToken passed via private environment variable (never command-line args!).
      # With PerHostMaxConcurrency=1, Process 1 acquires the host lease, receives HTTP 429 Retry-After: 90, publishes cooldown,
      # and Process 2 fails fast from Coordinator cooldown WITHOUT hitting the HTTP server!
      $ArgScript1 = "& { $($WorkerScript.ToString()) } '$($CoreRoot.Replace("'","''"))' '$($Script:HttpModulePath.Replace("'","''"))' '$($Broker.PipeName)' '${Prefix}p1' 'proc-worker-1'"
      $ArgScript2 = "& { $($WorkerScript.ToString()) } '$($CoreRoot.Replace("'","''"))' '$($Script:HttpModulePath.Replace("'","''"))' '$($Broker.PipeName)' '${Prefix}p2' 'proc-worker-2'"
      $P1 = [Diagnostics.Process]::new()
      $P1.StartInfo.FileName = (Get-Process -Id $PID).Path
      $P1.StartInfo.ArgumentList.Add('-NoProfile')
      $P1.StartInfo.ArgumentList.Add('-Command')
      $P1.StartInfo.ArgumentList.Add($ArgScript1)
      $P1.StartInfo.Environment['DUMPLINGS_TEST_RPC_TOKEN'] = $Broker.AuthToken
      $P1.StartInfo.RedirectStandardOutput = $true
      $P1.StartInfo.RedirectStandardError = $true
      $P1.StartInfo.UseShellExecute = $false

      $P2 = [Diagnostics.Process]::new()
      $P2.StartInfo.FileName = (Get-Process -Id $PID).Path
      $P2.StartInfo.ArgumentList.Add('-NoProfile')
      $P2.StartInfo.ArgumentList.Add('-Command')
      $P2.StartInfo.ArgumentList.Add($ArgScript2)
      $P2.StartInfo.Environment['DUMPLINGS_TEST_RPC_TOKEN'] = $Broker.AuthToken
      $P2.StartInfo.RedirectStandardOutput = $true
      $P2.StartInfo.RedirectStandardError = $true
      $P2.StartInfo.UseShellExecute = $false

      $null = $P1.Start()
      $null = $P2.Start()
      $Out1Task = $P1.StandardOutput.ReadToEndAsync()
      $Out2Task = $P2.StandardOutput.ReadToEndAsync()
      $Deadline = [DateTime]::UtcNow.AddSeconds(30)
      while ((-not $P1.HasExited -or -not $P2.HasExited) -and [DateTime]::UtcNow -lt $Deadline) {
        $null = Invoke-DumplingsCoordinatorRpcDrain -Broker $Broker
        $null = $Broker.Server.WaitForRequest(50)
      }
      $null = Invoke-DumplingsCoordinatorRpcDrain -Broker $Broker
      $P1.WaitForExit(5000) | Should -BeTrue
      $P2.WaitForExit(5000) | Should -BeTrue
      $Out1 = $Out1Task.GetAwaiter().GetResult().Trim()
      $Out2 = $Out2Task.GetAwaiter().GetResult().Trim()
      $Out1 | Should -Match '^ERR\|True\|Dumplings\.Networking\.CoordinatorPipeAdmissionBackend\|'
      $Out2 | Should -Match '^ERR\|True\|Dumplings\.Networking\.CoordinatorPipeAdmissionBackend\|'
      # One of the two concurrent processes hits the 429 and publishes cooldown; the other fails fast from Coordinator cooldown!
      $Listener.Stop()
      $null = $HttpJob | Wait-Job -Timeout 5
      $TotalHits = [int]($HttpJob | Receive-Job)
      $TotalHits | Should -Be 1
    } finally {
      try { $Listener.Stop(); $Listener.Close() } catch {}
      try { $HttpJob | Remove-Job -Force } catch {}
      try { $Broker.Server.Dispose() } catch {}
      foreach ($Cleanup in $Cleanups) { & $Cleanup $MockContext }
    }
  }
}
