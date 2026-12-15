# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

$Script:NetworkRateLimiterStorageKey = '__DumplingsNetworkRateLimiter'
$Script:NetworkRevokedWorkersStorageKey = '__DumplingsNetworkRevokedWorkers'
$Script:StandaloneNetworkRateLimiter = $null
$Script:StandaloneRevokedWorkers = [Collections.Concurrent.ConcurrentDictionary[string, byte]]::new([StringComparer]::Ordinal)
$Script:FallbackWorkerInstanceId = [guid]::NewGuid().ToString('N')
$Script:NetworkHttpAssemblyLoaded = $false
$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')

function Import-NetworkHttpAssembly {
  <#
  .SYNOPSIS
    Load the managed Dumplings.Networking rate limiter and retry-after parser once across runspaces.
  #>
  param ()

  if ($Script:NetworkHttpAssemblyLoaded) { return }

  $RequiredTypes = @(
    'Dumplings.Networking.INetworkClock'
    'Dumplings.Networking.SystemNetworkClock'
    'Dumplings.Networking.DelegateNetworkClock'
    'Dumplings.Networking.NetworkSpacingMode'
    'Dumplings.Networking.NetworkBucketPolicy'
    'Dumplings.Networking.NetworkBucketRequest'
    'Dumplings.Networking.NetworkLeaseResult'
    'Dumplings.Networking.NetworkBucketSnapshot'
    'Dumplings.Networking.NetworkRateLimitException'
    'Dumplings.Networking.RetryAfterParser'
    'Dumplings.Networking.NetworkRateLimiter'
  )

  $AllLoaded = $true
  foreach ($TypeName in $RequiredTypes) {
    if (-not ([System.Management.Automation.PSTypeName]$TypeName).Type) {
      $AllLoaded = $false
      break
    }
  }
  if ($AllLoaded) {
    $Script:NetworkHttpAssemblyLoaded = $true
    return
  }

  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/Http/NetworkRateLimiter.cs') -ErrorAction Stop).FullName
  if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name 'Dumplings.NetworkHttp' -Path @($SourcePath) -RequiredType $RequiredTypes
    $Script:NetworkHttpAssemblyLoaded = $true
    return
  }

  $Mutex = [Threading.Mutex]::new($false, 'Local\Dumplings-NetworkHttp-Loader')
  $HasLock = $false
  try {
    try { $HasLock = $Mutex.WaitOne([timespan]::FromMinutes(2)) } catch [Threading.AbandonedMutexException] { $HasLock = $true }
    if (-not $HasLock) { throw 'Timed out while loading the Dumplings.Networking managed assembly.' }
    if (-not ([System.Management.Automation.PSTypeName]'Dumplings.Networking.NetworkRateLimiter').Type) {
      Add-Type -LiteralPath $SourcePath -ErrorAction Stop
    }
    $Script:NetworkHttpAssemblyLoaded = $true
  } finally {
    if ($HasLock) { $Mutex.ReleaseMutex() }
    $Mutex.Dispose()
  }
}

function Get-NetworkWorkerInstanceId {
  <#
  .SYNOPSIS
    Return the unique instance identifier for the current worker process or runspace.
  #>
  [OutputType([string])]
  param ()

  if (-not [string]::IsNullOrWhiteSpace($Env:DUMPLINGS_WORKER_INSTANCE_ID)) {
    return $Env:DUMPLINGS_WORKER_INSTANCE_ID
  }
  return $Script:FallbackWorkerInstanceId
}

function Get-NetworkHttpConfiguration {
  <#
  .SYNOPSIS
    Return the active Network.Http plugin configuration.
  #>
  [OutputType([Collections.IDictionary])]
  param ()

  return $Script:DumplingsPluginConfiguration
}

