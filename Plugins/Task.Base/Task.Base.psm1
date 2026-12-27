# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

function Read-DumplingsTaskDictionary {
  <#
  .SYNOPSIS
    Read a task YAML mapping. Warn and return no data if it cannot be read.
  .PARAMETER Path
    Literal path to an existing task configuration or state file.
  #>
  [CmdletBinding()]
  [OutputType([Collections.IDictionary])]
  param([Parameter(Mandatory)][string]$Path)

  try {
    Import-Module -Name powershell-yaml -RequiredVersion 0.4.12 -Scope Local -ErrorAction Stop
    $data = powershell-yaml\ConvertFrom-Yaml -Yaml (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop) -Ordered -ErrorAction Stop
    if ($data -isnot [Collections.IDictionary]) { throw 'Expected a YAML mapping.' }
    return $data
  } catch {
    $message = "Failed to load task data from '${Path}': $($_.Exception.Message)"
    if ($log = Get-Command -Name Write-Log -CommandType Alias, Function -ErrorAction Ignore | Select-Object -First 1) { & $log -Object $message -Level Warning }
    else { Write-Warning $message }
  }
}

function New-DumplingsTaskContextData {
  <#
  .SYNOPSIS
    Validate construction inputs and initialize the common task context fields.
  .PARAMETER Properties
    Required task Name and Path, with an optional Config dictionary. If Config
    is omitted, read Config.yaml when present.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns in-memory state without modifying task files.')]
  [CmdletBinding()]
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param([Parameter(Mandatory)][ValidateNotNull()][Collections.IDictionary]$Properties)

  if ($Properties['Name'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Properties['Name'])) {
    throw 'Task Name must be a nonempty string.'
  }

  $hasScriptText = 'ScriptText' -in $Properties.psbase.Keys -and $Properties['ScriptText'] -is [string] -and -not [string]::IsNullOrWhiteSpace($Properties['ScriptText'])
  $hasPath = 'Path' -in $Properties.psbase.Keys -and $Properties['Path'] -is [string] -and -not [string]::IsNullOrWhiteSpace($Properties['Path'])
  $taskPath = $null
  $scriptPath = $null
  $scriptText = $null
  if ($hasPath) {
    $directory = Get-Item -LiteralPath $Properties['Path'] -Force -ErrorAction Stop
    if ($directory -isnot [IO.DirectoryInfo]) { throw "Task Path must be a filesystem directory: $($Properties['Path'])" }
    $taskPath = $Properties['Path']
    if ($hasScriptText) {
      $scriptText = [string]$Properties['ScriptText']
    } else {
      $scriptPath = Join-Path $directory.FullName 'Script.ps1'
      if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw "The task script was not found: $scriptPath" }
    }
  } elseif ($hasScriptText) {
    $scriptText = [string]$Properties['ScriptText']
  } else {
    throw 'Task Path must be a nonempty string.'
  }

  if ('Config' -in $Properties.psbase.Keys) {
    $config = $Properties['Config']
    if ($config -isnot [Collections.IDictionary]) { throw 'Task Config must be a dictionary.' }
  } elseif ($hasPath) {
    $configPath = Join-Path $directory.FullName 'Config.yaml'
    $config = if (Test-Path -LiteralPath $configPath -PathType Leaf) { Read-DumplingsTaskDictionary -Path $configPath }
    $config ??= [ordered]@{}
  } else {
    $config = [ordered]@{}
  }

  # Borrow injected services from the invocation scope. Copy only the binding map,
  # never a provider or its resources, and do not expose a mutable root registry.
  $bindings = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  if ('Services' -in $Properties.psbase.Keys -and $null -ne $Properties['Services']) {
    if ($Properties['Services'] -isnot [Collections.IDictionary]) { throw 'Task Services must be a dictionary.' }
    foreach ($role in $Properties['Services'].Keys) { $bindings.Add($role, $Properties['Services'][$role]) }
  }

  $result = [ordered]@{
    Name                = $Properties['Name']
    Path                = $taskPath
    Config              = $config
    Services            = [Collections.ObjectModel.ReadOnlyDictionary[string, object]]::new($bindings)
    ScriptPath          = $scriptPath
    InvocationSucceeded = $false
    InvocationSkipped   = $false
  }
  if ($hasScriptText) {
    $result['ScriptText'] = $scriptText
    $result['IsDynamic'] = if ('IsDynamic' -in $Properties.psbase.Keys) { [bool]$Properties['IsDynamic'] } else { $true }
    if ('ParentTask' -in $Properties.psbase.Keys) { $result['ParentTask'] = $Properties['ParentTask'] }
    if ('Data' -in $Properties.psbase.Keys) { $result['Data'] = $Properties['Data'] }
  }
  return $result
}

function Get-PackageTaskIdentifier {
  <#
  .SYNOPSIS
    Resolve the effective WinGet destination used for submission and notifications.
  .PARAMETER Config
    Task configuration with destination aliases in established precedence order.
  .PARAMETER Fallback
    Optional task name for notifications and reporting, never for submission.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ([Collections.IDictionary]$Config, [string]$Fallback)
  if ($Config) {
    foreach ($Key in 'WinGetNewPackageIdentifier', 'WinGetIdentifier') {
      if (([Collections.IDictionary]$Config).Contains($Key) -and -not [string]::IsNullOrWhiteSpace([string]$Config[$Key])) { return [string]$Config[$Key] }
    }
  }
  return $Fallback
}

Export-ModuleMember -Function Read-DumplingsTaskDictionary, New-DumplingsTaskContextData, Get-PackageTaskIdentifier
