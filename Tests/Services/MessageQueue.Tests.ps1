. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

$Script:MessageQueueModulePath = Join-Path $Script:DumplingsModuleRoot 'Plugins\Messaging.Core\Libraries\Messaging\MessageQueue.psm1'
Import-Module $Script:MessageQueueModulePath -Force

BeforeAll {
  $Script:DumplingsTestRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
  $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsTestRoot '..'))
  $Script:DumplingsModulesRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModuleRoot '..'))
  $Script:DumplingsRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModulesRoot '..'))
  . (Join-Path $Script:DumplingsTestRoot 'Support\TestFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Messaging.Telegram, Messaging.Matrix, Task.Commands
}

Describe 'Message queue broker' -Tag Unit {
  BeforeEach {
    $Script:Broker = [Dumplings.Messaging.MessageQueueBroker]::new()
  }

  AfterEach {
    $Script:Broker.Dispose()
  }

  It 'takes distinct requests in FIFO order' {
    $First = $Script:Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'first' })
    $Second = $Script:Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'second' })

    $FirstWork = $Script:Broker.Take('target', [Threading.CancellationToken]::None)
    $SecondWork = $Script:Broker.Take('target', [Threading.CancellationToken]::None)

    $FirstWork.Ticket.RequestId | Should -Be $First.RequestId
    $SecondWork.Ticket.RequestId | Should -Be $Second.RequestId
    $Script:Broker.Complete($FirstWork, $true, $null)
    $Script:Broker.Complete($SecondWork, $true, $null)
  }

  It 'supersedes only a pending request with the same queue key' {
    $Old = $Script:Broker.Enqueue('Telegram', 'target', 'Package:Example', 'session', @{ Message = 'old' })
    $New = $Script:Broker.Enqueue('Telegram', 'target', 'package:example', 'session', @{ Message = 'new' })

    $Old.State | Should -Be 'Superseded'
    $Old.SupersededByRequestId | Should -Be $New.RequestId
    $Work = $Script:Broker.Take('target', [Threading.CancellationToken]::None)
    $Work.Ticket.RequestId | Should -Be $New.RequestId
    $Script:Broker.Complete($Work, $true, $null)
  }

  It 'transitions active and pending tickets to Cancelled via CancelWorkItem and CancelAllUnfinished' {
    $Active1 = $Script:Broker.Enqueue('Telegram', 'target-a', $null, $null, @{ Message = 'a1' })
    $Active2 = $Script:Broker.Enqueue('Telegram', 'target-b', $null, $null, @{ Message = 'b1' })
    $Pending = $Script:Broker.Enqueue('Telegram', 'target-b', $null, $null, @{ Message = 'b2' })

    $Work1 = $Script:Broker.Take('target-a', [Threading.CancellationToken]::None)
    $Work2 = $Script:Broker.Take('target-b', [Threading.CancellationToken]::None)
    $Active1.State | Should -Be 'Active'
    $Active2.State | Should -Be 'Active'
    $Pending.State | Should -Be 'Pending'

    $Script:Broker.CancelWorkItem($Work1, 'worker cancelled')
    $Active1.IsCompleted | Should -BeTrue
    $Active1.State | Should -Be 'Cancelled'
    $Active1.ErrorMessage | Should -BeExactly 'worker cancelled'

    $Script:Broker.CancelAllUnfinished('drain timeout')
    $Active2.IsCompleted | Should -BeTrue
    $Active2.State | Should -Be 'Cancelled'
    $Active2.ErrorMessage | Should -BeExactly 'drain timeout'
    $Pending.IsCompleted | Should -BeTrue
    $Pending.State | Should -Be 'Cancelled'
    $Pending.ErrorMessage | Should -BeExactly 'drain timeout'
    # Broker must report idle and target completed immediately, and a late Complete() must be idempotent.
    $Script:Broker.WaitForIdle([timespan]::Zero) | Should -BeTrue
    $Script:Broker.IsTargetCompleted('target-b') | Should -BeTrue
    $Script:Broker.Complete($Work2, $true, $null)
    $Active2.State | Should -Be 'Cancelled'
    $Script:Broker.WaitForIdle([timespan]::Zero) | Should -BeTrue
  }

  It 'bounds Stop-MessageQueue shutdown to DrainTimeoutSeconds when a worker is stuck and propagates transport configuration' {
    $Storage = [hashtable]::Synchronized(@{})
    $MqMod = Get-Module -Name MessageQueue | Select-Object -First 1
    $TgMod = Get-Module -Name Telegram | Select-Object -First 1
    $PrevTgCfg = & $TgMod { $Script:DumplingsPluginConfiguration }
    $CustomTgCfg = @{}
    foreach ($K in $PrevTgCfg.Keys) { $CustomTgCfg[$K] = $PrevTgCfg[$K] }
    $CustomTgCfg['MaximumRetryCount'] = 0
    & $TgMod { param($C) $Script:DumplingsPluginConfiguration = $C } $CustomTgCfg

    try {
      $Runtime = & $MqMod { param($S) Get-MessageQueueRuntime -Storage $S } $Storage
      $Runtime.TransportConfigs['Telegram']['MaximumRetryCount'] | Should -Be 0

      # Simulate a worker stuck in an uninterruptible 3-second native sleep.
      $Ticket = $Runtime.Broker.Enqueue('Telegram', 'stuck-target', $null, $null, @{ Message = 'slow' })
      $Rs = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
      $Rs.Open()
      $Ps = [powershell]::Create()
      $Ps.Runspace = $Rs
      $null = $Ps.AddScript({
          param($Broker)
          $Work = $Broker.Take('stuck-target', [Threading.CancellationToken]::None)
          [Threading.Thread]::Sleep(3000)
          if ($null -ne $Work) { $Broker.Complete($Work, $true, $null) }
        }).AddArgument($Runtime.Broker)
      $Async = $Ps.BeginInvoke()
      $Runtime.Workers['stuck-target'] = [pscustomobject]@{
        TargetId    = 'stuck-target'
        Runspace    = $Rs
        PowerShell  = $Ps
        AsyncResult = $Async
      }

      # Wait until worker activates the ticket.
      $SpinUntil = [DateTime]::UtcNow.AddSeconds(3)
      while ($Ticket.State -ne 'Active' -and [DateTime]::UtcNow -lt $SpinUntil) {
        [Threading.Thread]::Sleep(10)
      }
      $Ticket.State | Should -Be 'Active'

      $Sw = [Diagnostics.Stopwatch]::StartNew()
      Stop-MessageQueue -Storage $Storage -DrainTimeoutSeconds 1 -WarningAction SilentlyContinue
      $Sw.Stop()

      # Shutdown must NOT block for the full 3s worker sleep; it must finish promptly after the 1s drain timeout.
      $Sw.ElapsedMilliseconds | Should -BeLessThan 1750
      $Ticket.IsCompleted | Should -BeTrue
      $Ticket.State | Should -Be 'Cancelled'

      # Deferred reaper must dispose the timed-out worker's runspace once its sleep exits!
      $DisposeDeadline = [DateTime]::UtcNow.AddSeconds(4)
      while ($Rs.RunspaceStateInfo.State -ne 'Closed' -and [DateTime]::UtcNow -lt $DisposeDeadline) {
        [Threading.Thread]::Sleep(50)
      }
      $Rs.RunspaceStateInfo.State | Should -Be 'Closed'

      # Four workers with an idle broker must share ONE absolute deadline (no per-worker 250ms overrun) and defer-dispose!
      $Storage2 = [hashtable]::Synchronized(@{})
      $Runtime2 = & $MqMod { param($S) Get-MessageQueueRuntime -Storage $S } $Storage2
      $FourRunspaces = [Collections.Generic.List[object]]::new()
      for ($w = 1; $w -le 4; $w++) {
        $Wrs = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $Wrs.Open()
        $FourRunspaces.Add($Wrs)
        $Wps = [powershell]::Create()
        $Wps.Runspace = $Wrs
        $null = $Wps.AddScript({ [Threading.Thread]::Sleep(2500) })
        $Wasync = $Wps.BeginInvoke()
        $Runtime2.Workers["idle-stuck-$w"] = [pscustomobject]@{
          TargetId = "idle-stuck-$w"; Runspace = $Wrs; PowerShell = $Wps; AsyncResult = $Wasync
        }
      }
      $Sw2 = [Diagnostics.Stopwatch]::StartNew()
      Stop-MessageQueue -Storage $Storage2 -DrainTimeoutSeconds 1 -WarningAction SilentlyContinue
      $Sw2.Stop()
      $Sw2.ElapsedMilliseconds | Should -BeLessThan 1500
      $DisposeDeadline2 = [DateTime]::UtcNow.AddSeconds(4)
      while (($FourRunspaces | Where-Object { $_.RunspaceStateInfo.State -ne 'Closed' }).Count -gt 0 -and [DateTime]::UtcNow -lt $DisposeDeadline2) {
        [Threading.Thread]::Sleep(50)
      }
      foreach ($Wrs in $FourRunspaces) {
        $Wrs.RunspaceStateInfo.State | Should -Be 'Closed'
      }
    } finally {
      & $TgMod { param($C) $Script:DumplingsPluginConfiguration = $C } $PrevTgCfg
    }
  }

  It 'propagates Matrix transport configuration (MaximumRetryCount=0 and stricter MaximumRetryDelaySeconds) into real queue workers and shares 429 cooldown with subsequent direct calls' {
    $MtMod = Get-Module -Name Matrix | Select-Object -First 1
    $PrevMtCfg = & $MtMod { $Script:DumplingsPluginConfiguration }
    $CustomMtCfg = @{}
    foreach ($K in $PrevMtCfg.Keys) { $CustomMtCfg[$K] = $PrevMtCfg[$K] }
    # Test 1: MaximumRetryCount = 0 with a short Retry-After (2s, well within the 60s default cap!) -> proves 1 write attempt is due to MaximumRetryCount=0, NOT the cap!
    $CustomMtCfg['MaximumRetryCount'] = 0
    & $MtMod { param($C) $Script:DumplingsPluginConfiguration = $C } $CustomMtCfg

    $HadStorage = $null -ne (Get-Variable -Name DumplingsStorage -Scope Global -ErrorAction Ignore)
    $PrevStorage = if ($HadStorage) { $Global:DumplingsStorage } else { $null }
    $Global:DumplingsStorage = [hashtable]::Synchronized(@{})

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
      $WriteHits = 0
      try {
        while ($L.IsListening) {
          $Ctx = $L.GetContext()
          $Resp = $Ctx.Response
          $Resp.ContentType = 'application/json'
          if ($Ctx.Request.HttpMethod -eq 'GET') {
            $Resp.StatusCode = 404
            $Payload = '{"errcode":"M_NOT_FOUND","error":"Not encrypted"}'
          } else {
            $WriteHits++
            $Resp.StatusCode = 429
            if ($WriteHits -le 2) {
              $Resp.Headers.Add('Retry-After', '2')
            } else {
              $Resp.Headers.Add('Retry-After', '90')
            }
            $Payload = '{"errcode":"M_LIMIT_EXCEEDED","error":"Queue worker rate limited"}'
          }
          $Bytes = [Text.Encoding]::UTF8.GetBytes($Payload)
          $Resp.ContentLength64 = $Bytes.Length
          $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
          $Resp.OutputStream.Close()
        }
      } catch { $null = $_ }
      return $WriteHits
    }

    try {
      $ServerUrl = $Prefix.TrimEnd('/')
      # Test 1: MaximumRetryCount = 0 with Retry-After: 2 (within 60s default cap) -> 1 attempt!
      $Ticket1 = Send-QueuedMatrixMessage -Message 'worker-test-zero-retry' -RoomID '!realq:example.org' -HomeServer $ServerUrl -Token 'mt-realq-tok-1'
      { Wait-MessageQueueRequest -Ticket $Ticket1 -TimeoutSeconds 15 } | Should -Throw '*Failed*M_LIMIT_EXCEEDED*'
      Stop-MessageQueue -Storage $Global:DumplingsStorage -DrainTimeoutSeconds 5 -WarningAction SilentlyContinue

      # Test 2: Stricter transport MaximumRetryDelaySeconds = 1 with MaximumRetryCount = 2 and queue cap 60s ->
      #         Retry-After: 2 (strictly between 1s transport cap and 60s queue cap!) MUST fail on attempt 1!
      $CustomMtCfg['MaximumRetryCount'] = 2
      $CustomMtCfg['MaximumRetryDelaySeconds'] = 1
      & $MtMod { param($C) $Script:DumplingsPluginConfiguration = $C } $CustomMtCfg

      $Ticket2 = Send-QueuedMatrixMessage -Message 'worker-test-strict-cap' -RoomID '!realq:example.org' -HomeServer $ServerUrl -Token 'mt-realq-tok-2'
      { Wait-MessageQueueRequest -Ticket $Ticket2 -TimeoutSeconds 15 } | Should -Throw '*Failed*M_LIMIT_EXCEEDED*2s exceeds the configured limit*'
      Stop-MessageQueue -Storage $Global:DumplingsStorage -DrainTimeoutSeconds 5 -WarningAction SilentlyContinue

      # Test 3: Real worker receives Retry-After: 90 and publishes shared cooldown to runner storage; direct call fails fast!
      $CustomMtCfg['MaximumRetryCount'] = 0
      $CustomMtCfg['MaximumRetryDelaySeconds'] = 60
      & $MtMod { param($C) $Script:DumplingsPluginConfiguration = $C } $CustomMtCfg

      $Ticket3 = Send-QueuedMatrixMessage -Message 'worker-test-shared-cooldown' -RoomID '!realq:example.org' -HomeServer $ServerUrl -Token 'mt-realq-tok-3'
      { Wait-MessageQueueRequest -Ticket $Ticket3 -TimeoutSeconds 15 } | Should -Throw '*Failed*M_LIMIT_EXCEEDED*'

      # Direct call from the main runspace MUST immediately fail fast from the 90s cooldown published by the REAL worker!
      { Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21other%3Aexample.org/state/m.room.encryption' -Method Get `
          -HomeServer $ServerUrl -Token 'mt-realq-tok-3' -AllowedErrorCode 'M_NOT_FOUND' -MaximumRetryDelaySeconds 10 -MaximumTotalRetryDelaySeconds 20 } |
        Should -Throw '*M_LIMIT_EXCEEDED*exceeds configured wait limit*'

      Stop-MessageQueue -Storage $Global:DumplingsStorage -DrainTimeoutSeconds 5 -WarningAction SilentlyContinue
      $Listener.Stop()
      $null = $HttpJob | Wait-Job -Timeout 5
      $TotalWriteHits = [int]($HttpJob | Receive-Job)
      # Exactly 1 write attempt per test (zero-retry, strict 1s cap vs 2s Retry-After, and 90s cooldown publication) = 3 total!
      $TotalWriteHits | Should -Be 3
    } finally {
      try { Stop-MessageQueue -Storage $Global:DumplingsStorage -DrainTimeoutSeconds 2 -WarningAction SilentlyContinue } catch {}
      try { $Listener.Stop(); $Listener.Close() } catch {}
      try { $HttpJob | Remove-Job -Force } catch {}
      & $MtMod { param($C) $Script:DumplingsPluginConfiguration = $C } $PrevMtCfg
      if ($HadStorage) { $Global:DumplingsStorage = $PrevStorage }
      else { Remove-Variable -Name DumplingsStorage -Scope Global -ErrorAction Ignore }
    }
  }

  It 'does not interrupt an active request when a newer update arrives' {
    $Old = $Script:Broker.Enqueue('Telegram', 'target', 'package', 'session', @{ Message = 'old' })
    $OldWork = $Script:Broker.Take('target', [Threading.CancellationToken]::None)
    $New = $Script:Broker.Enqueue('Telegram', 'target', 'package', 'session', @{ Message = 'new' })

    $Old.State | Should -Be 'Active'
    $New.State | Should -Be 'Pending'
    $Script:Broker.Complete($OldWork, $true, $null)
    $NewWork = $Script:Broker.Take('target', [Threading.CancellationToken]::None)
    $NewWork.Ticket.RequestId | Should -Be $New.RequestId
    $Script:Broker.Complete($NewWork, $true, $null)
  }

  It 'keeps custom requests without queue keys as separate entries' {
    $First = $Script:Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'one' })
    $Second = $Script:Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'two' })

    $Script:Broker.Take('target', [Threading.CancellationToken]::None).Ticket.RequestId | Should -Be $First.RequestId
    $Script:Broker.Take('target', [Threading.CancellationToken]::None).Ticket.RequestId | Should -Be $Second.RequestId
  }

  It 'allows separate targets to make progress independently' {
    $First = $Script:Broker.Enqueue('Telegram', 'target-a', 'package', 'session', @{ Message = 'one' })
    $Second = $Script:Broker.Enqueue('Matrix', 'target-b', 'package', 'session', @{ Message = 'two' })

    $Script:Broker.Take('target-a', [Threading.CancellationToken]::None).Ticket.RequestId | Should -Be $First.RequestId
    $Script:Broker.Take('target-b', [Threading.CancellationToken]::None).Ticket.RequestId | Should -Be $Second.RequestId
  }

  It 'does not retain a request rejected by a cancelled target' {
    $Ticket = $Script:Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'first' })
    $Script:Broker.CancelTarget('target', 'worker failed')

    { $Script:Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'second' }) } |
      Should -Throw '*no longer accepting*'
    $Script:Broker.GetTickets().Count | Should -Be 1
    $Script:Broker.GetTickets()[0].RequestId | Should -Be $Ticket.RequestId
  }
}

