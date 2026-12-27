#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')
$SamplerSourcePath = Join-Path $PSScriptRoot 'Source/Managed/Telemetry/TelemetrySampler.cs'
$TelegramSinkSourcePath = Join-Path $PSScriptRoot 'Source/Managed/Telemetry/TelemetryTelegramSink.cs'

@{
  Provides = @('host.telemetry')
  Requires = @{
    'core.host' = $null
  }
  Apply    = {
    param($Context, $Config)
    $HostContext = $Context.Services['core.host']
    $ConfigEnabled = if ($Config -and $Config.Contains('Enabled')) { [bool]$Config['Enabled'] } else { [bool]$Defaults.Enabled }
    $SampleIntervalMs = if ($Config -and $Config.Contains('SampleIntervalMs')) { [int]$Config['SampleIntervalMs'] } else { [int]$Defaults.SampleIntervalMs }
    $MaxSamples = if ($Config -and $Config.Contains('MaxSamples')) { [int]$Config['MaxSamples'] } else { [int]$Defaults.MaxSamples }
    $WriteSamples = if ($Config -and $Config.Contains('WriteSamples')) { [bool]$Config['WriteSamples'] } else { [bool]$Defaults.WriteSamples }
    $OutputFileName = if ($Config -and $Config.Contains('OutputFileName') -and -not [string]::IsNullOrWhiteSpace([string]$Config['OutputFileName'])) {
      [string]$Config['OutputFileName']
    } else { [string]$Defaults.OutputFileName }
    $SamplesFileName = if ($Config -and $Config.Contains('SamplesFileName') -and -not [string]::IsNullOrWhiteSpace([string]$Config['SamplesFileName'])) {
      [string]$Config['SamplesFileName']
    } else { [string]$Defaults.SamplesFileName }
    $ConsoleHeartbeat = if ($Config -and $Config.Contains('ConsoleHeartbeat')) { [bool]$Config['ConsoleHeartbeat'] } else { [bool]$Defaults.ConsoleHeartbeat }
    $ConsoleHeartbeatIntervalMs = if ($Config -and $Config.Contains('ConsoleHeartbeatIntervalMs')) { [int]$Config['ConsoleHeartbeatIntervalMs'] } else { [int]$Defaults.ConsoleHeartbeatIntervalMs }
    $MemoryWarningPercent = if ($Config -and $Config.Contains('MemoryWarningPercent')) { [int]$Config['MemoryWarningPercent'] } else { [int]$Defaults.MemoryWarningPercent }
    $TopSlowTasksCount = if ($Config -and $Config.Contains('TopSlowTasksCount')) { [int]$Config['TopSlowTasksCount'] } else { [int]$Defaults.TopSlowTasksCount }
    $SlowTaskHeartbeatThresholdMs = if ($Config -and $Config.Contains('SlowTaskHeartbeatThresholdMs')) { [int]$Config['SlowTaskHeartbeatThresholdMs'] } else { [int]$Defaults.SlowTaskHeartbeatThresholdMs }
    $SlowTaskHeartbeatIntervalMs = if ($Config -and $Config.Contains('SlowTaskHeartbeatIntervalMs')) { [int]$Config['SlowTaskHeartbeatIntervalMs'] } else { [int]$Defaults.SlowTaskHeartbeatIntervalMs }
    $TelegramHeartbeat = if ($Config -and $Config.Contains('TelegramHeartbeat')) { [bool]$Config['TelegramHeartbeat'] } else { [bool]$Defaults.TelegramHeartbeat }
    $TelegramHeartbeatIntervalMs = if ($Config -and $Config.Contains('TelegramHeartbeatIntervalMs')) { [int]$Config['TelegramHeartbeatIntervalMs'] } else { [int]$Defaults.TelegramHeartbeatIntervalMs }
    $TelegramHighMemoryIntervalMs = if ($Config -and $Config.Contains('TelegramHighMemoryIntervalMs')) { [int]$Config['TelegramHighMemoryIntervalMs'] } else { [int]$Defaults.TelegramHighMemoryIntervalMs }
    $TelegramRequestTimeoutMs = if ($Config -and $Config.Contains('TelegramRequestTimeoutMs')) { [int]$Config['TelegramRequestTimeoutMs'] } else { [int]$Defaults.TelegramRequestTimeoutMs }
    $TelegramShutdownTimeoutMs = if ($Config -and $Config.Contains('TelegramShutdownTimeoutMs')) { [int]$Config['TelegramShutdownTimeoutMs'] } else { [int]$Defaults.TelegramShutdownTimeoutMs }
    $DiskMonitorPath = if ($HostContext -and $HostContext.Contains('CachePath') -and -not [string]::IsNullOrWhiteSpace([string]$HostContext['CachePath'])) {
      [string]$HostContext['CachePath']
    } else {
      [IO.Path]::GetTempPath()
    }

    $HostMeasure = $HostContext -and $HostContext.Contains('MeasurePerformance') -and [bool]$HostContext['MeasurePerformance']
    $Enabled = $ConfigEnabled -or $HostMeasure

    $Recorder = $null
    $Sampler = $null
    $ObserverSubscription = $null
    $PriorPerformance = if ($HostContext -and $HostContext.Contains('Performance')) { $HostContext['Performance'] } else { $null }
    $Storage = if ($HostContext -and $HostContext.Contains('Storage')) { $HostContext['Storage'] } else { $null }
    $HadStoragePerf = $Storage -is [Collections.IDictionary] -and $Storage.Contains('__DumplingsPerformance')
    $PriorStoragePerf = if ($HadStoragePerf) { $Storage['__DumplingsPerformance'] } else { $null }
    $HadStorageSampler = $Storage -is [Collections.IDictionary] -and $Storage.Contains('__DumplingsTelemetrySampler')
    $PriorStorageSampler = if ($HadStorageSampler) { $Storage['__DumplingsTelemetrySampler'] } else { $null }
    $HadStorageTgSink = $Storage -is [Collections.IDictionary] -and $Storage.Contains('__DumplingsTelemetryTelegramSink')
    $PriorStorageTgSink = if ($HadStorageTgSink) { $Storage['__DumplingsTelemetryTelegramSink'] } else { $null }

    if ($Enabled) {
      if ($null -ne $PriorPerformance) {
        $Recorder = $PriorPerformance
      } elseif (Get-Command -Name New-DumplingsPerformanceRecorder -CommandType Function, Alias -ErrorAction Ignore) {
        $Recorder = New-DumplingsPerformanceRecorder
      }
      if ($null -ne $Recorder) {
        if ($HostContext -is [Collections.IDictionary]) { $HostContext['Performance'] = $Recorder }
        if ($Storage -is [Collections.IDictionary]) { $Storage['__DumplingsPerformance'] = $Recorder }
      }

      $ManagedSources = @($SamplerSourcePath, $TelegramSinkSourcePath)
      $RequiredTypes = @(
        'Dumplings.Host.TelemetrySampler'
        'Dumplings.Host.TelemetrySample'
        'Dumplings.Host.TelemetrySnapshot'
        'Dumplings.Host.TelemetryTaskTiming'
        'Dumplings.Host.ITelemetryClock'
        'Dumplings.Host.SystemTelemetryClock'
        'Dumplings.Host.TelemetryTelegramSink'
      )
      $AllTypesLoaded = $true
      foreach ($TypeName in $RequiredTypes) {
        if (-not ([Management.Automation.PSTypeName]$TypeName).Type) {
          $AllTypesLoaded = $false
          break
        }
      }
      if (-not $AllTypesLoaded) {
        if (Get-Command -Name 'Import-DumplingsManagedAssembly' -CommandType Function, Alias -ErrorAction Ignore) {
          Import-DumplingsManagedAssembly `
            -Name 'Dumplings.Host.Telemetry' `
            -Path $ManagedSources `
            -RequiredType $RequiredTypes
        } else {
          Add-Type -LiteralPath $ManagedSources -ErrorAction Stop
        }
      }
      $Sampler = [Dumplings.Host.TelemetrySampler]::new(
        $SampleIntervalMs,
        $MaxSamples,
        $ConsoleHeartbeat,
        $ConsoleHeartbeatIntervalMs,
        $MemoryWarningPercent,
        $TopSlowTasksCount,
        $DiskMonitorPath,
        $SlowTaskHeartbeatThresholdMs,
        $SlowTaskHeartbeatIntervalMs,
        $TelegramHeartbeatIntervalMs,
        $TelegramHighMemoryIntervalMs
      )
      if ($Storage -is [Collections.IDictionary]) { $Storage['__DumplingsTelemetrySampler'] = $Sampler }
      $TaskObservers = if ($HostContext -and $HostContext.Contains('TaskObservers')) { $HostContext['TaskObservers'] } else { $null }
      if ($null -ne $TaskObservers) {
        $ObserverSubscription = $TaskObservers.Register($Sampler.CreateStartCallback(), $Sampler.CreateCompleteCallback())
      }
    }

    $RecordFn = {
      param([Parameter(Mandatory)][string]$Name, [double]$ElapsedMilliseconds)
      if ($null -eq $Recorder) { return }
      if ($Recorder.PSObject.Methods['RecordTiming']) {
        $Recorder.RecordTiming($Name, $ElapsedMilliseconds)
      } elseif (Get-Command -Name Add-DumplingsPerformanceTiming -CommandType Function, Alias -ErrorAction Ignore) {
        Add-DumplingsPerformanceTiming -Recorder $Recorder -Name $Name -ElapsedMilliseconds $ElapsedMilliseconds
      }
    }.GetNewClosure()

    $SampleNowFn = {
      param([string]$Phase)
      if ($null -eq $Sampler) { return $null }
      $Sampler.SampleNow($Phase)
    }.GetNewClosure()

    $SetPhaseFn = {
      param([Parameter(Mandatory)][string]$Phase)
      if ($null -eq $Sampler) { return }
      $Sampler.SetPhase($Phase)
    }.GetNewClosure()

    $ExportFn = {
      param([string]$DestinationPath, [string]$SamplesDestinationPath)
      if ($null -eq $Recorder -and $null -eq $Sampler) { return $null }
      $OutDir = if ($HostContext -and $HostContext.Contains('OutputPath')) { [string]$HostContext['OutputPath'] } else { $null }
      $Target = if (-not [string]::IsNullOrWhiteSpace($DestinationPath)) {
        $DestinationPath
      } elseif (-not [string]::IsNullOrWhiteSpace($OutDir)) {
        Join-Path $OutDir $OutputFileName
      } else { $null }
      if ([string]::IsNullOrWhiteSpace($Target)) { return $null }

      $ParentDir = Split-Path -Parent $Target
      if ($ParentDir -and -not (Test-Path -LiteralPath $ParentDir -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $ParentDir -Force
      }

      $Result = [ordered]@{
        SchemaVersion       = 2
        Stages              = if ($null -ne $Recorder) { @($Recorder.Snapshot()) } else { @() }
        PeakWorkingSetBytes = [Diagnostics.Process]::GetCurrentProcess().PeakWorkingSet64
      }
      if ($null -ne $Recorder) {
        foreach ($Section in $Recorder.SnapshotBreakdowns().GetEnumerator()) {
          if (-not $Result.Contains($Section.Key)) { $Result.Add($Section.Key, $Section.Value) }
        }
      }
      if ($null -ne $Sampler) {
        $Snap = $Sampler.GetSnapshot()
        $Result['System'] = [ordered]@{
          ProcessorCount            = $Snap.ProcessorCount
          TotalAvailableMemoryBytes = $Snap.TotalAvailableMemoryBytes
        }
        $Result['Sampling'] = [ordered]@{
          StartedUtc           = $Snap.StartedUtc
          StoppedUtc           = $Snap.StoppedUtc
          ElapsedMs            = $Snap.ElapsedMs
          SampleIntervalMs     = $Snap.SampleIntervalMs
          MaxSamples           = $Snap.MaxSamples
          TotalSamples         = $Snap.TotalSamples
          RetainedSamples      = $Snap.RetainedSamples
          Truncated               = $Snap.Truncated
          HighMemoryAlertCount    = $Snap.HighMemoryAlertCount
          SlowTaskHeartbeatCount  = $Snap.SlowTaskHeartbeatCount
          TelegramUpdateCount     = $Snap.TelegramUpdateCount
          TelegramErrorCount      = $Snap.TelegramErrorCount
          TelegramLastError       = $Snap.TelegramLastError
        }
        $Result['Baseline'] = $Snap.Baseline
        $Result['Final'] = $Snap.Final
        $Result['Peaks'] = $Snap.Peaks
        $Result['PeakRates'] = $Snap.PeakRates
        $Result['GcDelta'] = $Snap.GcDelta
        $Result['Cpu'] = $Snap.CpuSummary
        $Result['Disk'] = $Snap.DiskSummary
        if ($TopSlowTasksCount -gt 0) {
          $Result['TopSlowTasks'] = @($Snap.TopSlowTasks)
        }
        if ($Snap.ActiveTasks -and $Snap.ActiveTasks.Length -gt 0) {
          $Result['ActiveTasks'] = @($Snap.ActiveTasks)
        }
      }

      $Utf8NoBom = [Text.UTF8Encoding]::new($false)
      [IO.File]::WriteAllText($Target, ($Result | ConvertTo-Json -Depth 6) + [Environment]::NewLine, $Utf8NoBom)

      if ($WriteSamples -and $null -ne $Sampler) {
        $SamplesTarget = if (-not [string]::IsNullOrWhiteSpace($SamplesDestinationPath)) {
          $SamplesDestinationPath
        } elseif (-not [string]::IsNullOrWhiteSpace($OutDir)) {
          Join-Path $OutDir $SamplesFileName
        } else { $null }
        if (-not [string]::IsNullOrWhiteSpace($SamplesTarget)) {
          $Snap = $Sampler.GetSnapshot()
          if ($Snap.Samples -and $Snap.Samples.Length -gt 0) {
            $Lines = foreach ($Item in $Snap.Samples) { ConvertTo-Json -InputObject $Item -Depth 4 -Compress }
            [IO.File]::WriteAllText($SamplesTarget, ($Lines -join [Environment]::NewLine) + [Environment]::NewLine, $Utf8NoBom)
          }
        }
      }
      $Target
    }.GetNewClosure()

    $TelegramSinkHolder = @{ Sink = $null }

    if ($Enabled) {
      if ($null -ne $Sampler) {
        $null = $Context.On('host:bootstrap', {
            param($BootstrapContext)
            $Sampler.SetPhase('running')
            $null = $Sampler.SampleNow('bootstrap')
            $SamplesLivePath = $null
            if ($WriteSamples) {
              $OutDir = if ($HostContext -and $HostContext.Contains('OutputPath')) { [string]$HostContext['OutputPath'] } else { $null }
              if (-not [string]::IsNullOrWhiteSpace($OutDir)) {
                $SamplesLivePath = Join-Path $OutDir $SamplesFileName
              }
            }
            $Sampler.Start($SamplesLivePath)
          }.GetNewClosure())

        $null = $Context.On('host:starting', {
            param($StartContext)
            if (-not $TelegramHeartbeat -or $null -ne $TelegramSinkHolder.Sink) { return }
            $Pref = if ($StartContext -and $StartContext.Contains('Preference')) {
              $StartContext['Preference']
            } elseif ($HostContext -and $HostContext.Contains('Preference')) {
              $HostContext['Preference']
            } else {
              $null
            }
            $EnableMsg = $Pref -is [Collections.IDictionary] -and $Pref.Contains('EnableMessage') -and [bool]$Pref['EnableMessage']
            if (-not $EnableMsg) { return }

            $BotToken = [Environment]::GetEnvironmentVariable('TG_BOT_TOKEN')
            $ChatId = [Environment]::GetEnvironmentVariable('TG_CHAT_ID')
            if ([string]::IsNullOrWhiteSpace($BotToken) -or [string]::IsNullOrWhiteSpace($ChatId)) { return }

            $Workflow = [Environment]::GetEnvironmentVariable('GITHUB_WORKFLOW')
            $RunNumber = [Environment]::GetEnvironmentVariable('GITHUB_RUN_NUMBER')
            $RunLabel = if (-not [string]::IsNullOrWhiteSpace($Workflow) -and -not [string]::IsNullOrWhiteSpace($RunNumber)) {
              "${Workflow} #${RunNumber}"
            } elseif (-not [string]::IsNullOrWhiteSpace($Workflow)) {
              $Workflow
            } else {
              'Dumplings'
            }
            $ServerUrl = [Environment]::GetEnvironmentVariable('GITHUB_SERVER_URL')
            $Repo = [Environment]::GetEnvironmentVariable('GITHUB_REPOSITORY')
            $RunId = [Environment]::GetEnvironmentVariable('GITHUB_RUN_ID')
            $RunUrl = if (-not [string]::IsNullOrWhiteSpace($ServerUrl) -and -not [string]::IsNullOrWhiteSpace($Repo) -and -not [string]::IsNullOrWhiteSpace($RunId)) {
              "$($ServerUrl.TrimEnd('/'))/${Repo}/actions/runs/${RunId}"
            } else {
              $null
            }

            try {
              $Sink = [Dumplings.Host.TelemetryTelegramSink]::new($BotToken, $ChatId, $TelegramRequestTimeoutMs, $true)
              $TelegramSinkHolder.Sink = $Sink
              $Sampler.AttachTelegramSink($Sink, $RunLabel, $RunUrl)
              if ($Storage -is [Collections.IDictionary]) {
                $Storage['__DumplingsTelemetryTelegramSink'] = $Sink
              }
            } catch {
              $null = $_
            }
          }.GetNewClosure())

        $null = $Context.On('task-loop:planned', {
            param($PlanContext)
            if ($PlanContext -and $PlanContext.Contains('Plan') -and $null -ne $PlanContext['Plan'] -and
              $PlanContext['Plan'].PSObject.Properties['Tasks'] -and $PlanContext['Plan'].Tasks -is [Collections.ICollection]) {
              $Sampler.SetTaskPlanCollection($PlanContext['Plan'].Tasks)
            }
            if ($PlanContext -and $PlanContext.Contains('Scheduler') -and $null -ne $PlanContext['Scheduler']) {
              $CountProp = $PlanContext['Scheduler'].PSObject.Properties['Count']
              if ($CountProp -and $null -ne $CountProp.Value) {
                $Sampler.SetTotalTaskCount([int]$CountProp.Value)
              }
            }
            if ($null -ne $TelegramSinkHolder.Sink) {
              $Sampler.EmitTelegramUpdateNow()
            }
          }.GetNewClosure())

        $null = $Context.On('runner:stopping', {
            param($RunnerStopContext)
            if ($RunnerStopContext -and $RunnerStopContext.Contains('StopReason') -and -not [string]::IsNullOrWhiteSpace([string]$RunnerStopContext['StopReason'])) {
              $Sampler.SetStopReason([string]$RunnerStopContext['StopReason'])
            }
          }.GetNewClosure())
      }
      $null = $Context.On('host:stopping', {
          param($StopContext)
          $FinalSample = $null
          if ($null -ne $Sampler) {
            $FinalSample = $Sampler.SampleNow('stopping')
            $Sampler.Stop()
          }
          $ActiveSink = $TelegramSinkHolder.Sink
          if ($null -ne $ActiveSink -and $null -ne $Sampler) {
            try {
              $FinalHtml = $Sampler.FormatTelegramSummary($FinalSample, $true)
              $ActiveSink.CompleteAndFlush($FinalHtml, $TelegramShutdownTimeoutMs)
            } catch {
              $null = $_
            }
          }
          $null = & $ExportFn
        }.GetNewClosure())
    }

    $UndoTelemetry = {
      if ($null -ne $ObserverSubscription) { $ObserverSubscription.Dispose() }
      if ($null -ne $TelegramSinkHolder.Sink) {
        try { $TelegramSinkHolder.Sink.Dispose() } catch { $null = $_ }
        $TelegramSinkHolder.Sink = $null
      }
      if ($null -ne $Sampler) { $Sampler.Dispose() }
      if ($HostContext -is [Collections.IDictionary]) { $HostContext['Performance'] = $PriorPerformance }
      if ($Storage -is [Collections.IDictionary]) {
        if ($HadStoragePerf) { $Storage['__DumplingsPerformance'] = $PriorStoragePerf }
        else { $Storage.Remove('__DumplingsPerformance') }
        if ($HadStorageSampler) { $Storage['__DumplingsTelemetrySampler'] = $PriorStorageSampler }
        else { $Storage.Remove('__DumplingsTelemetrySampler') }
        if ($HadStorageTgSink) { $Storage['__DumplingsTelemetryTelegramSink'] = $PriorStorageTgSink }
        else { $Storage.Remove('__DumplingsTelemetryTelegramSink') }
      }
    }.GetNewClosure()
    $null = $Context.Effect({ $UndoTelemetry }.GetNewClosure())

    $Context.Provide('host.telemetry', [pscustomobject]@{
        Recorder     = $Recorder
        Sampler      = $Sampler
        TelegramSink = { $TelegramSinkHolder.Sink }.GetNewClosure()
        Enabled      = $Enabled
        Record       = $RecordFn
        SampleNow    = $SampleNowFn
        SetPhase     = $SetPhaseFn
        Export       = $ExportFn
      })
  }.GetNewClosure()
}