function Get-NetworkHttpPolicy {
  <#
  .SYNOPSIS
    Resolve a named Network.Http bucket policy from plugin configuration.
  #>
  [OutputType([hashtable])]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Name
  )

  $Config = $Script:DumplingsPluginConfiguration
  $DefaultMaxDelay = if ($Config -and $null -ne $Config['MaximumRetryDelaySeconds']) { [int]$Config['MaximumRetryDelaySeconds'] } else { 60 }
  $DefaultMaxTotal = if ($Config -and $null -ne $Config['MaximumTotalRetryDelaySeconds']) { [int]$Config['MaximumTotalRetryDelaySeconds'] } else { 120 }

  $Raw = $null
  if ($Config -and $Config['Policies'] -is [Collections.IDictionary] -and $Config['Policies'].Contains($Name)) {
    $Raw = $Config['Policies'][$Name]
  }

  $MaxConcurrency = if ($Raw -and $null -ne $Raw['MaxConcurrency']) { [int]$Raw['MaxConcurrency'] } else { 0 }
  $MinIntervalSeconds = if ($Raw -and $null -ne $Raw['MinimumIntervalSeconds']) { [double]$Raw['MinimumIntervalSeconds'] } else { 0.0 }
  $SpacingMode = if ($Raw -and -not [string]::IsNullOrWhiteSpace([string]$Raw['SpacingMode'])) { [string]$Raw['SpacingMode'] } else { 'CompletionToStart' }
  $MaxRequestsPerWindow = if ($Raw -and $null -ne $Raw['MaxRequestsPerWindow']) { [int]$Raw['MaxRequestsPerWindow'] } else { 0 }
  $WindowSeconds = if ($Raw -and $null -ne $Raw['WindowSeconds']) { [double]$Raw['WindowSeconds'] } else { 0.0 }
  $HasMaxRetry = $Raw -and $null -ne $Raw['MaximumRetryDelaySeconds']
  $HasMaxTotal = $Raw -and $null -ne $Raw['MaximumTotalRetryDelaySeconds']
  $MaxRetryDelay = if ($HasMaxRetry) { [int]$Raw['MaximumRetryDelaySeconds'] } else { $DefaultMaxDelay }
  $MaxTotalDelay = if ($HasMaxTotal) { [int]$Raw['MaximumTotalRetryDelaySeconds'] } else { $DefaultMaxTotal }

  return @{
    Name                             = $Name
    MaxConcurrency                   = $MaxConcurrency
    MinimumIntervalSeconds           = $MinIntervalSeconds
    SpacingMode                      = $SpacingMode
    MaxRequestsPerWindow             = $MaxRequestsPerWindow
    WindowSeconds                    = $WindowSeconds
    MaximumRetryDelaySeconds         = $MaxRetryDelay
    MaximumTotalRetryDelaySeconds    = $MaxTotalDelay
    ExplicitMaximumRetryDelaySeconds = if ($HasMaxRetry) { [int]$Raw['MaximumRetryDelaySeconds'] } else { $null }
    ExplicitMaximumTotalRetryDelay   = if ($HasMaxTotal) { [int]$Raw['MaximumTotalRetryDelaySeconds'] } else { $null }
  }
}

function ConvertTo-NetworkBucketRequest {
  param (
    [Parameter(Mandatory)]$Spec
  )

  Import-NetworkHttpAssembly
  if ($Spec.GetType().FullName -ceq 'Dumplings.Networking.NetworkBucketRequest') {
    return $Spec
  }

  $BucketId = [string]$Spec['BucketId']
  $MaxConcurrency = if ($null -ne $Spec['MaxConcurrency']) { [int]$Spec['MaxConcurrency'] } else { 0 }
  $MinIntervalMs = if ($null -ne $Spec['MinimumIntervalMs']) {
    [long]$Spec['MinimumIntervalMs']
  } elseif ($null -ne $Spec['MinimumIntervalSeconds']) {
    [long][Math]::Ceiling([double]$Spec['MinimumIntervalSeconds'] * 1000.0)
  } else {
    0L
  }
  $SpacingModeName = if (-not [string]::IsNullOrWhiteSpace([string]$Spec['SpacingMode'])) { [string]$Spec['SpacingMode'] } else { 'CompletionToStart' }
  $SpacingMode = [Dumplings.Networking.NetworkSpacingMode]$SpacingModeName
  $MaxReq = if ($null -ne $Spec['MaxRequestsPerWindow']) { [int]$Spec['MaxRequestsPerWindow'] } else { 0 }
  $WindowMs = if ($null -ne $Spec['WindowMs']) {
    [long]$Spec['WindowMs']
  } elseif ($null -ne $Spec['WindowSeconds']) {
    [long][Math]::Ceiling([double]$Spec['WindowSeconds'] * 1000.0)
  } else {
    0L
  }

  $Policy = [Dumplings.Networking.NetworkBucketPolicy]::new($MaxConcurrency, $MinIntervalMs, $SpacingMode, $MaxReq, $WindowMs)
  return [Dumplings.Networking.NetworkBucketRequest]::new($BucketId, $Policy)
}

