# SPDX-License-Identifier: Apache-2.0

$script:DellUpdatePackage = Import-Module -Name (Join-Path $PSScriptRoot 'DellUpdatePackage.psm1') -Scope Local -PassThru -ErrorAction Stop

function Get-DellUpdatePackageStandaloneInfo {
  <#
  .SYNOPSIS
    Inspect a Dell wrapper and its directly selected MSI without the host analyzer.
  .DESCRIPTION
    Configured executable payloads are reported but not analyzed recursively.
    The wrapper inventory is not substituted for the selected installer's ARP.
  .PARAMETER Path
    The Dell Update Package PE.
  .PARAMETER SkipNestedAnalysis
    Return only wrapper metadata even if the configured payload is an MSI.
  .PARAMETER MaximumExpandedBytes
    Maximum catalog and temporary extraction bytes.
  .PARAMETER CommandLine
    Optional virtual outer command line, used only as static evidence.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param(
    [Parameter(Mandatory)][string]$Path,
    [switch]$SkipNestedAnalysis,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumExpandedBytes = 4294967296,
    [AllowEmptyString()][string]$CommandLine = ''
  )

  $context = & $script:DellUpdatePackage {
    param($Candidate, $Limit)
    Open-DellUpdatePackage -Path $Candidate -MaximumExpandedBytes $Limit
  } $Path $MaximumExpandedBytes
  try {
    $outerOnly = $SkipNestedAnalysis -or $context.Selected.Count -ne 1 -or [IO.Path]::GetExtension($context.Selected[0].FullName) -ine '.msi'
    Get-DellUpdatePackageInfo -Path $Path -AnalysisContext $context -SkipNestedAnalysis:$outerOnly -MaximumExpandedBytes $MaximumExpandedBytes -CommandLine $CommandLine
  } finally {
    Close-InstallerArchiveRange -Context $context.ArchiveContext
  }
}

Export-ModuleMember -Function Test-DellUpdatePackage, Get-DellUpdatePackageStandaloneInfo, Expand-DellUpdatePackage
