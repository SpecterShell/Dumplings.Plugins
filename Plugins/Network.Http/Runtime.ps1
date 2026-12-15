#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/Networking/Http.psm1')
$BaseApply = $Definition.Apply
$PluginRoot = $PSScriptRoot
$Definition.Apply = {
  param($Context, $Config)
  & $BaseApply $Context $Config
  $HttpModulePath = Join-Path $PluginRoot 'Libraries/Networking/Http.psm1'

  $Context.On('runner:starting', {
      param($EventContext)
      if ($EventContext.Contains('CoordinatorRpc') -and $null -ne $EventContext.CoordinatorRpc -and (Get-Command -Name Register-DumplingsCoordinatorRpcHandler -ErrorAction Ignore)) {
        $CoordinatorStorage = $EventContext.Storage
        $LocalHttpModulePath = $HttpModulePath

        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'network.ratelimit.try-acquire' -Handler {
          param($Params)
          $HttpMod = Import-Module $LocalHttpModulePath -Scope Local -PassThru -ErrorAction Stop
          $RawBuckets = @($Params['Buckets'])
          $WorkerInstanceId = [string]$Params['WorkerInstanceId']
          $LeaseDurationMs = [long]($Params['LeaseDurationMs'] ?? 180000L)
          $Decision = & $HttpMod {
            param($Storage, $Specs, $WorkerId, $DurationMs)
            $Limiter = Get-NetworkRateLimiter -Storage $Storage
            $Typed = [Dumplings.Networking.NetworkBucketRequest[]]@($Specs | ForEach-Object { ConvertTo-NetworkBucketRequest -Spec $_ })
            $Limiter.TryAcquire($Typed, $WorkerId, $DurationMs)
          } $CoordinatorStorage $RawBuckets $WorkerInstanceId $LeaseDurationMs
          return @{
            Granted              = $Decision.Granted
            LeaseId              = $Decision.LeaseId
            ExpiresAtMonotonicMs = $Decision.ExpiresAtMonotonicMs
            RetryAfterMs         = $Decision.RetryAfterMs
            OtherDelayMs         = $Decision.OtherDelayMs
            BlockingBucketId     = $Decision.BlockingBucketId
            IsCooldown           = $Decision.IsCooldown
            CooldownRemainingMs  = $Decision.CooldownRemainingMs
            IsWorkerRevoked      = $Decision.IsWorkerRevoked
          }
        }.GetNewClosure()

        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'network.ratelimit.complete-attempt' -Handler {
          param($Params)
          $HttpMod = Import-Module $LocalHttpModulePath -Scope Local -PassThru -ErrorAction Stop
          $LeaseId = [string]$Params['LeaseId']
          $CooldownBuckets = [string[]]@($Params['CooldownBucketIds'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
          [Nullable[double]]$CooldownSec = if ($null -ne $Params['CooldownSeconds']) { [double]$Params['CooldownSeconds'] } else { $null }
          $RecordSpacing = if ($null -ne $Params['RecordCompletionSpacing']) { [bool]$Params['RecordCompletionSpacing'] } else { $true }
          $Released = & $HttpMod {
            param($Storage, $Id, $Buckets, $Cooldown, $Record)
            $Limiter = Get-NetworkRateLimiter -Storage $Storage
            $Limiter.CompleteAttempt($Id, $Buckets, $Cooldown, $Record)
          } $CoordinatorStorage $LeaseId $CooldownBuckets $CooldownSec $RecordSpacing
          return @{ Released = $Released }
        }.GetNewClosure()

        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'network.ratelimit.reclaim-worker' -Handler {
          param($Params)
          $HttpMod = Import-Module $LocalHttpModulePath -Scope Local -PassThru -ErrorAction Stop
          $WorkerInstanceId = [string]$Params['WorkerInstanceId']
          $Count = & $HttpMod {
            param($Storage, $WorkerId)
            Invoke-NetworkRateLimitReclaimWorker -WorkerInstanceId $WorkerId -Storage $Storage
          } $CoordinatorStorage $WorkerInstanceId
          return @{ Reclaimed = $Count }
        }.GetNewClosure()
      }
    }.GetNewClosure())

  $Context.On('worker:process-exited', {
      param($EventContext)
      $WorkerId = [string]$EventContext['WorkerInstanceId']
      if ([string]::IsNullOrWhiteSpace($WorkerId)) { return }
      try {
        $HttpMod = Import-Module $HttpModulePath -Scope Local -PassThru -ErrorAction Stop
        $null = & $HttpMod {
          param($Storage, $InstanceId)
          Invoke-NetworkRateLimitReclaimWorker -WorkerInstanceId $InstanceId -Storage $Storage
        } $EventContext.Storage $WorkerId
      } catch {
        Write-Warning "Failed to reclaim network rate-limit leases for exited worker '$WorkerId': $($_.Exception.Message)"
      }
    }.GetNewClosure())
}.GetNewClosure()
$Definition
