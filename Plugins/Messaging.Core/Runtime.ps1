#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/Messaging/MessageQueue.psm1')
$BaseApply = $Definition.Apply
$PluginRoot = $PSScriptRoot
$Definition.Apply = {
  param($Context, $Config)
  & $BaseApply $Context $Config
  $ImportQueueScript = Join-Path $PluginRoot 'Libraries/Messaging/Import-MessageQueue.ps1'
  $StatusReportModule = Join-Path $PluginRoot 'Libraries/Messaging/StatusReport.psm1'

  $Context.On('runner:starting', {
      param($EventContext)
      $Queue = . $ImportQueueScript
      & $Queue {
        param ($Storage)
        Initialize-MessageQueue -Storage $Storage
      } $EventContext.Storage

      if ($EventContext.Contains('CoordinatorRpc') -and $null -ne $EventContext.CoordinatorRpc -and (Get-Command -Name Register-DumplingsCoordinatorRpcHandler -ErrorAction Ignore)) {
        $CoordinatorStorage = $EventContext.Storage
        $LocalStatusReportModule = $StatusReportModule
        $RemoteTickets = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)

        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'messaging.enqueue' -Handler {
          param($Params)
          $TransportName = [string]$Params['Transport']
          $Ticket = & $Queue {
            param($Storage, $Transport, $TargetId, $QueueKey, $SessionKey, $Payload)
            $Runtime = Get-MessageQueueRuntime -Storage $Storage
            $Enqueued = $Runtime.Broker.Enqueue($Transport, $TargetId, $QueueKey, $SessionKey, $Payload)
            try {
              Start-MessageQueueTargetWorker -Runtime $Runtime -TargetId $TargetId
            } catch {
              $Runtime.Broker.CancelTarget($TargetId, "The message queue worker could not start: $($_.Exception.Message)")
              throw
            }
            return $Enqueued
          } $CoordinatorStorage $TransportName ([string]$Params['TargetId']) $Params['QueueKey'] $Params['SessionKey'] $Params['Payload']
          $RemoteTickets[$Ticket.RequestId.ToString()] = $Ticket
          return @{
            RequestId             = $Ticket.RequestId.ToString()
            Transport             = $Ticket.Transport
            TargetId              = $Ticket.TargetId
            QueueKey              = $Ticket.QueueKey
            SessionKey            = $Ticket.SessionKey
            State                 = [string]$Ticket.State
            ErrorMessage          = $Ticket.ErrorMessage
            SupersededByRequestId = if ($null -ne $Ticket.SupersededByRequestId) { $Ticket.SupersededByRequestId.ToString() } else { $null }
          }
        }.GetNewClosure()

        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'messaging.ticket-state' -Handler {
          param($Params)
          $ReqId = [string]$Params['RequestId']
          $Ticket = $null
          if ([string]::IsNullOrWhiteSpace($ReqId) -or -not $RemoteTickets.TryGetValue($ReqId, [ref]$Ticket)) {
            return @{ Found = $false }
          }
          return @{
            Found                 = $true
            State                 = [string]$Ticket.State
            ErrorMessage          = $Ticket.ErrorMessage
            IsCompleted           = [bool]$Ticket.IsCompleted
            SupersededByRequestId = if ($null -ne $Ticket.SupersededByRequestId) { $Ticket.SupersededByRequestId.ToString() } else { $null }
          }
        }.GetNewClosure()

        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'messaging.record-status' -Handler {
          param($Params)
          $Name = [string]$Params['TaskName']
          $Incoming = $Params['Record']
          if ([string]::IsNullOrWhiteSpace($Name) -or $Incoming -isnot [Collections.IDictionary]) {
            throw 'messaging.record-status requires TaskName and Record.'
          }
          $StatusModule = Import-Module $LocalStatusReportModule -Scope Local -PassThru -ErrorAction Stop
          $Bounded = [ordered]@{
            Identifier     = $Incoming['Identifier']
            Version        = $Incoming['Version']
            RealVersion    = $Incoming['RealVersion']
            PackageVersion = $Incoming['PackageVersion']
            Statuses       = [string[]]@($Incoming['Statuses'] | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
            Logs           = [string[]]@($Incoming['Logs'] | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
            Error          = $Incoming['Error']
            ErrorCategory  = $Incoming['ErrorCategory']
          }
          & $StatusModule {
            param($Storage, $TaskName, $Record)
            (Get-DumplingsTaskStatusStore -Storage $Storage)[$TaskName] = $Record
          } $CoordinatorStorage $Name $Bounded
          return @{ Recorded = $true }
        }.GetNewClosure()
      }
    }.GetNewClosure())

  $Context.On('task:completed', {
      param($EventContext)
      # Capture the settled outcome, including errors from other plugins' cleanup.
      try {
        Import-Module $StatusReportModule -Scope Local -ErrorAction Stop
        Register-DumplingsTaskStatus -Storage $EventContext.Storage -TaskName $EventContext.TaskName -Task $EventContext.Task -InvocationError $EventContext.InvocationError
      } catch {
        Write-Warning "Failed to record the status of task '$($EventContext.TaskName)': $($_.Exception.Message)"
      }
    }.GetNewClosure())

  $Context.On('worker:before-forced-stop', {
      param($EventContext)
      try {
        $null = . $ImportQueueScript
        Stop-MessageQueue -Storage $EventContext.Storage -StopAcceptingOnly
      } catch {
        Write-Warning "Message queue cleanup failed: $_"
      }
    }.GetNewClosure())

  $Context.On('runner:stopping', {
      param($EventContext)
      try {
        $null = . $ImportQueueScript
        Stop-MessageQueue -Storage $EventContext.Storage
      } catch {
        Write-Warning "Message queue cleanup failed: $_"
      }

      if ($EventContext.Contains('TaskStates') -and $null -ne $EventContext.TaskStates) {
        try {
          Import-Module $StatusReportModule -Scope Local -ErrorAction Stop
          $null = Export-DumplingsTaskStatusReport -TaskStates $EventContext.TaskStates -Storage $EventContext.Storage -OutputPath $EventContext.OutputPath -StopReason ([string]$EventContext.StopReason)
        } catch {
          Write-Warning "Failed to export the task status report: $($_.Exception.Message)"
        }
      }
    }.GetNewClosure())
}.GetNewClosure()
$Definition
