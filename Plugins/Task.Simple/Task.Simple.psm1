# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

function New-DumplingsSimpleTaskContext {
  <#
  .SYNOPSIS
    Create the data context for a script-only task.
  .PARAMETER Properties
    Task Name, Path, and optional Config dictionary.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an in-memory task context.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param([Parameter(Mandatory)][ValidateNotNull()][Collections.IDictionary]$Properties)

  $context = New-DumplingsTaskContextData -Properties $Properties
  $logs = [Collections.Generic.List[string]]::new()
  if ('Notes' -in $context.Config.psbase.Keys) { $logs.Add([string]$context.Config['Notes']) }
  $context['Type'] = 'SimpleTask'
  $context['Logs'] = $logs
  [pscustomobject]$context
}

Export-ModuleMember -Function New-DumplingsSimpleTaskContext
