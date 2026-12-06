# SPDX-License-Identifier: Apache-2.0

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

function Read-ProtocolsFromNSIS {
  <#
  .SYNOPSIS
    Read URL protocol names registered by an NSIS installer.
  .PARAMETER Path
    Path to the NSIS installer.
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory)]
    [string]$Path
  )

  process {
    (Get-NSISInfo -Path $Path).Protocols
  }
}

function Read-FileExtensionsFromNSIS {
  <#
  .SYNOPSIS
    Read file extensions registered by an NSIS installer.
  .PARAMETER Path
    Path to the NSIS installer.
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory)]
    [string]$Path
  )

  process {
    (Get-NSISInfo -Path $Path).FileExtensions
  }
}

Export-ModuleMember -Function Read-ProtocolsFromNSIS, Read-FileExtensionsFromNSIS
