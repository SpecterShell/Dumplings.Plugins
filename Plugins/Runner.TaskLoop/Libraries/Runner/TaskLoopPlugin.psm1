#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Script:TaskLoopDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')

function Resolve-DumplingsTaskLoopConfiguration {
  <#
  .SYNOPSIS
    Merge Runner.TaskLoop Defaults.psd1 with preset instance configuration.
  .PARAMETER Config
    Optional preset configuration dictionary.
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([Collections.IDictionary]$Config)

  $Merged = @{}
  foreach ($Key in $Script:TaskLoopDefaults.Keys) {
    $Merged[$Key] = $Script:TaskLoopDefaults[$Key]
  }
  if ($Config) {
    foreach ($Key in $Config.Keys) {
      if ($null -ne $Config[$Key]) { $Merged[$Key] = $Config[$Key] }
    }
  }
  return $Merged
}

function Invoke-DumplingsTaskLoopEntrypoint {
  <#
  .SYNOPSIS
    Execute the Core task loop from a Cordis host.entrypoint invocation.
  .PARAMETER Invocation
    Host invocation dictionary containing HostContext and Arguments.
  .PARAMETER Config
    Merged Runner.TaskLoop configuration from Defaults.psd1 and Preset.yaml.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Invocation,
    [Collections.IDictionary]$Config = @{}
  )

  $HostContext = $Invocation['HostContext']
  if ($null -eq $HostContext) { throw 'Runner.TaskLoop requires HostContext in the host invocation.' }
  $ArgsMap = if ($Invocation['Arguments'] -is [Collections.IDictionary]) { $Invocation['Arguments'] } else { @{} }
  $Effective = Resolve-DumplingsTaskLoopConfiguration -Config $Config

  $RootPath = if ($HostContext['RootPath']) { [string]$HostContext['RootPath'] } else { $PWD.ProviderPath }
  $TaskPath = if ($ArgsMap.Contains('Path') -and -not [string]::IsNullOrWhiteSpace([string]$ArgsMap['Path'])) {
    [string]$ArgsMap['Path']
  } else {
    $ConfiguredDir = if ($Config -and $Config.Contains('TasksPath') -and -not [string]::IsNullOrWhiteSpace([string]$Config['TasksPath'])) {
      [string]$Config['TasksPath']
    } elseif ($Config -and $Config.Contains('TaskDirectory') -and -not [string]::IsNullOrWhiteSpace([string]$Config['TaskDirectory'])) {
      [string]$Config['TaskDirectory']
    } else {
      [string]($Effective['TasksPath'] ?? $Effective['TaskDirectory'])
    }
    if ([IO.Path]::IsPathFullyQualified($ConfiguredDir)) { $ConfiguredDir } else { Join-Path $RootPath $ConfiguredDir }
  }

  $ThrottleLimit = if ($ArgsMap.Contains('ThrottleLimit') -and $null -ne $ArgsMap['ThrottleLimit']) {
    [ushort]$ArgsMap['ThrottleLimit']
  } else {
    [ushort]$Effective['ThrottleLimit']
  }

  $PassThru = if ($ArgsMap.Contains('PassThru') -and $null -ne $ArgsMap['PassThru']) {
    [bool]$ArgsMap['PassThru']
  } else {
    [bool]$Effective['PassThru']
  }

  $MeasurePerformance = if ($ArgsMap.Contains('MeasurePerformance') -and $null -ne $ArgsMap['MeasurePerformance']) {
    [bool]$ArgsMap['MeasurePerformance']
  } else {
    [bool]$Effective['MeasurePerformance']
  }

  $InvokeCommand = Get-Command -Name 'TaskLoop\Invoke-DumplingsTaskLoop' -ErrorAction Ignore
  if (-not $InvokeCommand) {
    $InvokeCommand = Get-Command -Name 'Invoke-DumplingsTaskLoop' -ErrorAction Stop
  }

  $LoopParameters = @{
    HostContext        = $HostContext
    Path               = $TaskPath
    ThrottleLimit      = $ThrottleLimit
    PassThru           = $PassThru
    MeasurePerformance = $MeasurePerformance
  }
  if ($ArgsMap.Contains('WorkerIsolation') -and -not [string]::IsNullOrWhiteSpace([string]$ArgsMap['WorkerIsolation'])) {
    $LoopParameters['WorkerIsolation'] = [string]$ArgsMap['WorkerIsolation']
  }
  if ($HostContext.Contains('Runtime') -and $null -ne $HostContext['Runtime']) {
    $LoopParameters['Runtime'] = $HostContext['Runtime']
  }
  if ($ArgsMap.Contains('Name') -and $null -ne $ArgsMap['Name'] -and @($ArgsMap['Name']).Count -gt 0) {
    $LoopParameters['Name'] = [string[]]@($ArgsMap['Name'])
  }

  & $InvokeCommand @LoopParameters
}

Export-ModuleMember -Function Resolve-DumplingsTaskLoopConfiguration, Invoke-DumplingsTaskLoopEntrypoint
