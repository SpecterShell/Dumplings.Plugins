#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$PipelineDefinition = New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.MSI.psd1') -Provides @('installer.msi') -Descriptor @{
  Tier     = 'Container'
  Priority = 10
}
$BaseApply = $PipelineDefinition.Apply
$BaselineDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1') -ErrorAction Stop

@{
  Provides = $PipelineDefinition.Provides
  Requires = $PipelineDefinition.Requires
  Apply    = {
    param($Context, $Config)
    $LazyCtx = $Context
    $LoadedState = @{ Done = $false }
    $EnsureMsiModules = {
      if (-not $LoadedState.Done) {
        if ($LazyCtx.PSObject.Methods['LoadModules']) { $null = $LazyCtx.LoadModules() }
        $LoadedState.Done = $true
      }
    }.GetNewClosure()

    $HasOverrides = $false
    if ($null -ne $Config) {
      foreach ($Key in $BaselineDefaults.Keys) {
        if ($Key -ceq 'Reader') { continue }
        if ($Config.Contains($Key) -and $null -ne $Config[$Key] -and $Config[$Key] -ne $BaselineDefaults[$Key]) {
          $HasOverrides = $true
          break
        }
      }
    }
    if ($HasOverrides) {
      $null = $Context.Effect({
          param($EffectContext)
          & $EnsureMsiModules
          $GetDef = Get-Command -Name Get-MsiReaderDefaults -ErrorAction Ignore
          $SetDef = Get-Command -Name Set-MsiReaderDefaults -ErrorAction Ignore
          $Previous = $null
          if ($null -ne $GetDef -and $null -ne $SetDef) {
            $Current = & $GetDef
            $Overrides = @{}
            foreach ($Key in $Current.Keys) {
              if ($Config.Contains($Key) -and $null -ne $Config[$Key]) { $Overrides[$Key] = $Config[$Key] }
            }
            if ($Overrides.Count -gt 0) {
              $Previous = @{} + $Current
              $null = & $SetDef -Defaults $Overrides
            }
          }
          $UndoSetDef = $SetDef
          {
            param($UndoContext)
            if ($null -ne $Previous -and $null -ne $UndoSetDef) {
              $null = & $UndoSetDef -Defaults $Previous
            }
          }.GetNewClosure()
        }.GetNewClosure())
    }

    $MsiService = [pscustomobject]@{
      GetInfo          = {
        & $EnsureMsiModules
        Get-MsiInstallerInfo @args
      }.GetNewClosure()
      GetPartialInfo   = {
        & $EnsureMsiModules
        Get-MsiPartialInfo @args
      }.GetNewClosure()
      ResolveCondition = {
        & $EnsureMsiModules
        Resolve-MsiConditionExpression @args
      }.GetNewClosure()
    }
    $Context.Provide('installer.msi', $MsiService)
    & $BaseApply $Context $Config
  }.GetNewClosure()
}
