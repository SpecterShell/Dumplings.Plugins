# SPDX-License-Identifier: Apache-2.0

# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

# Force stop on error
$ErrorActionPreference = 'Stop'

$Script:MessageQueueRuntimeStorageKey = '__DumplingsMessageQueueRuntime'
$Script:StandaloneMessageQueueRuntime = $null
$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')
$Script:MessageQueueWorkerScript = @'
param ($Runtime, $TargetId, $ModulePath, $TransportDescriptor)

$ErrorActionPreference = 'Stop'
try {
  $LibraryPath = Split-Path -Parent $ModulePath
  Import-Module (Join-Path $LibraryPath 'Messaging.psm1') -Global
  if ($Runtime.HttpModulePath -and (Test-Path -LiteralPath $Runtime.HttpModulePath)) {
    $HttpMod = Import-Module $Runtime.HttpModulePath -Global -PassThru
    if ($Runtime.HttpConfig -is [Collections.IDictionary]) {
      & $HttpMod { param($Cfg) $Script:DumplingsPluginConfiguration = $Cfg } $Runtime.HttpConfig
    }
  }
  if ($TransportDescriptor -and $TransportDescriptor.ModulePaths) {
    foreach ($Path in @($TransportDescriptor.ModulePaths)) {
      if (-not [string]::IsNullOrWhiteSpace([string]$Path) -and (Test-Path -LiteralPath $Path)) {
        $TMod = Import-Module $Path -Global -PassThru
        if ($Runtime.TransportConfigs -is [Collections.IDictionary] -and $Runtime.TransportConfigs.Contains($TMod.Name)) {
          $TCfg = $Runtime.TransportConfigs[$TMod.Name]
          if ($TCfg -is [Collections.IDictionary]) {
            & $TMod { param($Cfg) $Script:DumplingsPluginConfiguration = $Cfg } $TCfg
          }
        }
      }
    }
  }
  $QueueModule = Import-Module $ModulePath -PassThru
  & $QueueModule {
    param ($WorkerRuntime, $WorkerTargetId, $WorkerTransport)
    Invoke-MessageQueueTargetWorker -Runtime $WorkerRuntime -TargetId $WorkerTargetId -TransportDescriptor $WorkerTransport
  } $Runtime $TargetId $TransportDescriptor
} catch {
  # A fatal worker initialization error must release pending waiters immediately.
  $Runtime.Broker.CancelTarget($TargetId, "The message queue worker failed: $($_.Exception.Message)")
  throw
}
'@

function Import-MessageQueueBroker {
  <#
  .SYNOPSIS
    Load the process-wide message queue broker once across runspaces.
  #>
  param ()

  if (([System.Management.Automation.PSTypeName]'Dumplings.Messaging.MessageQueueDeferredReaper').Type) { return }
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '..' '..' 'Source' 'Managed' 'Messaging' 'MessageQueueBroker.cs') -ErrorAction Stop).FullName
  if (Get-Command -Name 'Import-DumplingsManagedAssembly' -CommandType Function, Alias -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name 'Dumplings.MessageQueueBroker' -Path @($SourcePath) -RequiredType @('Dumplings.Messaging.MessageQueueBroker', 'Dumplings.Messaging.MessageQueueDeferredReaper')
    return
  }

  $Mutex = [Threading.Mutex]::new($false, 'Local\Dumplings-MessageQueueBroker')
  $HasLock = $false
  try {
    try { $HasLock = $Mutex.WaitOne([timespan]::FromMinutes(2)) } catch [Threading.AbandonedMutexException] { $HasLock = $true }
    if (-not $HasLock) { throw 'Timed out while loading the message queue broker' }
    if (-not ([System.Management.Automation.PSTypeName]'Dumplings.Messaging.MessageQueueDeferredReaper').Type) {
      Add-Type -LiteralPath $SourcePath -ErrorAction Stop
    }
  } finally {
    if ($HasLock) { $Mutex.ReleaseMutex() }
    $Mutex.Dispose()
  }
}

