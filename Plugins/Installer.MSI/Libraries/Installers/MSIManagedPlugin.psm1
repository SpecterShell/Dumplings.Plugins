# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'MSIPartial.psm1') -Scope Local -ErrorAction Stop

function Get-MsiManagedPluginProbe {
  <#
  .SYNOPSIS
    Recognize an untransformed base MSI with a valid product identity.
  .PARAMETER Path
    Literal filesystem path to the candidate file.
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([Parameter(Mandatory)][string]$Path)

  $Stream = [IO.File]::OpenRead($Path)
  try { $Result = Get-MsiPartialInfo -Stream $Stream }
  finally { $Stream.Dispose() }
  if ($Result.Status -ceq 'Complete' -and $Result.Metadata.ProductCode) {
    return @{ Applicability = 'match'; Role = 'outer'; Context = [pscustomobject]@{ ProductCode = $Result.Metadata.ProductCode } }
  }
  if ($Result.Reason -cin 'ReadError', 'LimitExceeded') {
    throw "Managed MSI probe was incomplete ($($Result.Reason)): $($Result.Diagnostic)"
  }
  return @{ Applicability = 'mismatch' }
}

function Get-MsiManagedPluginInspection {
  <#
  .SYNOPSIS
    Inspect a base MSI in the managed parser runspace.
  .PARAMETER Path
    Literal filesystem path to the MSI.
  .PARAMETER Options
    Optional managed MaximumReadBytes and MaximumBinaryBytes limits.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][string]$Path, [Collections.IDictionary]$Options = @{})

  foreach ($Key in $Options.get_Keys()) {
    if ($Key -notin 'MaximumReadBytes', 'MaximumBinaryBytes') { throw "Managed MSI inspection does not support option '$Key'." }
  }
  Get-MsiManagedInstallerInfo -Path $Path @Options
}

Export-ModuleMember -Function Get-MsiManagedPluginProbe, Get-MsiManagedPluginInspection
