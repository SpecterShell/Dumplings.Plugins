# SPDX-License-Identifier: Apache-2.0

$script:ChromiumSetup = Import-Module -Name (Join-Path $PSScriptRoot 'ChromiumSetup.psm1') -Scope Local -PassThru -ErrorAction Stop

function Test-ChromiumSetupStructure {
  <#
  .SYNOPSIS
    Recognize mini-installer, Chromium Updater, or Omaha resource layouts without unpacking them.
  .PARAMETER Path
    The candidate PE.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)][string]$Path)

  try {
    & $script:ChromiumSetup {
      param($Candidate)
      $context = Open-ChromiumSetupContext -Path $Candidate
      try { return [bool]$context.Evidence.Variant }
      finally { Close-ChromiumSetupContext -Context $context }
    } $Path
  } catch {
    return $false
  }
}

Export-ModuleMember -Function Test-ChromiumSetupStructure, Get-ChromiumSetupInfo, Expand-ChromiumSetupInstaller