Import-MessageQueueBroker

function Copy-MessageQueueConfigDictionary {
  param ([AllowNull()]$Source)

  if ($Source -isnot [Collections.IDictionary]) { return $null }
  $Copy = @{}
  foreach ($Entry in $Source.GetEnumerator()) {
    $Val = $Entry.Value
    $Copy[[string]$Entry.Key] = if ($Val -is [Collections.IDictionary]) {
      Copy-MessageQueueConfigDictionary -Source $Val
    } elseif ($Val -is [array]) {
      @($Val)
    } else {
      $Val
    }
  }
  return $Copy
}

function Get-MessageQueueModuleConfigSnapshot {
  param ([Parameter(Mandatory)][string]$ModuleName)

  $Mod = Get-Module -Name $ModuleName -ErrorAction Ignore | Select-Object -First 1
  if (-not $Mod) { return $null }
  $Raw = & $Mod { $Script:DumplingsPluginConfiguration }
  return Copy-MessageQueueConfigDictionary -Source $Raw
}

function New-MessageQueueRuntime {
  [OutputType([pscustomobject])]
  param ([System.Collections.IDictionary]$Storage)

  $HttpMod = Get-Module -Name Http -ErrorAction Ignore | Select-Object -First 1
  $HttpPath = if ($HttpMod -and $HttpMod.Path) { $HttpMod.Path } else { $null }
  $HttpConfig = Get-MessageQueueModuleConfigSnapshot -ModuleName 'Http'
  $TransportConfigs = @{}
  foreach ($TModName in @('Telegram', 'Matrix')) {
    $Snap = Get-MessageQueueModuleConfigSnapshot -ModuleName $TModName
    if ($null -ne $Snap) { $TransportConfigs[$TModName] = $Snap }
  }
  $Policies = @{}
  if (Get-Command -Name 'Get-NetworkHttpPolicy' -CommandType Function, Alias -ErrorAction Ignore) {
    foreach ($PName in @('telegram.account', 'telegram.chat', 'telegram.group', 'matrix.account', 'matrix.target')) {
      $Policies[$PName] = Get-NetworkHttpPolicy -Name $PName
    }
  }

  return [pscustomobject]@{
    Broker                     = [Dumplings.Messaging.MessageQueueBroker]::new()
    Workers                    = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    WorkerSyncRoot             = [object]::new()
    Cancellation               = [Threading.CancellationTokenSource]::new()
    Storage                    = $Storage
    NetworkLimiter             = $null
    HttpModulePath             = $HttpPath
    HttpConfig                 = $HttpConfig
    TransportConfigs           = $TransportConfigs
    NetworkPolicies            = $Policies
    IntervalSeconds            = $Script:DumplingsPluginConfiguration.IntervalSeconds
    MaximumRetryDelaySeconds   = $Script:DumplingsPluginConfiguration.MaximumRetryDelaySeconds
    MaximumTotalDelaySeconds   = $Script:DumplingsPluginConfiguration.MaximumTotalRetryDelaySeconds
    DefaultDrainTimeoutSeconds = $Script:DumplingsPluginConfiguration.DrainTimeoutSeconds
    Stopped                    = $false
  }
}

