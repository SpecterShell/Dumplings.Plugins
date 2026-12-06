# SPDX-License-Identifier: Apache-2.0

$script:QSetup = Import-Module -Name (Join-Path $PSScriptRoot 'QSetup.psm1') -Scope Local -PassThru -ErrorAction Stop

function Test-QSetupStructure {
  <#
  .SYNOPSIS
    Recognize QSetup framing without running the aggregate or following companions.
  .PARAMETER Path
    The candidate PE path.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param([Parameter(Mandatory)][string]$Path)

  try {
    & $script:QSetup {
      param($File)
      $layout = Get-QSetupLayout -Path $File
      # A footerless direct-record overlay has no QSetup-specific framing.
      return [bool]($layout.Complete -and (
          $layout.SplitDescriptor -or ($layout.Footer -and $layout.Records.Count) -or
          ($layout.Preamble.StructuralRoute -ne 'DirectRecords' -and 'Setup.txt' -in $layout.Records.Name)
        ))
    } $Path
  } catch {
    return $false
  }
}

Export-ModuleMember -Function Test-QSetupStructure, Get-QSetupInfo, Expand-QSetupInstaller
