#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$NewPipelineCmd = Get-Command -Name New-InstallerPipeline -ErrorAction Stop
$SetActivePipelineCmd = Get-Command -Name Set-ActiveInstallerPipeline -ErrorAction Stop
$GetLimitsCmd = Get-Command -Name Get-InstallerToolkitLimits -ErrorAction Ignore
$SetLimitsCmd = Get-Command -Name Set-InstallerToolkitLimits -ErrorAction Ignore

@{
  Provides = @('installer.pipeline')
  Apply    = {
    param($Context, $Config)
    $SetCmd = $SetActivePipelineCmd
    $GetLim = $GetLimitsCmd
    $SetLim = $SetLimitsCmd
    $Pipeline = & $NewPipelineCmd -Configuration $Config
    $Context.Provide('installer.pipeline', $Pipeline)
    $null = $Context.Effect({
        param($Ctx)
        $UndoCmd = $SetCmd
        $UndoSetLim = $SetLim
        $Previous = & $UndoCmd -Pipeline $Pipeline
        $PreviousLimits = $null
        if ($null -ne $GetLim -and $null -ne $UndoSetLim -and $null -ne $Config) {
          $LimitOverrides = @{}
          $CurrentLimits = & $GetLim
          foreach ($Key in $CurrentLimits.Keys) {
            if ($Config.Contains($Key) -and $null -ne $Config[$Key]) { $LimitOverrides[$Key] = $Config[$Key] }
          }
          if ($LimitOverrides.Count -gt 0) {
            $PreviousLimits = @{} + $CurrentLimits
            $null = & $UndoSetLim -Limits $LimitOverrides
          }
        }
        {
          param($UndoCtx)
          $null = & $UndoCmd -Pipeline $Previous
          if ($null -ne $PreviousLimits -and $null -ne $UndoSetLim) {
            $null = & $UndoSetLim -Limits $PreviousLimits
          }
        }.GetNewClosure()
      }.GetNewClosure())
  }.GetNewClosure()
}