function Get-MessageQueueRuntime {
  <#
  .SYNOPSIS
    Get the runner-wide queue runtime or create a standalone fallback.
  #>
  [OutputType([pscustomobject])]
  param (
    [System.Collections.IDictionary]$Storage,
    [switch]$ExistingOnly
  )

  if (-not $PSBoundParameters.ContainsKey('Storage')) {
    $StorageVariable = Get-Variable -Name DumplingsStorage -Scope Global -ErrorAction SilentlyContinue
    $Storage = $StorageVariable ? $StorageVariable.Value : $null
  }

  if ($Storage -is [hashtable] -and $Storage.IsSynchronized) {
    [Threading.Monitor]::Enter($Storage.SyncRoot)
    try {
      if (-not $Storage.ContainsKey($Script:MessageQueueRuntimeStorageKey)) {
        if ($ExistingOnly) { return $null }
        $Storage[$Script:MessageQueueRuntimeStorageKey] = New-MessageQueueRuntime -Storage $Storage
      }
      return $Storage[$Script:MessageQueueRuntimeStorageKey]
    } finally {
      [Threading.Monitor]::Exit($Storage.SyncRoot)
    }
  }

  if ($ExistingOnly -and -not $Script:StandaloneMessageQueueRuntime) { return $null }
  if (-not $Script:StandaloneMessageQueueRuntime) { $Script:StandaloneMessageQueueRuntime = New-MessageQueueRuntime }
  return $Script:StandaloneMessageQueueRuntime
}

function Initialize-MessageQueue {
  <#
  .SYNOPSIS
    Initialize the process-wide queue before Dumplings workers start.
  #>
  param ([System.Collections.IDictionary]$Storage)

  $null = Get-MessageQueueRuntime -Storage $Storage
}

function Get-MessageQueueTargetId {
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][ValidateSet('Telegram', 'Matrix')][string]$Transport,
    [Parameter(Mandatory)][string[]]$Component
  )

  # Hash credentials together with the destination so neither is exposed through queue metadata.
  $CanonicalTarget = $Transport + "`0" + ($Component -join "`0")
  $Hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($CanonicalTarget))
  return "${Transport}:$([Convert]::ToHexString($Hash))"
}

function Get-LocalMessageQueueTransportDescriptor {
  param ([Parameter(Mandatory)][string]$Transport)

  $Registry = [AppDomain]::CurrentDomain.GetData('Dumplings.Messaging.TransportRegistry')
  if ($Registry -is [Collections.Concurrent.ConcurrentDictionary[string, object]]) {
    $Descriptor = $null
    if ($Registry.TryGetValue($Transport, [ref]$Descriptor)) {
      return $Descriptor
    }
  }
  return $null
}

function Start-MessageQueueTargetWorker {
  param (
    [Parameter(Mandatory)]$Runtime,
    [Parameter(Mandatory)][string]$TargetId
  )

  if ($Runtime.Workers.ContainsKey($TargetId)) { return }
  [Threading.Monitor]::Enter($Runtime.WorkerSyncRoot)
  try {
    if ($Runtime.Workers.ContainsKey($TargetId)) { return }
    if ($Runtime.Stopped -or -not $Runtime.Broker.IsAccepting) { throw 'The message queue is stopping' }
    if ($null -eq $Runtime.NetworkLimiter -and (Get-Command -Name 'Get-NetworkRateLimiter' -CommandType Function, Alias -ErrorAction Ignore)) {
      $Runtime.NetworkLimiter = if ($null -ne $Runtime.Storage) {
        Get-NetworkRateLimiter -Storage $Runtime.Storage
      } else {
        Get-NetworkRateLimiter
      }
      if (-not $Runtime.HttpModulePath) {
        $HttpMod = Get-Module -Name Http -ErrorAction Ignore | Select-Object -First 1
        if ($HttpMod -and $HttpMod.Path) { $Runtime.HttpModulePath = $HttpMod.Path }
      }
    }

    $Transport = $TargetId.Split(':', 2)[0]
    $TransportDescriptor = Get-LocalMessageQueueTransportDescriptor -Transport $Transport

    $Runspace = [runspacefactory]::CreateRunspace()
    $PowerShell = $null
    try {
      $Runspace.Open()
      $PowerShell = [powershell]::Create()
      $PowerShell.Runspace = $Runspace
      $null = $PowerShell.AddScript($Script:MessageQueueWorkerScript).
      AddArgument($Runtime).
      AddArgument($TargetId).
      AddArgument((Join-Path $PSScriptRoot 'MessageQueue.psm1')).
      AddArgument($TransportDescriptor)
      $AsyncResult = $PowerShell.BeginInvoke()
      $Runtime.Workers[$TargetId] = [pscustomobject]@{
        TargetId    = $TargetId
        PowerShell  = $PowerShell
        Runspace    = $Runspace
        AsyncResult = $AsyncResult
      }
    } catch {
      if ($PowerShell) { $PowerShell.Dispose() }
      $Runspace.Dispose()
      throw
    }
  } finally {
    [Threading.Monitor]::Exit($Runtime.WorkerSyncRoot)
  }
}

