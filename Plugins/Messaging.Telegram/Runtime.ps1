#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$Definition = New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/Messaging/Telegram.psm1')
$BaseApply = $Definition.Apply
$Definition.Apply = {
  param($Context, $Config)
  & $BaseApply $Context $Config
  # Ensure the coordinator loads and configures this selected transport in Process worker mode,
  # and bind the shared Telegram rate limiter and effective bucket requests to Host.Telemetry when active.
  $Context.On('runner:starting', {
      param($EventContext)
      $Storage = if ($EventContext -and $EventContext.Contains('Storage')) { $EventContext['Storage'] } else { $null }
      if ($Storage -isnot [Collections.IDictionary] -or -not $Storage.Contains('__DumplingsTelemetryTelegramSink')) {
        return
      }
      $Sink = $Storage['__DumplingsTelemetryTelegramSink']
      if ($null -eq $Sink -or -not $Sink.PSObject.Methods['BindRateLimiter']) {
        return
      }
      $Token = [Environment]::GetEnvironmentVariable('TG_BOT_TOKEN')
      $ChatId = [Environment]::GetEnvironmentVariable('TG_CHAT_ID')
      if ([string]::IsNullOrWhiteSpace($Token) -or [string]::IsNullOrWhiteSpace($ChatId)) {
        return
      }
      if (-not (Get-Command -Name 'Get-NetworkRateLimiter' -ErrorAction Ignore) -or
        -not (Get-Command -Name 'Get-TelegramRateLimitBucketSpec' -ErrorAction Ignore) -or
        -not (Get-Command -Name 'ConvertTo-NetworkBucketRequest' -ErrorAction Ignore)) {
        return
      }
      try {
        $Limiter = Get-NetworkRateLimiter -Storage $Storage
        $QueueRuntime = if ($Storage.Contains('__DumplingsMessageQueueRuntime')) { $Storage['__DumplingsMessageQueueRuntime'] } else { $null }
        $BucketSpec = Get-TelegramRateLimitBucketSpec -Token $Token.Trim() -ChatID $ChatId.Trim() -RateLimitContext $QueueRuntime
        $BucketRequests = @(foreach ($Spec in @($BucketSpec.Buckets)) { ConvertTo-NetworkBucketRequest -Spec $Spec })
        $CooldownIds = if (-not [string]::IsNullOrWhiteSpace([string]$BucketSpec.CooldownBucketId)) {
          [string[]]@([string]$BucketSpec.CooldownBucketId)
        } else {
          [string[]]@()
        }
        $Sink.BindRateLimiter($Limiter, [object[]]$BucketRequests, $CooldownIds)
      } catch {
        Write-Warning "Failed to bind Telegram rate limiter to Host.Telemetry: $($_.Exception.Message)"
      }
    })
}.GetNewClosure()
$Definition
