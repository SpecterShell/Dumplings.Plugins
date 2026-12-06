#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')

@{
  Provides = @('host.logger')
  Requires = @{
    'core.host' = $null
  }
  Apply    = {
    param($Context, $Config)
    $DefaultLevel = if ($Config -and $Config.Contains('DefaultLevel') -and -not [string]::IsNullOrWhiteSpace([string]$Config['DefaultLevel'])) {
      [string]$Config['DefaultLevel']
    } else { [string]$Defaults.DefaultLevel }
    $Identifier = if ($Config -and $Config.Contains('Identifier') -and $null -ne $Config['Identifier']) {
      [string[]]@($Config['Identifier'])
    } else { [string[]]@($Defaults.Identifier) }

    $HadIdVar = Test-Path -LiteralPath 'Variable:Global:DumplingsLogIdentifier'
    $PriorId = if ($HadIdVar) { $Global:DumplingsLogIdentifier } else { $null }
    $Global:DumplingsLogIdentifier = $Identifier

    $WriteFn = {
      param(
        [Parameter(Mandatory)]$Object,
        [string[]]$Id = $Identifier,
        [string]$Level = $DefaultLevel
      )
      $Color = switch ($Level) {
        'Verbose' { "`e[32m" }
        'Info' { "`e[34m" }
        'Warning' { "`e[33m" }
        'Error' { "`e[31m" }
        default { "`e[39m" }
      }
      $Prefix = (@($Id).Where({ -not [string]::IsNullOrEmpty($_) }).ForEach({ "[${_}]" })) -join ''
      if ($Prefix) { Write-Host "${Color}`e[1m${Prefix}`e[22m ${Object}`e[0m" }
      else { Write-Host "${Color}${Object}`e[0m" }
    }.GetNewClosure()

    $SetSinkCmd = Get-Command -Name Set-DumplingsLogSink -ErrorAction Ignore
    $PreviousSink = $null
    if ($SetSinkCmd) {
      $PreviousSink = & $SetSinkCmd -Sink $WriteFn -PassThru
    }

    $UndoLog = {
      if ($SetSinkCmd) { $null = & $SetSinkCmd -Sink $PreviousSink }
      if ($HadIdVar) { $Global:DumplingsLogIdentifier = $PriorId } else { Remove-Variable -Name DumplingsLogIdentifier -Scope Global -ErrorAction Ignore }
    }.GetNewClosure()
    $null = $Context.Effect({ $UndoLog }.GetNewClosure())

    $Context.Provide('host.logger', [pscustomobject]@{
        Write        = $WriteFn
        DefaultLevel = $DefaultLevel
      })
  }.GetNewClosure()
}