function ConvertTo-NetworkBucketRpcPayload {
  param ([Parameter(Mandatory)][object[]]$Requests)

  $Items = [Collections.Generic.List[hashtable]]::new($Requests.Length)
  foreach ($Req in $Requests) {
    $Items.Add(@{
        BucketId             = $Req.BucketId
        MaxConcurrency       = $Req.Policy.MaxConcurrency
        MinimumIntervalMs    = $Req.Policy.MinimumIntervalMs
        SpacingMode          = [string]$Req.Policy.SpacingMode
        MaxRequestsPerWindow = $Req.Policy.MaxRequestsPerWindow
        WindowMs             = $Req.Policy.WindowMs
      })
  }
  return $Items.ToArray()
}

function Get-NetworkRateLimiter {
  <#
  .SYNOPSIS
    Get or idempotently initialize the runner-wide NetworkRateLimiter (or standalone fallback).
  #>
  param (
    [Collections.IDictionary]$Storage,
    [switch]$ExistingOnly
  )

  if (-not $PSBoundParameters.ContainsKey('Storage')) {
    $StorageVar = Get-Variable -Name DumplingsStorage -Scope Global -ErrorAction Ignore
    $Storage = if ($StorageVar) { $StorageVar.Value } else { $null }
  }

  $PollMs = if ($Script:DumplingsPluginConfiguration -and $null -ne $Script:DumplingsPluginConfiguration['DefaultPollIntervalMs']) {
    [long]$Script:DumplingsPluginConfiguration['DefaultPollIntervalMs']
  } else {
    100L
  }

  if ($Storage -is [hashtable] -and $Storage.IsSynchronized) {
    [Threading.Monitor]::Enter($Storage.SyncRoot)
    try {
      if (-not $Storage.ContainsKey($Script:NetworkRateLimiterStorageKey)) {
        if ($ExistingOnly) { return $null }
        Import-NetworkHttpAssembly
        $Created = [Dumplings.Networking.NetworkRateLimiter]::new(
          [Dumplings.Networking.SystemNetworkClock]::new(),
          $PollMs
        )
        if ($Storage.ContainsKey($Script:NetworkRevokedWorkersStorageKey)) {
          $RevokedMap = $Storage[$Script:NetworkRevokedWorkersStorageKey]
          if ($RevokedMap -is [Collections.IDictionary]) {
            foreach ($RevokedId in @($RevokedMap.Keys)) {
              $null = $Created.ReclaimWorker([string]$RevokedId)
            }
          }
        }
        $Storage[$Script:NetworkRateLimiterStorageKey] = $Created
      }
      return $Storage[$Script:NetworkRateLimiterStorageKey]
    } finally {
      [Threading.Monitor]::Exit($Storage.SyncRoot)
    }
  }

  if ($ExistingOnly -and $null -eq $Script:StandaloneNetworkRateLimiter) { return $null }
  if ($null -eq $Script:StandaloneNetworkRateLimiter) {
    Import-NetworkHttpAssembly
    $Created = [Dumplings.Networking.NetworkRateLimiter]::new(
      [Dumplings.Networking.SystemNetworkClock]::new(),
      $PollMs
    )
    foreach ($RevokedId in @($Script:StandaloneRevokedWorkers.Keys)) {
      $null = $Created.ReclaimWorker([string]$RevokedId)
    }
    $Script:StandaloneNetworkRateLimiter = $Created
  }
  return $Script:StandaloneNetworkRateLimiter
}

