# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'Install4j.psm1') -Scope Local -ErrorAction Stop

function Test-Install4jPluginStructure {
  <#
  .SYNOPSIS
    Identify a PE with a validated install4j launcher or ContentCollector table.
  .PARAMETER Path
    The candidate installer. Standalone configurations and string-only evidence do not match.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([Parameter(Mandatory)][string]$Path)

  if (-not (Get-PELayout -Path $Path)) { return $false }
  $Format = Get-Install4jFormatInfo -Path $Path -StructuralOnly
  return [bool]($Format.IsInstall4j -and $Format.MediaType -eq 'WindowsSetupExecutable')
}

Export-ModuleMember -Function Test-Install4jPluginStructure, Get-Install4jInfo, Expand-Install4jInstaller