Describe 'Message queue rate limiting' {
  It 'uses the injected clock for the normal message interval and Retry-After' {
    $Clock = [pscustomobject]@{
      UtcNow = [datetime]::Parse('2026-01-01T00:00:00Z').ToUniversalTime()
      Delays = [Collections.Generic.List[timespan]]::new()
    }
    $UtcNow = [Func[datetime]] { $Clock.UtcNow }.GetNewClosure()
    $Wait = [Action[timespan, Threading.CancellationToken]] {
      param ($Delay, $CancellationToken)
      $CancellationToken.ThrowIfCancellationRequested()
      $Clock.Delays.Add($Delay)
      $Clock.UtcNow = $Clock.UtcNow.Add($Delay)
    }.GetNewClosure()
    $Context = [Dumplings.Messaging.MessageRateLimitContext]::new(
      [timespan]::FromSeconds(1), 30, 60, [Threading.CancellationToken]::None, $UtcNow, $Wait
    )

    $Context.MarkAttemptCompleted()
    $Context.Wait()
    $Context.SetRetryAfter([timespan]::FromSeconds(7))
    $Context.Wait()

    $Clock.Delays.Count | Should -Be 2
    $Clock.Delays[0].TotalSeconds | Should -Be 1
    $Clock.Delays[1].TotalSeconds | Should -Be 7
  }

  It 'exposes the queue retry bounds to transport operations' {
    $Context = [Dumplings.Messaging.MessageRateLimitContext]::new(
      [timespan]::Zero, 12, 34, [Threading.CancellationToken]::None
    )

    $Context.MaximumRetryDelaySeconds | Should -Be 12
    $Context.MaximumTotalRetryDelaySeconds | Should -Be 34
  }
}

