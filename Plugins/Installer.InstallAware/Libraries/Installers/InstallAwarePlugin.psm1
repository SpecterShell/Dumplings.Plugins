# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'InstallAware.psm1') -Scope Local -ErrorAction Stop

function Test-InstallAwarePluginStructure {
  <#
  .SYNOPSIS
    Require a project file in the validated InstallAware PE overlay.
  .PARAMETER Path
    Candidate installer path. A generic 7z data directory or setup filename is not enough to match.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([Parameter(Mandatory)][string]$Path)

  try { $Info = Get-InstallAwareInfo -Path $Path -ErrorAction Stop }
  catch { return $false }
  return [bool]($Info.ExtractedFiles -match '(?i)(?:^|[/\\])(?:mia\.lib|[^/\\]+\.mia)$')
}

Export-ModuleMember -Function Test-InstallAwarePluginStructure, Get-InstallAwareInfo, Expand-InstallAwareInstaller