function Get-NetworkRateLimitBucketId {
  <#
  .SYNOPSIS
    Compute an opaque bucket identifier by hashing sensitive components with SHA-256.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Scope,
    [Parameter(Mandatory)][string[]]$Component,
    [string]$Suffix
  )

  $Canonical = $Scope + "`0" + ($Component -join "`0")
  $HashBytes = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Canonical))
  $Hex = [Convert]::ToHexString($HashBytes).ToLowerInvariant()
  if ([string]::IsNullOrWhiteSpace($Suffix)) {
    return "${Scope}:${Hex}"
  }
  return "${Scope}:${Hex}:${Suffix}"
}

function Test-NetworkRetryDelayBudget {
  <#
  .SYNOPSIS
    Check whether a requested retry delay fits within per-retry and cumulative budgets.
  #>
  [OutputType([bool])]
  param (
    [double]$DelaySeconds,
    [double]$UsedSeconds,
    [double]$MaximumSeconds,
    [double]$MaximumTotalSeconds
  )

  Import-NetworkHttpAssembly
  return [Dumplings.Networking.RetryAfterParser]::TestRetryDelayBudget(
    $DelaySeconds,
    $UsedSeconds,
    $MaximumSeconds,
    $MaximumTotalSeconds
  )
}

function Resolve-HttpRetryAfterSeconds {
  <#
  .SYNOPSIS
    Parse an HTTP Retry-After header value (delta-seconds or HTTP-date) into nonnegative seconds.
  #>
  [OutputType([Nullable[double]])]
  param (
    [AllowNull()][AllowEmptyString()][string]$HeaderValue,
    [datetimeoffset]$UtcNow = [datetimeoffset]::UtcNow
  )

  Import-NetworkHttpAssembly
  return [Dumplings.Networking.RetryAfterParser]::TryParseRetryAfterSeconds($HeaderValue, $UtcNow)
}

function Resolve-HttpRateLimitResetSeconds {
  <#
  .SYNOPSIS
    Parse a Unix epoch x-ratelimit-reset header value into nonnegative remaining seconds.
  #>
  [OutputType([Nullable[double]])]
  param (
    [AllowNull()][AllowEmptyString()][string]$HeaderValue,
    [datetimeoffset]$UtcNow = [datetimeoffset]::UtcNow
  )

  Import-NetworkHttpAssembly
  return [Dumplings.Networking.RetryAfterParser]::TryParseUnixResetSeconds($HeaderValue, $UtcNow)
}

function Test-UseNetworkCoordinatorRpc {
  param ([AllowNull()]$ExplicitLimiter)

  if ($null -ne $ExplicitLimiter) { return $false }
  return [bool]((Get-Command -Name 'Test-DumplingsCoordinatorRpc' -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc))
}

