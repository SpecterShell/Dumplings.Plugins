#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$PipelineDefinition = New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.ChromiumSetup.psd1')
$BaseApply = $PipelineDefinition.Apply

@{
  Provides = $PipelineDefinition.Provides
  Requires = $PipelineDefinition.Requires
  Apply    = {
    param($Context, $Config)
    $LazyCtx = $Context
    $LoadedState = @{ Done = $false }
    $EnsureModules = {
      if (-not $LoadedState.Done) {
        if ($LazyCtx.PSObject.Methods['LoadModules']) { $null = $LazyCtx.LoadModules() }
        $LoadedState.Done = $true
      }
    }.GetNewClosure()

    $null = $Context.Effect({
        param($EffectContext)
        $RegisterCmd = Get-Command -Name Register-InstallerMsiEnricher -ErrorAction Ignore
        if ($null -eq $RegisterCmd) { return {} }
        $Ensure = $EnsureModules
        $Handler = {
          param([Collections.IDictionary]$Arguments)
          & $Ensure
          $EnrichCmd = Get-Command -Name Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -ErrorAction Stop
          & $EnrichCmd @Arguments -ErrorAction Stop
        }.GetNewClosure()
        & $RegisterCmd -Kind 'ChromiumEnterprise' -Handler $Handler
      }.GetNewClosure())

    & $BaseApply $Context $Config
  }.GetNewClosure()
}
