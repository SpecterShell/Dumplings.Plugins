#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

function Format-WinGetRepositoryReadTrace {
  <#
  .SYNOPSIS
    Format a structured WinGet repository read-chain trace into a concise human-readable arrow string.
  .PARAMETER Trace
    A ReadChain result dictionary containing a Trace key, or the Trace entry array itself.
  .PARAMETER IncludeSkipped
    Include NotQueried sources (omitted by default in FirstFound listings).
  .OUTPUTS
    A single-line summary such as "Local(winget-pkgs)=PackageNotFound -> GitHub(SpecterShell/winget-pkgs@abc1234)=Found".
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][AllowEmptyCollection()]$Trace,
    [switch]$IncludeSkipped
  )

  $Entries = if ($Trace -is [Collections.IDictionary] -and $Trace.Contains('Trace')) {
    @($Trace['Trace'])
  } else {
    @($Trace)
  }

  $Parts = [Collections.Generic.List[string]]::new()
  foreach ($Entry in $Entries) {
    if ($null -eq $Entry) { continue }
    $Status = if ($Entry -is [Collections.IDictionary]) {
      if ($Entry.Contains('Status')) { [string]$Entry['Status'] } else { '' }
    } else {
      [string](($Entry.PSObject.Properties['Status'])?.Value ?? '')
    }
    if ([string]::IsNullOrWhiteSpace($Status)) { continue }
    if (-not $IncludeSkipped -and $Status -ceq 'NotQueried') { continue }

    $Kind = if ($Entry -is [Collections.IDictionary]) {
      if ($Entry.Contains('Kind')) { [string]$Entry['Kind'] } else { 'Source' }
    } else {
      [string](($Entry.PSObject.Properties['Kind'])?.Value ?? 'Source')
    }
    $Source = if ($Entry -is [Collections.IDictionary]) {
      if ($Entry.Contains('Source')) { [string]$Entry['Source'] } else { '' }
    } else {
      [string](($Entry.PSObject.Properties['Source'])?.Value ?? '')
    }
    if (-not [string]::IsNullOrWhiteSpace($Source)) {
      $Parts.Add("${Kind}(${Source})=${Status}")
    } else {
      $Parts.Add("${Kind}=${Status}")
    }
  }
  return ($Parts -join ' -> ')
}

Export-ModuleMember -Function Format-WinGetRepositoryReadTrace
