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
