#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$PluginRoot = $PSScriptRoot
$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PluginRoot 'Defaults.psd1')

@{
  Apply = {
    param($Context, $Config)
    $Effective = @{}
    foreach ($Key in $Defaults.Keys) { $Effective[$Key] = $Defaults[$Key] }
    if ($Config -is [Collections.IDictionary]) {
      foreach ($Key in $Config.Keys) { $Effective[$Key] = $Config[$Key] }
    }

    $LogLimit = [int]$Effective['TaskStatusLogLimit']
    $TextLimit = [int]$Effective['TaskStatusTextLimit']
    $ErrorLimit = [int]$Effective['TaskStatusErrorLimit']
    $MaxRecordBytes = [int]$Effective['TaskStatusMaxRecordBytes']
    $FullRuns = [int]$Effective['HistoryFullRuns']
    $CompactRuns = [int]$Effective['HistoryCompactRuns']
    $MaxAgeDays = [int]$Effective['HistoryMaxAgeDays']
    $MaxTotalBytes = [long]$Effective['HistoryMaxTotalBytes']
    $OutputSubdir = [string]$Effective['OutputSubdirectory']

    if ($LogLimit -lt 1 -or $TextLimit -lt 1 -or $ErrorLimit -lt 1 -or $MaxRecordBytes -lt 1024) {
      throw 'Host.StatusReport requires positive TaskStatus limits (TaskStatusMaxRecordBytes >= 1024).'
    }
    if ($FullRuns -lt 1 -or $CompactRuns -lt 1 -or $FullRuns -gt $CompactRuns -or $MaxAgeDays -lt 1 -or $MaxTotalBytes -lt 65536) {
      throw "Host.StatusReport requires valid history limits with HistoryFullRuns ($FullRuns) <= HistoryCompactRuns ($CompactRuns)."
    }
    if ([string]::IsNullOrWhiteSpace($OutputSubdir) -or [IO.Path]::IsPathRooted($OutputSubdir) -or
      $OutputSubdir -match '(^|[\\/])\.\.($|[\\/])' -or $OutputSubdir -cnotmatch '\A[A-Za-z0-9._-]+(?:[/\\][A-Za-z0-9._-]+)*\z') {
      throw "Host.StatusReport OutputSubdirectory must be a safe relative directory path: '$OutputSubdir'."
    }

    $StatusReportModule = Join-Path $PluginRoot 'Libraries/Reporting/StatusReport.psm1'
    $InstanceToken = [guid]::NewGuid().ToString('N')

    $Context.On('runner:starting', {
        param($EventContext)
        $Storage = $EventContext.Storage
        if ($Storage -is [Collections.IDictionary]) {
          $ExistingOwner = if ($Storage.Contains('__DumplingsStatusReportOwner')) { $Storage['__DumplingsStatusReportOwner'] } else { $null }
          if ($ExistingOwner -and $ExistingOwner -cne $InstanceToken) {
            throw 'Multiple Host.StatusReport instances cannot be active in the same runner.'
          }
          $Storage['__DumplingsStatusReportOwner'] = $InstanceToken
        }

        if ($EventContext.Contains('CoordinatorRpc') -and $null -ne $EventContext.CoordinatorRpc -and (Get-Command -Name Register-DumplingsCoordinatorRpcHandler -ErrorAction Ignore)) {
          $CoordinatorStorage = $EventContext.Storage
          $LocalModule = $StatusReportModule
          $LocalLogLimit = $LogLimit
          $LocalTextLimit = $TextLimit
          $LocalErrorLimit = $ErrorLimit
          $LocalMaxRecordBytes = $MaxRecordBytes

          Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'status.record-task' -Handler {
            param($Params)
            $Name = [string]$Params['TaskName']
            $Incoming = $Params['Record']
            if ([string]::IsNullOrWhiteSpace($Name) -or $Incoming -isnot [Collections.IDictionary]) {
              throw 'status.record-task requires TaskName and Record.'
            }
            $StatusMod = Import-Module $LocalModule -Scope Local -PassThru -ErrorAction Stop
            & $StatusMod {
              param($S, $TaskName, $Rec, $LL, $TL, $EL, $MB)
              Set-DumplingsTaskStatusFromRpc -Storage $S -TaskName $TaskName -Record $Rec -LogLimit $LL -TextLimit $TL -ErrorLimit $EL -MaxRecordBytes $MB
            } $CoordinatorStorage $Name $Incoming $LocalLogLimit $LocalTextLimit $LocalErrorLimit $LocalMaxRecordBytes
            return @{ Recorded = $true }
          }.GetNewClosure()
        }
      }.GetNewClosure())

    $Context.On('task:completed', {
        param($EventContext)
        try {
          $WorkerNameVal = if ($EventContext.Contains('WorkerName')) { [string]$EventContext.WorkerName } else { $null }
          Import-Module $StatusReportModule -Scope Local -ErrorAction Stop
          Register-DumplingsTaskStatus -Storage $EventContext.Storage -TaskName $EventContext.TaskName -Task $EventContext.Task -InvocationError $EventContext.InvocationError -WorkerName $WorkerNameVal -LogLimit $LogLimit -TextLimit $TextLimit -ErrorLimit $ErrorLimit -MaxRecordBytes $MaxRecordBytes
        } catch {
          Write-Warning "Failed to record the status of task '$($EventContext.TaskName)': $($_.Exception.Message)"
        }
      }.GetNewClosure())

    $Context.On('worker:process-exited', {
        param($EventContext)
        try {
          if (-not $EventContext.Contains('Storage') -or $null -eq $EventContext.Storage) { return }
          $TaskNameVal = if ($EventContext.Contains('TaskName')) { [string]$EventContext.TaskName } else { $null }
          $WorkerNameVal = if ($EventContext.Contains('WorkerName')) { [string]$EventContext.WorkerName } else { $null }
          $OutcomeVal = if ($EventContext.Contains('Outcome')) { [string]$EventContext.Outcome } else { $null }
          Import-Module $StatusReportModule -Scope Local -ErrorAction Stop
          Register-DumplingsWorkerExitStatus -Storage $EventContext.Storage -TaskName $TaskNameVal -WorkerName $WorkerNameVal -Outcome $OutcomeVal -LogLimit $LogLimit -TextLimit $TextLimit -ErrorLimit $ErrorLimit -MaxRecordBytes $MaxRecordBytes
        } catch {
          Write-Warning "Failed to synthesize worker-exit status for task '$($EventContext.TaskName)': $($_.Exception.Message)"
        }
      }.GetNewClosure())

    $Context.On('runner:stopping', {
        param($EventContext)
        try {
          if ($EventContext.Contains('TaskStates') -and $null -ne $EventContext.TaskStates) {
            try {
              Import-Module $StatusReportModule -Scope Local -ErrorAction Stop
              $null = Export-DumplingsTaskStatusReport -TaskStates $EventContext.TaskStates -Storage $EventContext.Storage -OutputPath $EventContext.OutputPath -StopReason ([string]$EventContext.StopReason) -ErrorLimit $ErrorLimit -OutputSubdirectory $OutputSubdir
            } catch {
              Write-Warning "Failed to export the task status report: $($_.Exception.Message)"
            }
          }
        } finally {
          if ($EventContext.Contains('Storage') -and $EventContext.Storage -is [Collections.IDictionary] -and $EventContext.Storage.Contains('__DumplingsStatusReportOwner')) {
            if ($EventContext.Storage['__DumplingsStatusReportOwner'] -ceq $InstanceToken) {
              $EventContext.Storage.Remove('__DumplingsStatusReportOwner')
            }
          }
        }
      }.GetNewClosure())
  }.GetNewClosure()
}