function Wait-NetworkDelay {
  param (
    [long]$Milliseconds,
    [AllowNull()]$Clock,
    [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
  )

  if ($CancellationToken.IsCancellationRequested) {
    throw [OperationCanceledException]::new($CancellationToken)
  }
  if ($Milliseconds -le 0) {
    return
  }
  $Delay = [timespan]::FromMilliseconds($Milliseconds)
  if ($null -ne $Clock) {
    try {
      $Clock.Wait($Delay, $CancellationToken)
    } catch [Management.Automation.MethodInvocationException] {
      if ($_.Exception.InnerException -is [OperationCanceledException]) {
        throw $_.Exception.InnerException
      }
      throw
    }
    return
  }
  if ($CancellationToken.WaitHandle.WaitOne($Delay) -or $CancellationToken.IsCancellationRequested) {
    throw [OperationCanceledException]::new($CancellationToken)
  }
}

function Invoke-NetworkCoordinatorRpc {
  param (
    [Parameter(Mandatory)][string]$Method,
    [Parameter(Mandatory)][hashtable]$Params
  )

  try {
    return Invoke-DumplingsCoordinatorRpc -Method $Method -Params $Params
  } catch {
    if ($_.Exception.Message -like "*Unknown coordinator RPC method '${Method}'*") {
      throw [InvalidOperationException]::new(
        "Coordinator RPC method '${Method}' is not registered. Include '- id: Network.Http' (name: Network.Http) in the preset when using Process worker isolation with rate-limited HTTP plugins.",
        $_.Exception
      )
    }
    throw
  }
}

function Request-NetworkRateLimitLease {
  <#
  .SYNOPSIS
    Atomically acquire a multi-bucket network rate-limit lease with cancellable waiting and hard cooldown caps.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][object[]]$Buckets,
    [int]$MaximumRetryDelaySeconds = -1,
    [int]$MaximumTotalRetryDelaySeconds = -1,
    [double]$UsedCooldownSeconds = 0.0,
    [int]$LeaseDurationSeconds = -1,
    [string]$WorkerInstanceId,
    [AllowNull()]$Limiter,
    [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
  )

  Import-NetworkHttpAssembly

  $Config = $Script:DumplingsPluginConfiguration
  if ($MaximumRetryDelaySeconds -lt 0) {
    $MaximumRetryDelaySeconds = if ($Config -and $null -ne $Config['MaximumRetryDelaySeconds']) { [int]$Config['MaximumRetryDelaySeconds'] } else { 60 }
  }
  if ($MaximumTotalRetryDelaySeconds -lt 0) {
    $MaximumTotalRetryDelaySeconds = if ($Config -and $null -ne $Config['MaximumTotalRetryDelaySeconds']) { [int]$Config['MaximumTotalRetryDelaySeconds'] } else { 120 }
  }
  if ($LeaseDurationSeconds -le 0) {
    $LeaseDurationSeconds = if ($Config -and $null -ne $Config['LeaseDurationSeconds']) { [int]$Config['LeaseDurationSeconds'] } else { 180 }
  }
  if ([string]::IsNullOrWhiteSpace($WorkerInstanceId)) {
    $WorkerInstanceId = Get-NetworkWorkerInstanceId
  }

  $TypedRequests = [Dumplings.Networking.NetworkBucketRequest[]]@($Buckets | ForEach-Object { ConvertTo-NetworkBucketRequest -Spec $_ })
  $UseRpc = Test-UseNetworkCoordinatorRpc -ExplicitLimiter $Limiter
  $ActiveLimiter = if ($UseRpc) { $null } else { $Limiter ?? (Get-NetworkRateLimiter) }
  $Clock = if ($null -ne $ActiveLimiter) { $ActiveLimiter.Clock } else { $null }
  $RpcBuckets = if ($UseRpc) { ConvertTo-NetworkBucketRpcPayload -Requests $TypedRequests } else { $null }
  $LeaseDurationMs = [long]$LeaseDurationSeconds * 1000L

  $CumulativeCooldownSec = [Math]::Max(0.0, $UsedCooldownSeconds)
  $LocalCooldownWaitedSec = 0.0
  while ($true) {
    if ($CancellationToken.IsCancellationRequested) {
      throw [OperationCanceledException]::new($CancellationToken)
    }

    if ($UseRpc) {
      # Never silently fall back to a process-local limiter when Coordinator RPC is bound.
      $RpcResult = Invoke-NetworkCoordinatorRpc -Method 'network.ratelimit.try-acquire' -Params @{
        Buckets          = $RpcBuckets
        WorkerInstanceId = $WorkerInstanceId
        LeaseDurationMs  = $LeaseDurationMs
      }
      if ([bool]$RpcResult['IsWorkerRevoked']) {
        throw [OperationCanceledException]::new("Worker instance '${WorkerInstanceId}' was reclaimed and can no longer acquire network rate-limit leases.")
      }
      $Granted = [bool]$RpcResult['Granted']
      if ($Granted) {
        return [pscustomobject]@{
          LeaseId                = [string]$RpcResult['LeaseId']
          WorkerInstanceId       = $WorkerInstanceId
          UsedRpc                = $true
          Limiter                = $null
          WaitedCooldownSec      = $LocalCooldownWaitedSec
          TotalCooldownWaitedSec = $CumulativeCooldownSec
        }
      }
      $IsCooldown = [bool]$RpcResult['IsCooldown']
      $CooldownRemMs = [long]($RpcResult['CooldownRemainingMs'] ?? 0L)
      $OtherDelayMs = [long]($RpcResult['OtherDelayMs'] ?? $RpcResult['RetryAfterMs'] ?? 100L)
      $BlockingBucket = [string]$RpcResult['BlockingBucketId']
    } else {
      $Decision = $ActiveLimiter.TryAcquire($TypedRequests, $WorkerInstanceId, $LeaseDurationMs)
      if ($Decision.IsWorkerRevoked) {
        throw [OperationCanceledException]::new("Worker instance '${WorkerInstanceId}' was reclaimed and can no longer acquire network rate-limit leases.")
      }
      if ($Decision.Granted) {
        return [pscustomobject]@{
          LeaseId                = $Decision.LeaseId
          WorkerInstanceId       = $WorkerInstanceId
          UsedRpc                = $false
          Limiter                = $ActiveLimiter
          WaitedCooldownSec      = $LocalCooldownWaitedSec
          TotalCooldownWaitedSec = $CumulativeCooldownSec
        }
      }
      $IsCooldown = $Decision.IsCooldown
      $CooldownRemMs = $Decision.CooldownRemainingMs
      $OtherDelayMs = $Decision.OtherDelayMs
      $BlockingBucket = $Decision.BlockingBucketId
    }

    if ($IsCooldown) {
      $CooldownSeconds = [Math]::Ceiling($CooldownRemMs / 1000.0)
      if (-not (Test-NetworkRetryDelayBudget -DelaySeconds $CooldownSeconds -UsedSeconds $CumulativeCooldownSec -MaximumSeconds $MaximumRetryDelaySeconds -MaximumTotalSeconds $MaximumTotalRetryDelaySeconds)) {
        $Message = "Network rate-limit cooldown (${CooldownSeconds}s remaining on bucket '${BlockingBucket}') exceeds configured wait limit (max single=${MaximumRetryDelaySeconds}s, max total=${MaximumTotalRetryDelaySeconds}s, already waited=${CumulativeCooldownSec}s)."
        throw [Dumplings.Networking.NetworkRateLimitException]::new(
          $Message,
          $null,
          $null,
          $CooldownSeconds,
          $null,
          $null,
          $BlockingBucket,
          $false,
          $true,
          'CooldownExceededWaitCap'
        )
      }
      # Wait strictly for the cooldown duration here so spacing/window waits are never charged to the cooldown budget.
      $CooldownWaitMs = if ($CooldownRemMs -gt 0) { $CooldownRemMs } else { 50L }
      Wait-NetworkDelay -Milliseconds $CooldownWaitMs -Clock $Clock -CancellationToken $CancellationToken
      $WaitedSec = $CooldownWaitMs / 1000.0
      $LocalCooldownWaitedSec += $WaitedSec
      $CumulativeCooldownSec += $WaitedSec
      continue
    }

    $WaitMs = if ($OtherDelayMs -gt 0) { $OtherDelayMs } else { 50L }
    Wait-NetworkDelay -Milliseconds $WaitMs -Clock $Clock -CancellationToken $CancellationToken
  }
}

