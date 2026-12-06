# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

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
  $context['Type'] = 'SimpleTask'
  [pscustomobject]$context
}

Export-ModuleMember -Function New-DumplingsSimpleTaskContext
