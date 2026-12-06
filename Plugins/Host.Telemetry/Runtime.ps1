#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')

@{
  Provides = @('host.telemetry')
  Requires = @{
    'core.host' = $null
  }
  Apply    = {
    param($Context, $Config)
    $HostContext = $Context.Services['core.host']
    $ConfigEnabled = if ($Config -and $Config.Contains('Enabled')) { [bool]$Config['Enabled'] } else { [bool]$Defaults.Enabled }
    $OutputFileName = if ($Config -and $Config.Contains('OutputFileName') -and -not [string]::IsNullOrWhiteSpace([string]$Config['OutputFileName'])) {
      [string]$Config['OutputFileName']
    } else { [string]$Defaults.OutputFileName }

    $HostMeasure = $HostContext -and $HostContext.Contains('MeasurePerformance') -and [bool]$HostContext['MeasurePerformance']
    $Enabled = $ConfigEnabled -or $HostMeasure

    $Recorder = $null
    $PriorPerformance = if ($HostContext -and $HostContext.Contains('Performance')) { $HostContext['Performance'] } else { $null }
    $Storage = if ($HostContext -and $HostContext.Contains('Storage')) { $HostContext['Storage'] } else { $null }
    $HadStoragePerf = $Storage -is [Collections.IDictionary] -and $Storage.Contains('__DumplingsPerformance')
    $PriorStoragePerf = if ($HadStoragePerf) { $Storage['__DumplingsPerformance'] } else { $null }

    if ($Enabled) {
      if ($null -ne $PriorPerformance) {
        $Recorder = $PriorPerformance
      } elseif (Get-Command -Name New-DumplingsPerformanceRecorder -ErrorAction Ignore) {
        $Recorder = New-DumplingsPerformanceRecorder
      }
      if ($null -ne $Recorder) {
        if ($HostContext -is [Collections.IDictionary]) { $HostContext['Performance'] = $Recorder }
        if ($Storage -is [Collections.IDictionary]) { $Storage['__DumplingsPerformance'] = $Recorder }
      }
    }

    $RecordFn = {
      param([Parameter(Mandatory)][string]$Name, [double]$ElapsedMilliseconds)
      if ($null -eq $Recorder) { return }
      if ($Recorder.PSObject.Methods['RecordTiming']) {
        $Recorder.RecordTiming($Name, $ElapsedMilliseconds)
      } elseif (Get-Command -Name Add-DumplingsPerformanceTiming -ErrorAction Ignore) {
        Add-DumplingsPerformanceTiming -Recorder $Recorder -Name $Name -ElapsedMilliseconds $ElapsedMilliseconds
      }
    }.GetNewClosure()

    $ExportFn = {
      param([string]$DestinationPath)
      if ($null -eq $Recorder) { return $null }
      $Target = $DestinationPath
      if ([string]::IsNullOrWhiteSpace($Target)) {
        $OutDir = if ($HostContext -and $HostContext.Contains('OutputPath')) { [string]$HostContext['OutputPath'] } else { $null }
        if ([string]::IsNullOrWhiteSpace($OutDir)) { return $null }
        $Target = Join-Path $OutDir $OutputFileName
      }
      if (Get-Command -Name Export-DumplingsPerformance -ErrorAction Ignore) {
        Export-DumplingsPerformance -Recorder $Recorder -Path $Target
      }
      $Target
    }.GetNewClosure()

    if ($Enabled -and $null -ne $Recorder) {
      $null = $Context.On('host:stopping', {
          param($StopContext)
          $null = & $ExportFn
        }.GetNewClosure())
    }

    $UndoTelemetry = {
      if ($HostContext -is [Collections.IDictionary]) { $HostContext['Performance'] = $PriorPerformance }
      if ($Storage -is [Collections.IDictionary]) {
        if ($HadStoragePerf) { $Storage['__DumplingsPerformance'] = $PriorStoragePerf }
        else { $Storage.Remove('__DumplingsPerformance') }
      }
    }.GetNewClosure()
    $null = $Context.Effect({ $UndoTelemetry }.GetNewClosure())

    $Context.Provide('host.telemetry', [pscustomobject]@{
        Recorder = $Recorder
        Enabled  = $Enabled
        Record   = $RecordFn
        Export   = $ExportFn
      })
  }.GetNewClosure()
}
