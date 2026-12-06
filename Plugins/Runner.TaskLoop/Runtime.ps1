#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$InvokeEntrypoint = Get-Command -Name Invoke-DumplingsTaskLoopEntrypoint -ErrorAction Stop
$ResolveConfig = Get-Command -Name Resolve-DumplingsTaskLoopConfiguration -ErrorAction Stop

@{
  Provides = @('host.entrypoint', 'runner.task-loop')
  Requires = @{
    'core.host' = @{ Capability = 'core.host'; Optional = $true }
  }
  Apply    = {
    param($Context, $Config)
    $MergedConfig = & $ResolveConfig -Config $Config
    $Runner = $InvokeEntrypoint
    $Entrypoint = [pscustomobject]@{
      Id     = $Context.Id
      Config = $MergedConfig
      Run    = {
        param($Invocation)
        & $Runner -Invocation $Invocation -Config $MergedConfig
      }.GetNewClosure()
    }
    $Context.Provide('runner.task-loop', $Entrypoint)
    $Context.Provide('host.entrypoint', $Entrypoint)
  }.GetNewClosure()
}