Describe 'Message queue PowerShell orchestration' {
  InModuleScope MessageQueue {
    It 'hashes targets without exposing tokens or destination values' {
      $Target = Get-MessageQueueTargetId -Transport Telegram -Component @('secret-token', 'private-chat')

      $Target | Should -Match '^Telegram:[0-9A-F]{64}$'
      $Target | Should -Not -Match 'secret-token|private-chat'
    }

    It 'reuses a queue-owned session across requests with the same session key' {
      $Runtime = New-MessageQueueRuntime
      $Runtime.IntervalSeconds = 0
      $script:SessionIdentities = [Collections.Generic.List[int]]::new()
      Mock Send-TelegramMessage {
        if ($null -eq $Session) { throw 'The queue-owned session was null.' }
        $script:SessionIdentities.Add([Runtime.CompilerServices.RuntimeHelpers]::GetHashCode($Session))
        if ($Session.Count -eq 0) { $Session.Add([Tuple]::Create([string]$Message, [long]1)) }
        return $Session
      }

      $First = $Runtime.Broker.Enqueue('Telegram', 'target', 'first', 'shared', @{ Message = 'one'; ChatID = 'chat'; Token = 'token' })
      $Second = $Runtime.Broker.Enqueue('Telegram', 'target', 'second', 'shared', @{ Message = 'two'; ChatID = 'chat'; Token = 'token' })
      $Runtime.Broker.CompleteAdding()

      Invoke-MessageQueueTargetWorker -Runtime $Runtime -TargetId 'target'

      $First.State | Should -Be 'Succeeded' -Because $First.ErrorMessage
      $Second.State | Should -Be 'Succeeded' -Because $Second.ErrorMessage
      $script:SessionIdentities.Count | Should -Be 2
      $script:SessionIdentities[0] | Should -Be $script:SessionIdentities[1]
      $Runtime.Cancellation.Dispose()
      $Runtime.Broker.Dispose()
    }

    It 'redacts tokens from background failure records' {
      $Runtime = New-MessageQueueRuntime
      $Runtime.IntervalSeconds = 0
      Mock Send-TelegramMessage { throw 'request failed for secret-token' }
      $Ticket = $Runtime.Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'one'; ChatID = 'chat'; Token = 'secret-token' })
      $Runtime.Broker.CompleteAdding()

      Invoke-MessageQueueTargetWorker -Runtime $Runtime -TargetId 'target'

      $Ticket.State | Should -Be 'Failed'
      $Ticket.ErrorMessage | Should -Not -Match 'secret-token'
      $Ticket.ErrorMessage | Should -Match '<redacted>'
      $Runtime.Cancellation.Dispose()
      $Runtime.Broker.Dispose()
    }

    It 'can stop accepting before the final drain' {
      $Runtime = New-MessageQueueRuntime
      $Storage = [hashtable]::Synchronized(@{ '__DumplingsMessageQueueRuntime' = $Runtime })

      Stop-MessageQueue -Storage $Storage -StopAcceptingOnly

      $Runtime.Broker.IsAccepting | Should -BeFalse
      $Storage.ContainsKey('__DumplingsMessageQueueRuntime') | Should -BeTrue

      Stop-MessageQueue -Storage $Storage -DrainTimeoutSeconds 1
      $Storage.ContainsKey('__DumplingsMessageQueueRuntime') | Should -BeFalse
    }

    It 'summarizes background failures during shutdown without throwing' {
      $Runtime = New-MessageQueueRuntime
      $Storage = [hashtable]::Synchronized(@{ '__DumplingsMessageQueueRuntime' = $Runtime })
      $Ticket = $Runtime.Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'one' })
      $Work = $Runtime.Broker.Take('target', [Threading.CancellationToken]::None)
      $Runtime.Broker.Complete($Work, $false, 'synthetic failure')

      $Warnings = & { Stop-MessageQueue -Storage $Storage -DrainTimeoutSeconds 1 } 3>&1

      $Ticket.State | Should -Be 'Failed'
      ($Warnings | Out-String) | Should -Match '1 failed or unsent request'
      ($Warnings | Out-String) | Should -Match 'synthetic failure'
      $Storage.ContainsKey('__DumplingsMessageQueueRuntime') | Should -BeFalse
    }

    It 'loads both checkout transports in new workers without making a network request' {
      foreach ($Transport in 'Telegram', 'Matrix') {
        $Runtime = New-MessageQueueRuntime
        $Storage = [hashtable]::Synchronized(@{ '__DumplingsMessageQueueRuntime' = $Runtime })
        # An unknown parameter fails at transport binding, before any send can run.
        $Ticket = $Runtime.Broker.Enqueue($Transport, $Transport, $null, $null, @{ RelocationProbe = $true })
        try {
          Start-MessageQueueTargetWorker -Runtime $Runtime -TargetId $Transport
          { Wait-MessageQueueRequest -Ticket $Ticket -TimeoutSeconds 10 } | Should -Throw '*RelocationProbe*'
          $Ticket.State | Should -Be 'Failed'
        } finally {
          Stop-MessageQueue -Storage $Storage -DrainTimeoutSeconds 2 -WarningAction SilentlyContinue
        }
      }
    }

    It 'starts only one worker when runspaces race for the same target' {
      $Runtime = New-MessageQueueRuntime
      $Storage = [hashtable]::Synchronized(@{ '__DumplingsMessageQueueRuntime' = $Runtime })
      $ModulePath = (Get-Module MessageQueue).Path
      $Ticket = $Runtime.Broker.Enqueue('Telegram', 'target', $null, $null, @{ Message = 'one' })
      $Runtime.Broker.CancelTarget('target', 'synthetic cancellation')
      $Jobs = [Collections.Generic.List[object]]::new()

      try {
        foreach ($Index in 1..4) {
          $Jobs.Add((Start-ThreadJob -ArgumentList $Runtime, $ModulePath -ScriptBlock {
                param ($SharedRuntime, $QueueModulePath)
                Import-Module $QueueModulePath -Force
                & (Get-Module MessageQueue) { param ($Value) Start-MessageQueueTargetWorker -Runtime $Value -TargetId 'target' } $SharedRuntime
              }))
        }
        $null = $Jobs | Wait-Job -Timeout 10
        $JobErrors = @($Jobs | Receive-Job -ErrorAction SilentlyContinue 2>&1)

        $Runtime.Workers.Count | Should -Be 1 -Because ($JobErrors | Out-String)
        $Ticket.State | Should -Be 'Cancelled'
      } finally {
        $Jobs | Remove-Job -Force -ErrorAction SilentlyContinue
        Stop-MessageQueue -Storage $Storage -DrainTimeoutSeconds 2 -WarningAction SilentlyContinue
      }
    }
  }
}

