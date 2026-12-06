# SPDX-License-Identifier: Apache-2.0

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

function Test-InnoDualScope {
  <#
  .SYNOPSIS
    Test whether an Inno Setup installer supports both user and machine scope via command-line switches.
  .PARAMETER Path
    The path to the Inno Setup installer.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Inno Setup installer')]
    [string]$Path
  )

  process {
    (Get-InnoInfo -Path $Path).SupportsDualScope
  }
}

function Read-SupportedScopesFromInno {
  <#
  .SYNOPSIS
    Read the install scopes supported by an Inno Setup installer.
  .PARAMETER Path
    The path to the Inno Setup installer.
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Inno Setup installer')]
    [string]$Path
  )

  process {
    (Get-InnoInfo -Path $Path).SupportedScopes
  }
}

Export-ModuleMember -Function Test-InnoDualScope, Read-SupportedScopesFromInno
