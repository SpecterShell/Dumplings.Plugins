# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'Burn.psm1') -Scope Local -ErrorAction Stop

function Test-BurnBundle {
  <#
  .SYNOPSIS
    Recognize a bounded WiX Burn engine with an attached UX container, not a bare stub.
  .PARAMETER Path
    The local candidate executable.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([Parameter(Mandatory)][string]$Path)

  try { return (Get-BurnEngineInfo -Path $Path).UXSize -gt 0 }
  catch { return $false }
}

Export-ModuleMember -Function Test-BurnBundle, Get-BurnInfo, Expand-BurnInstaller, Get-BurnPartialMsiInfo
