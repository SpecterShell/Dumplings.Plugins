#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$SetRuntimeStateCmd = Get-Command -Name Set-WinGetAnalysisRuntimeState -ErrorAction Stop
$GetAnalysisCmd = Get-Command -Name Get-InstallerAnalysis -ErrorAction Stop

@{
  Provides = @('winget.analysis')
  Requires = @{
    'installer.pipeline' = $null
  }
  Apply    = {
    param($Context, $Config)
    $SetCmd = $SetRuntimeStateCmd
    $Pipeline = if ($Context.Services.ContainsKey('installer.pipeline')) { $Context.Services['installer.pipeline'] } else { $null }
    $Context.Effect({
        param($EffectContext)
        $UndoCmd = $SetCmd
        $Previous = & $UndoCmd -Pipeline $Pipeline -Configuration $Config
        {
          param($UndoContext)
          $null = & $UndoCmd -Pipeline $Previous.Pipeline -Configuration $Previous.Configuration
        }.GetNewClosure()
      }.GetNewClosure())
    $Context.Provide('winget.analysis', [pscustomobject]@{
        Analyze  = $GetAnalysisCmd
        Pipeline = $Pipeline
      })
  }.GetNewClosure()
}
