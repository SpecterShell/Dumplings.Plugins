#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

$DefaultsPath = Join-Path $PSScriptRoot 'Defaults.psd1'
$BaselineDefaults = Import-PowerShellDataFile -LiteralPath $DefaultsPath -ErrorAction Stop

@{
  Apply = {
    param($Context, $Config)
    $HasOverrides = $false
    if ($null -ne $Config) {
      foreach ($Key in $BaselineDefaults.Keys) {
        if ($Config.Contains($Key) -and $null -ne $Config[$Key] -and $Config[$Key] -ne $BaselineDefaults[$Key]) {
          $HasOverrides = $true
          break
        }
      }
    }
    if (-not $HasOverrides) { return }

    $LazyCtx = $Context
    $null = $Context.Effect({
        param($Ctx)
        if ($LazyCtx.PSObject.Methods['LoadModules']) { $null = $LazyCtx.LoadModules() }
        $SetCmd = Get-Command -Name Set-InstallerPEDefaults -ErrorAction Stop
        $Previous = & $SetCmd -Configuration $Config
        {
          param($UndoCtx)
          $null = & $SetCmd -Configuration $Previous
        }.GetNewClosure()
      }.GetNewClosure())
  }.GetNewClosure()
}