Describe 'Task command queued messaging' -Tag Unit {
  BeforeAll {
    $Script:DumplingsTestRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsTestRoot '..'))
    $Script:DumplingsModulesRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModuleRoot '..'))
    $Script:DumplingsRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModulesRoot '..'))
    . (Join-Path $Script:DumplingsTestRoot 'Support\TestFixture.ps1')
    function global:Write-Log { param ($Object, $Level) $null = $Object, $Level }
    function New-MessageQueueTestTask {
      param ([string]$Name, [System.Collections.IDictionary]$Config)
      [pscustomobject]@{
        Name = $Name; Config = $Config; CurrentState = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
        Logs = [Collections.Generic.List[string]]::new(); MessageEnabled = $false; MessageSessionGeneration = 0
        LastQueuedTicket = $null; LastQueuedSessionKey = $null; LastQueuedMessage = $null
      }
    }
  }

  BeforeEach {
    $Global:DumplingsPreference = [ordered]@{ EnableMessage = $true }
    $Global:MessageQueueTestCalls = [Collections.Generic.List[object]]::new()
    Mock Send-QueuedTelegramMessage -ModuleName TaskEffects {
      param ($Message, $QueueKey, $SessionKey, [switch]$AsMarkdown)
      $Global:MessageQueueTestCalls.Add([pscustomobject]@{
          Message       = $Message
          QueueKey      = $PesterBoundParameters['QueueKey']
          SessionKey    = $PesterBoundParameters['SessionKey']
          HasQueueKey   = $PesterBoundParameters.ContainsKey('QueueKey')
          HasSessionKey = $PesterBoundParameters.ContainsKey('SessionKey')
          UsesMarkdown  = $PesterBoundParameters.ContainsKey('AsMarkdown')
        })
      return [pscustomobject]@{ State = 'Pending' }
    }
  }

  It 'suppresses identical state notifications but preserves custom messages and retries failures' {
    $Task = New-MessageQueueTestTask -Name Identical -Config ([ordered]@{ WinGetIdentifier = 'Example.Package' })
    Send-DumplingsTaskMessage -Context $Task -FollowLog
    Send-DumplingsTaskMessage -Context $Task -FollowLog
    $Global:MessageQueueTestCalls.Count | Should -Be 1
    $Task.LastQueuedTicket.State = 'Failed'
    Send-DumplingsTaskMessage -Context $Task -FollowLog
    $Global:MessageQueueTestCalls.Count | Should -Be 2
    Send-DumplingsTaskMessage -Context $Task -Message 'custom'
    Send-DumplingsTaskMessage -Context $Task -Message 'custom'
    $Global:MessageQueueTestCalls.Count | Should -Be 4
    Reset-DumplingsTaskMessage -Context $Task
    Send-DumplingsTaskMessage -Context $Task -FollowLog
    $Global:MessageQueueTestCalls.Count | Should -Be 5
  }

  It 'uses effective WinGet identifier precedence for state coalescing' {
    $Task = New-MessageQueueTestTask -Name Example -Config ([ordered]@{
        WinGetIdentifier           = 'Example.Reference'
        WinGetPackageIdentifier    = 'Example.PackageReference'
        WinGetNewIdentifier        = 'Example.LegacyTarget'
        WinGetNewPackageIdentifier = 'Example.Target'
      })

    Send-DumplingsTaskMessage -Context $Task -FollowLog

    $Global:MessageQueueTestCalls[0].QueueKey | Should -BeExactly 'PackageState:Example.Target:0'
    $Global:MessageQueueTestCalls[0].SessionKey | Should -BeExactly 'PackageState:Example.Target:0'
  }

  It 'falls back to task name and advances the session generation on reset' {
    $Task = New-MessageQueueTestTask -Name FallbackTask -Config ([ordered]@{})

    Send-DumplingsTaskMessage -Context $Task -FollowLog
    $FirstTicket = $Task.LastQueuedTicket
    Reset-DumplingsTaskMessage -Context $Task
    $Task.MessageEnabled | Should -BeTrue
    $FirstTicket.State | Should -BeExactly 'Pending'
    Write-DumplingsTaskLog -Context $Task -Message 'following the new session'

    $Global:MessageQueueTestCalls.QueueKey | Should -Be @('PackageState:FallbackTask:0', 'PackageState:FallbackTask:1')
  }

  It 'queues custom messages without a coalescing or session key' {
    $Task = New-MessageQueueTestTask -Name Example -Config ([ordered]@{ WinGetIdentifier = 'Example.Package' })

    Send-DumplingsTaskMessage -Context $Task -Message 'custom notification'

    $Global:MessageQueueTestCalls[0].HasQueueKey | Should -BeFalse
    $Global:MessageQueueTestCalls[0].HasSessionKey | Should -BeFalse
  }

  AfterAll {
    Remove-Item -Path 'Function:\Write-Log' -Force -ErrorAction Ignore
    Remove-Item -Path 'Function:\New-MessageQueueTestTask' -Force -ErrorAction Ignore
    Remove-Variable -Name MessageQueueTestCalls -Scope Global -ErrorAction Ignore
  }
}