function Get-MessageQueueSession {
  param (
    [Parameter(Mandatory)][string]$Transport,
    [Parameter(Mandatory)][string]$SessionKey,
    [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, object]]$Sessions,
    $TransportDescriptor
  )

  if ($Sessions.ContainsKey($SessionKey)) {
    Write-Output -InputObject $Sessions[$SessionKey] -NoEnumerate
    return
  }
  $SessionType = if ($TransportDescriptor -and $TransportDescriptor.SessionType) {
    $TransportDescriptor.SessionType
  } else {
    [System.Collections.Generic.List[System.Tuple[string, string]]]
  }
  $Session = [Activator]::CreateInstance($SessionType)
  $Sessions[$SessionKey] = $Session
  Write-Output -InputObject $Session -NoEnumerate
}

function Invoke-MessageQueueTargetWorker {
  <#
  .SYNOPSIS
    Process one independently rate-limited transport target until its queue is complete.
  #>
  param (
    [Parameter(Mandatory)]$Runtime,
    [Parameter(Mandatory)][string]$TargetId,
    $TransportDescriptor
  )

  $Sessions = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  $RateLimitContext = [Dumplings.Messaging.MessageRateLimitContext]::new(
    [timespan]::FromSeconds([double]$Runtime.IntervalSeconds),
    [int]$Runtime.MaximumRetryDelaySeconds,
    [int]$Runtime.MaximumTotalDelaySeconds,
    $Runtime.Cancellation.Token
  )
  if ($null -ne $Runtime.NetworkLimiter) {
    $RateLimitContext | Add-Member -MemberType NoteProperty -Name NetworkLimiter -Value $Runtime.NetworkLimiter -Force
    $RateLimitContext | Add-Member -MemberType NoteProperty -Name NetworkPolicies -Value $Runtime.NetworkPolicies -Force
    $RateLimitContext | Add-Member -MemberType NoteProperty -Name CancellationToken -Value $Runtime.Cancellation.Token -Force
    $RateLimitContext | Add-Member -MemberType NoteProperty -Name IntervalSeconds -Value ([double]$Runtime.IntervalSeconds) -Force
  }

  while ($true) {
    try {
      $WorkItem = $Runtime.Broker.Take($TargetId, $Runtime.Cancellation.Token)
    } catch [OperationCanceledException] {
      break
    }
    if (-not $WorkItem) { break }

    $Payload = [Collections.IDictionary]$WorkItem.Payload
    try {
      $Descriptor = $TransportDescriptor ?? (Get-LocalMessageQueueTransportDescriptor -Transport $WorkItem.Ticket.Transport)
      if (-not $Descriptor -or [string]::IsNullOrWhiteSpace([string]$Descriptor.SendCommand)) {
        throw "No messaging transport is registered for '$($WorkItem.Ticket.Transport)'."
      }
      $Parameters = @{}
      foreach ($Entry in $Payload.GetEnumerator()) { $Parameters[$Entry.Key] = $Entry.Value }
      if (-not [string]::IsNullOrWhiteSpace($WorkItem.Ticket.SessionKey)) {
        $Parameters.Session = Get-MessageQueueSession -Transport $WorkItem.Ticket.Transport `
          -SessionKey $WorkItem.Ticket.SessionKey -Sessions $Sessions -TransportDescriptor $Descriptor
      }
      $Parameters.RateLimitContext = $RateLimitContext

      $null = & $Descriptor.SendCommand @Parameters
      $Runtime.Broker.Complete($WorkItem, $true, $null)
    } catch [OperationCanceledException] {
      $Runtime.Broker.CancelWorkItem($WorkItem, 'The message queue was cancelled before the request completed.')
    } catch {
      $ErrorMessage = [string]$_.Exception.Message
      if ($Payload.Contains('Token') -and -not [string]::IsNullOrEmpty([string]$Payload.Token)) {
        $ErrorMessage = $ErrorMessage.Replace([string]$Payload.Token, '<redacted>')
      }
      $Runtime.Broker.Complete($WorkItem, $false, $ErrorMessage)
    }
  }
}

function Add-MessageQueueRequest {
  [OutputType([Dumplings.Messaging.MessageQueueTicket])]
  param (
    [Parameter(Mandatory)][ValidateSet('Telegram', 'Matrix')][string]$Transport,
    [Parameter(Mandatory)][string]$TargetId,
    [AllowNull()][string]$QueueKey,
    [AllowNull()][string]$SessionKey,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Payload
  )

  if ((Get-Command -Name Test-DumplingsCoordinatorRpc -CommandType Function, Alias -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc)) {
    $PlainPayload = [ordered]@{}
    foreach ($Entry in $Payload.GetEnumerator()) { $PlainPayload[[string]$Entry.Key] = $Entry.Value }
    $Response = Invoke-DumplingsCoordinatorRpc -Method 'messaging.enqueue' -Params @{
      Transport  = $Transport
      TargetId   = $TargetId
      QueueKey   = $QueueKey
      SessionKey = $SessionKey
      Payload    = $PlainPayload
    }
    $RemoteTicket = [Dumplings.Messaging.MessageQueueTicket]::CreateRemote(
      [guid]$Response['RequestId'],
      $Transport,
      $TargetId,
      $QueueKey,
      $SessionKey
    )
    if ($Response.ContainsKey('State') -and -not [string]::IsNullOrWhiteSpace([string]$Response['State'])) {
      [Nullable[guid]]$SupersededBy = if ($Response.ContainsKey('SupersededByRequestId') -and -not [string]::IsNullOrWhiteSpace([string]$Response['SupersededByRequestId'])) {
        [guid]$Response['SupersededByRequestId']
      } else { $null }
      $RemoteTicket.SyncRemoteState([Dumplings.Messaging.MessageQueueRequestState]$Response['State'], $Response['ErrorMessage'], $SupersededBy)
    }
    return $RemoteTicket
  }

  $Runtime = Get-MessageQueueRuntime
  $Ticket = $Runtime.Broker.Enqueue($Transport, $TargetId, $QueueKey, $SessionKey, $Payload)
  try {
    Start-MessageQueueTargetWorker -Runtime $Runtime -TargetId $TargetId
  } catch {
    # A worker startup failure must not leave a request pending forever.
    $Runtime.Broker.CancelTarget($TargetId, "The message queue worker could not start: $($_.Exception.Message)")
    throw
  }
  return $Ticket
}

function Send-QueuedTelegramMessage {
  <#
  .SYNOPSIS
    Queue a Telegram message without blocking the caller.
  .PARAMETER QueueKey
    Replace an older pending request with the same target and key.
  .PARAMETER SessionKey
    Reuse a queue-owned Telegram message session for edits.
  #>
  [CmdletBinding(DefaultParameterSetName = 'PlainText')]
  [OutputType([Dumplings.Messaging.MessageQueueTicket])]
  param (
    [Parameter(Mandatory, ValueFromPipeline)][AllowEmptyString()][string]$Message,
    [Parameter(DontShow, ParameterSetName = 'PlainText')][switch]$AsPlainText,
    [Parameter(ParameterSetName = 'HTML')][switch]$AsHtml,
    [Parameter(ParameterSetName = 'Markdown')][switch]$AsMarkdown,
    [AllowNull()][string]$QueueKey,
    [AllowNull()][string]$SessionKey,
    [ValidateNotNullOrWhiteSpace()][string]$ChatID = $Env:TG_CHAT_ID,
    [ValidateNotNullOrWhiteSpace()][string]$Token = $Env:TG_BOT_TOKEN,
    [ValidateRange(16, 4096)][int]$MaximumMessageLength = 4096
  )

  process {
    $null = $AsPlainText.IsPresent
    $Payload = [ordered]@{
      Message              = $Message
      ChatID               = $ChatID
      Token                = $Token
      MaximumMessageLength = $MaximumMessageLength
    }
    if ($AsHtml) { $Payload.AsHtml = $true }
    if ($AsMarkdown) { $Payload.AsMarkdown = $true }
    $TargetId = Get-MessageQueueTargetId -Transport Telegram -Component @($Token, $ChatID)
    Add-MessageQueueRequest -Transport Telegram -TargetId $TargetId -QueueKey $QueueKey -SessionKey $SessionKey -Payload $Payload
  }
}

function Send-QueuedMatrixMessage {
  <#
  .SYNOPSIS
    Queue a Matrix message without blocking the caller.
  .PARAMETER QueueKey
    Replace an older pending request with the same target and key.
  .PARAMETER SessionKey
    Reuse a queue-owned Matrix message session for edits and redactions.
  #>
  [CmdletBinding(DefaultParameterSetName = 'PlainText')]
  [OutputType([Dumplings.Messaging.MessageQueueTicket])]
  param (
    [Parameter(Mandatory, ValueFromPipeline)][AllowEmptyString()][string]$Message,
    [Parameter(DontShow, ParameterSetName = 'PlainText')][switch]$AsPlainText,
    [Parameter(ParameterSetName = 'HTML')][switch]$AsHtml,
    [Parameter(ParameterSetName = 'Markdown')][switch]$AsMarkdown,
    [AllowNull()][string]$QueueKey,
    [AllowNull()][string]$SessionKey,
    [ValidateNotNullOrWhiteSpace()][string]$RoomID = $Env:MT_ROOM_ID,
    [ValidateNotNullOrWhiteSpace()][string]$HomeServer = $Env:MT_HOME_SERVER ?? 'https://matrix-client.matrix.org',
    [ValidateNotNullOrWhiteSpace()][string]$Token = $Env:MT_BOT_TOKEN,
    [ValidateRange(16, [int]::MaxValue)][int]$MaximumMessageLength = 4000,
    [switch]$AllowUnencryptedInEncryptedRoom
  )

  process {
    $null = $AsPlainText.IsPresent
    $NormalizedHomeServer = $HomeServer.TrimEnd('/')
    $Payload = [ordered]@{
      Message              = $Message
      RoomID               = $RoomID
      HomeServer           = $NormalizedHomeServer
      Token                = $Token
      MaximumMessageLength = $MaximumMessageLength
    }
    if ($AsHtml) { $Payload.AsHtml = $true }
    if ($AsMarkdown) { $Payload.AsMarkdown = $true }
    if ($AllowUnencryptedInEncryptedRoom) { $Payload.AllowUnencryptedInEncryptedRoom = $true }
    $TargetId = Get-MessageQueueTargetId -Transport Matrix -Component @($Token, $NormalizedHomeServer, $RoomID)
    Add-MessageQueueRequest -Transport Matrix -TargetId $TargetId -QueueKey $QueueKey -SessionKey $SessionKey -Payload $Payload
  }
}

function Wait-MessageQueueRequest {
  <#
  .SYNOPSIS
    Wait for an asynchronous message request and return its final ticket.
  #>
  [OutputType([Dumplings.Messaging.MessageQueueTicket])]
  param (
    [Parameter(Mandatory, ValueFromPipeline)][Dumplings.Messaging.MessageQueueTicket]$Ticket,
    [ValidateRange(-1, [int]::MaxValue)][int]$TimeoutSeconds = -1
  )

  process {
    if ($Ticket.IsRemote) {
      $Deadline = if ($TimeoutSeconds -lt 0) { [DateTime]::MaxValue } else { [DateTime]::UtcNow.AddSeconds($TimeoutSeconds) }
      while ($true) {
        $PollTimeoutMs = if ($TimeoutSeconds -lt 0) {
          15000
        } elseif ($TimeoutSeconds -eq 0) {
          1000
        } else {
          $RemMs = [int][Math]::Ceiling(($Deadline - [DateTime]::UtcNow).TotalMilliseconds)
          [Math]::Clamp($RemMs, 100, 15000)
        }
        $StateRes = Invoke-DumplingsCoordinatorRpc -Method 'messaging.ticket-state' -Params @{ RequestId = $Ticket.RequestId.ToString() } -TimeoutMilliseconds $PollTimeoutMs
        if (-not $StateRes -or -not [bool]$StateRes['Found']) {
          throw [InvalidOperationException]::new("Coordinator message queue ticket '$($Ticket.RequestId)' was not found.")
        }
        $ParsedState = [Dumplings.Messaging.MessageQueueRequestState]$StateRes['State']
        [Nullable[guid]]$SupersededBy = if ($StateRes.ContainsKey('SupersededByRequestId') -and -not [string]::IsNullOrWhiteSpace([string]$StateRes['SupersededByRequestId'])) {
          [guid]$StateRes['SupersededByRequestId']
        } else { $null }
        $Ticket.SyncRemoteState($ParsedState, $StateRes['ErrorMessage'], $SupersededBy)
        if ($Ticket.IsCompleted) { break }
        if ($TimeoutSeconds -eq 0 -or [DateTime]::UtcNow -ge $Deadline) {
          throw [TimeoutException]::new("Timed out waiting for message queue request '$($Ticket.RequestId)'.")
        }
        [Threading.Thread]::Sleep(25)
      }
    } else {
      $Timeout = $TimeoutSeconds -lt 0 ? [Threading.Timeout]::InfiniteTimeSpan : [timespan]::FromSeconds($TimeoutSeconds)
      if (-not $Ticket.Wait($Timeout)) { throw [TimeoutException]::new("Timed out waiting for message queue request '$($Ticket.RequestId)'.") }
    }
    if ($Ticket.State -in @('Failed', 'Cancelled')) {
      throw [InvalidOperationException]::new("Message queue request '$($Ticket.RequestId)' ended as $($Ticket.State): $($Ticket.ErrorMessage)")
    }
    return $Ticket
  }
}

function Stop-MessageQueue {
  <#
  .SYNOPSIS
    Stop accepting queued messages, drain workers, and report background failures.
  #>
  [CmdletBinding()]
  param (
    [System.Collections.IDictionary]$Storage,
    [ValidateRange(1, [int]::MaxValue)][int]$DrainTimeoutSeconds,
    [switch]$StopAcceptingOnly
  )

  $RuntimeArguments = @{ ExistingOnly = $true }
  if ($PSBoundParameters.ContainsKey('Storage')) { $RuntimeArguments.Storage = $Storage }
  $Runtime = Get-MessageQueueRuntime @RuntimeArguments
  if (-not $Runtime) { return }

  $Runtime.Broker.CompleteAdding()
  if ($StopAcceptingOnly) { return }
  if ($Runtime.Stopped) { return }
  $Runtime.Stopped = $true

  if (-not $PSBoundParameters.ContainsKey('DrainTimeoutSeconds')) {
    $DrainTimeoutSeconds = [int]$Runtime.DefaultDrainTimeoutSeconds
  }
  $Deadline = [DateTime]::UtcNow.AddSeconds($DrainTimeoutSeconds)
  $Drained = $Runtime.Broker.WaitForIdle([timespan]::FromSeconds($DrainTimeoutSeconds))
  if (-not $Drained) {
    # Immediately complete all pending and active tickets as Cancelled so callers unblock at the deadline.
    $Runtime.Broker.CancelAllUnfinished("The message queue did not drain within ${DrainTimeoutSeconds} seconds.")
    $Runtime.Cancellation.Cancel()
    foreach ($Worker in $Runtime.Workers.Values) {
      if (-not $Worker.AsyncResult.IsCompleted) {
        try { $null = $Worker.PowerShell.BeginStop($null, $null) } catch {}
      }
    }
  }

  $WorkerErrors = [System.Collections.Generic.List[string]]::new()
  $UnfinishedWorkers = 0
  $Reaper = [Dumplings.Messaging.MessageQueueDeferredReaper]::new($Runtime.Cancellation)
  # Use ONE shared absolute deadline across all workers (never adding per-worker floors past the deadline).
  # When already timed out, allow at most one shared 50 ms grace window for cooperatively cancelled workers.
  $JoinDeadline = if ($Drained) { $Deadline } else { [DateTime]::UtcNow.AddMilliseconds(50) }
  foreach ($Worker in $Runtime.Workers.Values) {
    $Remaining = $JoinDeadline - [DateTime]::UtcNow
    if ($Remaining -lt [timespan]::Zero) { $Remaining = [timespan]::Zero }
    if (-not $Worker.AsyncResult.IsCompleted -and -not $Worker.AsyncResult.AsyncWaitHandle.WaitOne($Remaining)) {
      $UnfinishedWorkers++
      try { $null = $Worker.PowerShell.BeginStop($null, $null) } catch {}
      $Reaper.Register($Worker.AsyncResult, $Worker.PowerShell, $Worker.Runspace)
      $WorkerErrors.Add("Worker '$($Worker.TargetId)' did not stop before the drain timeout.")
      continue
    }
    try { $null = $Worker.PowerShell.EndInvoke($Worker.AsyncResult) } catch { $WorkerErrors.Add("Worker '$($Worker.TargetId)' failed: $($_.Exception.Message)") }
    try { $Worker.PowerShell.Dispose() } catch {}
    try { $Worker.Runspace.Dispose() } catch {}
  }

  $Runtime.Broker.CancelAllUnfinished("The message queue did not drain within ${DrainTimeoutSeconds} seconds.")

  $ProblemTickets = @($Runtime.Broker.GetTickets() | Where-Object State -In @('Failed', 'Cancelled'))
  if ($ProblemTickets.Count -gt 0 -or $WorkerErrors.Count -gt 0) {
    $Examples = @($ProblemTickets | Select-Object -First 5 | ForEach-Object { "$($_.Transport)/$($_.RequestId): $($_.ErrorMessage)" })
    $Details = @($Examples) + @($WorkerErrors)
    Write-Warning "The message queue stopped with $($ProblemTickets.Count) failed or unsent request(s). $($Details -join ' | ')"
  }

  $Runtime.Cancellation.Cancel()
  # Seal disposes CancellationTokenSource immediately when $UnfinishedWorkers -eq 0, or once the last detached worker exits.
  $Reaper.Seal()
  $Runtime.Broker.Dispose()
  $Runtime.Workers.Clear()

  if ($Storage -is [hashtable] -and $Storage.IsSynchronized) {
    [Threading.Monitor]::Enter($Storage.SyncRoot)
    try { $Storage.Remove($Script:MessageQueueRuntimeStorageKey) } finally { [Threading.Monitor]::Exit($Storage.SyncRoot) }
  } elseif ($Runtime -eq $Script:StandaloneMessageQueueRuntime) {
    $Script:StandaloneMessageQueueRuntime = $null
  }
}

Export-ModuleMember -Function Send-QueuedTelegramMessage, Send-QueuedMatrixMessage, Wait-MessageQueueRequest, Stop-MessageQueue
