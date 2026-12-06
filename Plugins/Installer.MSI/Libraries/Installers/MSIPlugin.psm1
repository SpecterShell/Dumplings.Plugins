# SPDX-License-Identifier: Apache-2.0

$Script:MsiHostFamily = & (Join-Path $PSScriptRoot 'MsiHostFamily.ps1')

function Get-MsiPluginProbe {
  <#
  .SYNOPSIS
    Run the existing read-only MSI product database probe in the parser runspace.
  .PARAMETER Path
    The literal path to the candidate file.
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([Parameter(Mandatory)][string]$Path)
  & $Script:MsiHostFamily.Probe $Path
}

function Get-MsiPluginInspection {
  <#
  .SYNOPSIS
    Run the native MSI inspection operation with its existing path and option handling.
  .PARAMETER Path
    The literal path to the MSI file.
  .PARAMETER Options
    Additional options for Get-MsiInstallerInfo.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][string]$Path, [Collections.IDictionary]$Options = @{})
  & $Script:MsiHostFamily.Operations.Inspect $Path $Options
}

Export-ModuleMember -Function Get-MsiPluginProbe, Get-MsiPluginInspection
