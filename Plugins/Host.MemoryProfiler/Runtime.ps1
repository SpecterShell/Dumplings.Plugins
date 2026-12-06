#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')
$SamplerSourcePath = Join-Path $PSScriptRoot 'Source/Managed/MemoryProfiler/MemorySampler.cs'

@{
  Provides = @('host.memory-profiler')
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

    $HostMeasure = $HostContext -and $HostContext.Contains('MeasurePerformance') -and [bool]$HostContext['MeasurePerformance']
    $Enabled = $ConfigEnabled -or $HostMeasure

    $Storage = if ($HostContext -and $HostContext.Contains('Storage')) { $HostContext['Storage'] } else { $null }
    $HadStorageSlot = $Storage -is [Collections.IDictionary] -and $Storage.Contains('__DumplingsMemoryProfiler')
    $PriorStorageSlot = if ($HadStorageSlot) { $Storage['__DumplingsMemoryProfiler'] } else { $null }

    $Sampler = $null
    if ($Enabled) {
      if (-not ([Management.Automation.PSTypeName]'Dumplings.Host.MemorySampler').Type) {
        if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
          Import-DumplingsManagedAssembly `
            -Name 'Dumplings.Host.MemoryProfiler' `
            -Path @($SamplerSourcePath) `
            -RequiredType @('Dumplings.Host.MemorySampler', 'Dumplings.Host.MemorySample', 'Dumplings.Host.MemoryProfileSnapshot')
        } else {
          Add-Type -LiteralPath $SamplerSourcePath -ErrorAction Stop
        }
      }
      $Sampler = [Dumplings.Host.MemorySampler]::new($SampleIntervalMs, $MaxSamples)
    }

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
      if ($null -eq $Sampler) { return $null }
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

      $Snapshot = $Sampler.GetSnapshot()
      $Summary = [ordered]@{
        SchemaVersion    = $Snapshot.SchemaVersion
        StartedUtc       = $Snapshot.StartedUtc
        StoppedUtc       = $Snapshot.StoppedUtc
        ElapsedMs        = $Snapshot.ElapsedMs
        SampleIntervalMs = $Snapshot.SampleIntervalMs
        MaxSamples       = $Snapshot.MaxSamples
        TotalSamples     = $Snapshot.TotalSamples
        RetainedSamples  = $Snapshot.RetainedSamples
        Truncated        = $Snapshot.Truncated
        Baseline         = $Snapshot.Baseline
        Final            = $Snapshot.Final
        Peaks            = $Snapshot.Peaks
        GcDelta          = $Snapshot.GcDelta
      }
      $Utf8NoBom = [Text.UTF8Encoding]::new($false)
      [IO.File]::WriteAllText($Target, ($Summary | ConvertTo-Json -Depth 6) + [Environment]::NewLine, $Utf8NoBom)

      if ($WriteSamples -and $Snapshot.Samples -and $Snapshot.Samples.Length -gt 0) {
        $SamplesTarget = if (-not [string]::IsNullOrWhiteSpace($SamplesDestinationPath)) {
          $SamplesDestinationPath
        } elseif (-not [string]::IsNullOrWhiteSpace($OutDir)) {
          Join-Path $OutDir $SamplesFileName
        } else { $null }
        if (-not [string]::IsNullOrWhiteSpace($SamplesTarget)) {
          $Lines = foreach ($Item in $Snapshot.Samples) { ConvertTo-Json -InputObject $Item -Depth 4 -Compress }
          [IO.File]::WriteAllText($SamplesTarget, ($Lines -join [Environment]::NewLine) + [Environment]::NewLine, $Utf8NoBom)
        }
      }
      $Target
    }.GetNewClosure()

    $Service = [pscustomobject]@{
      Enabled          = $Enabled
      SampleIntervalMs = $SampleIntervalMs
      MaxSamples       = $MaxSamples
      WriteSamples     = $WriteSamples
      Sampler          = $Sampler
      SampleNow        = $SampleNowFn
      SetPhase         = $SetPhaseFn
      Export           = $ExportFn
    }

    if ($Enabled -and $null -ne $Sampler) {
      if ($Storage -is [Collections.IDictionary]) { $Storage['__DumplingsMemoryProfiler'] = $Service }
      $null = $Context.On('host:bootstrap', {
          param($BootstrapContext)
          $Sampler.SetPhase('running')
          $null = $Sampler.SampleNow('bootstrap')
          $Sampler.Start()
        }.GetNewClosure())
      $null = $Context.On('host:stopping', {
          param($StopContext)
          $null = $Sampler.SampleNow('stopping')
          $Sampler.Stop()
          $null = & $ExportFn
        }.GetNewClosure())
    }

    $UndoProfiler = {
      if ($null -ne $Sampler) { $Sampler.Dispose() }
      if ($Storage -is [Collections.IDictionary]) {
        if ($HadStorageSlot) { $Storage['__DumplingsMemoryProfiler'] = $PriorStorageSlot }
        else { $Storage.Remove('__DumplingsMemoryProfiler') }
      }
    }.GetNewClosure()
    $null = $Context.Effect({ $UndoProfiler }.GetNewClosure())

    $Context.Provide('host.memory-profiler', $Service)
  }.GetNewClosure()
}