function Complete-NetworkRateLimitLease {
  <#
  .SYNOPSIS
    Release a leased network rate-limit slot and optionally publish a shared cooldown atomically.
  #>
  param (
    [AllowNull()]$Lease,
    [string[]]$CooldownBucketIds = @(),
    [AllowNull()][Nullable[double]]$CooldownSeconds = $null,
    [bool]$RecordCompletionSpacing = $true
  )

  if ($null -eq $Lease) {
    if ($CooldownBucketIds.Count -gt 0 -and $null -ne $CooldownSeconds -and $CooldownSeconds -gt 0) {
      Publish-NetworkRateLimitCooldown -BucketIds $CooldownBucketIds -CooldownSeconds $CooldownSeconds
    }
    return
  }

  $CleanBuckets = [string[]]@($CooldownBucketIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  if ($Lease.UsedRpc) {
    $null = Invoke-NetworkCoordinatorRpc -Method 'network.ratelimit.complete-attempt' -Params @{
      LeaseId                 = $Lease.LeaseId
      CooldownBucketIds       = $CleanBuckets
      CooldownSeconds         = $CooldownSeconds
      RecordCompletionSpacing = $RecordCompletionSpacing
    }
    return
  }

  if ($null -ne $Lease.Limiter) {
    $null = $Lease.Limiter.CompleteAttempt($Lease.LeaseId, $CleanBuckets, $CooldownSeconds, $RecordCompletionSpacing)
  }
}

function Publish-NetworkRateLimitCooldown {
  <#
  .SYNOPSIS
    Publish a monotonic shared cooldown to one or more rate-limit buckets.
  #>
  param (
    [Parameter(Mandatory)][string[]]$BucketIds,
    [Parameter(Mandatory)][double]$CooldownSeconds,
    [AllowNull()]$Limiter
  )

  $CleanBuckets = [string[]]@($BucketIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  if ($CleanBuckets.Count -eq 0 -or -not [double]::IsFinite($CooldownSeconds) -or $CooldownSeconds -le 0) { return }

  if (Test-UseNetworkCoordinatorRpc -ExplicitLimiter $Limiter) {
    $null = Invoke-NetworkCoordinatorRpc -Method 'network.ratelimit.complete-attempt' -Params @{
      LeaseId                 = $null
      CooldownBucketIds       = $CleanBuckets
      CooldownSeconds         = $CooldownSeconds
      RecordCompletionSpacing = $false
    }
    return
  }

  $ActiveLimiter = $Limiter ?? (Get-NetworkRateLimiter)
  $ActiveLimiter.ReportCooldown($CleanBuckets, $CooldownSeconds)
}

function Invoke-NetworkRateLimitReclaimWorker {
  <#
  .SYNOPSIS
    Reclaim all active network rate-limit leases owned by an exited or terminated worker instance
    and permanently revoke that worker instance even before the limiter has been initialized.
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$WorkerInstanceId,
    [Collections.IDictionary]$Storage,
    [AllowNull()]$Limiter
  )

  if ($null -ne $Limiter) {
    return $Limiter.ReclaimWorker($WorkerInstanceId)
  }

  $TargetStorage = if ($PSBoundParameters.ContainsKey('Storage')) {
    $Storage
  } else {
    $StorageVar = Get-Variable -Name DumplingsStorage -Scope Global -ErrorAction Ignore
    if ($StorageVar) { $StorageVar.Value } else { $null }
  }

  if ($TargetStorage -is [hashtable] -and $TargetStorage.IsSynchronized) {
    [Threading.Monitor]::Enter($TargetStorage.SyncRoot)
    try {
      if (-not $TargetStorage.ContainsKey($Script:NetworkRevokedWorkersStorageKey)) {
        $TargetStorage[$Script:NetworkRevokedWorkersStorageKey] = [Collections.Concurrent.ConcurrentDictionary[string, byte]]::new([StringComparer]::Ordinal)
      }
      $TargetStorage[$Script:NetworkRevokedWorkersStorageKey][$WorkerInstanceId] = [byte]1
      $Existing = if ($TargetStorage.ContainsKey($Script:NetworkRateLimiterStorageKey)) { $TargetStorage[$Script:NetworkRateLimiterStorageKey] } else { $null }
      if ($null -ne $Existing) {
        return $Existing.ReclaimWorker($WorkerInstanceId)
      }
      return 0
    } finally {
      [Threading.Monitor]::Exit($TargetStorage.SyncRoot)
    }
  }

  $Script:StandaloneRevokedWorkers[$WorkerInstanceId] = [byte]1
  if ($null -ne $Script:StandaloneNetworkRateLimiter) {
    return $Script:StandaloneNetworkRateLimiter.ReclaimWorker($WorkerInstanceId)
  }
  return 0
}

function Get-NetworkConfirmedRejectionKind {
  <#
  .SYNOPSIS
    Classify an ErrorRecord or Exception as a confirmed 'RateLimited' or 'PermissionDenied' rejection, or $null.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][AllowNull()]$ErrorObject
  )

  if ($null -eq $ErrorObject) { return $null }
  $Ex = if ($ErrorObject -is [Management.Automation.ErrorRecord]) { $ErrorObject.Exception } elseif ($ErrorObject -is [Exception]) { $ErrorObject } else { $null }
  while ($null -ne $Ex) {
    if ($Ex.GetType().FullName -ceq 'Dumplings.Networking.NetworkRateLimitException') { return 'RateLimited' }
    if ($Ex.Data -and $Ex.Data.Contains('GitHubError')) {
      $Meta = $Ex.Data['GitHubError']
      if ($Meta -is [Collections.IDictionary]) {
        if ([bool]$Meta['IsRateLimited']) { return 'RateLimited' }
        if ([bool]$Meta['IsPermissionDenied']) { return 'PermissionDenied' }
      }
    }
    $Ex = $Ex.InnerException
  }
  return $null
}

function Test-NetworkRateLimitException {
  <#
  .SYNOPSIS
    Test whether an ErrorRecord or Exception represents a confirmed rate-limit rejection.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][AllowNull()]$ErrorObject
  )

  return (Get-NetworkConfirmedRejectionKind -ErrorObject $ErrorObject) -ceq 'RateLimited'
}

function Test-NetworkPermissionDeniedException {
  <#
  .SYNOPSIS
    Test whether an ErrorRecord or Exception represents a confirmed permission or authentication rejection.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][AllowNull()]$ErrorObject
  )

  return (Get-NetworkConfirmedRejectionKind -ErrorObject $ErrorObject) -ceq 'PermissionDenied'
}

function Disable-WebSessionNativeRetry {
  <#
  .SYNOPSIS
    Ensure a caller-supplied WebRequestSession cannot silently retain positive native retry counts when -MaximumRetryCount 0 is passed.
  #>
  param (
    [AllowNull()]$WebSession
  )

  if ($null -eq $WebSession) { return }
  if ($WebSession -is [Microsoft.PowerShell.Commands.WebRequestSession] -and $WebSession.MaximumRetryCount -gt 0) {
    $WebSession.MaximumRetryCount = 0
  }
}

Export-ModuleMember -Function `
  Get-NetworkWorkerInstanceId, `
  Get-NetworkHttpConfiguration, `
  Get-NetworkHttpPolicy, `
  Get-NetworkRateLimiter, `
  Get-NetworkRateLimitBucketId, `
  Test-NetworkRetryDelayBudget, `
  Resolve-HttpRetryAfterSeconds, `
  Resolve-HttpRateLimitResetSeconds, `
  Request-NetworkRateLimitLease, `
  Complete-NetworkRateLimitLease, `
  Publish-NetworkRateLimitCooldown, `
  Invoke-NetworkRateLimitReclaimWorker, `
  Get-NetworkConfirmedRejectionKind, `
  Test-NetworkRateLimitException, `
  Test-NetworkPermissionDeniedException, `
  Disable-WebSessionNativeRetry
