# SPDX-License-Identifier: Apache-2.0
# Pure name and publisher normalization for manifest comparison.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
Set-StrictMode -Version 3

$script:WinGetLegalEntitySuffixes = @(
  'AB', 'AD', 'AG', 'APS', 'AS', 'ASA', 'BV', 'CO', 'COMPANY', 'CORP', 'CORPORATION', 'CV', 'DOO',
  'EV', 'GES', 'GESMBH', 'GMBH', 'HOLDING', 'HOLDINGS', 'INC', 'INCORPORATED', 'KG', 'KS', 'LIMITED',
  'LLC', 'LP', 'LTD', 'LTDA', 'MBH', 'NV', 'PLC', 'PS', 'PTY', 'PVT', 'SA', 'SARL', 'SC', 'SCA',
  'SL', 'SP', 'SPA', 'SRL', 'SRO', 'SUBSIDIARY'
)

Import-Module (Join-Path $PSScriptRoot 'WinGetManifestAssembly.psm1') -Scope Local -ErrorAction Stop

function Import-WinGetNormalizationFast {
  if (([System.Management.Automation.PSTypeName]'Dumplings.WinGet.WinGetManifestFast').Type) { return }
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/WinGetManifestFast.cs') -ErrorAction Stop).FullName
  Invoke-WinGetCachedTypeLoad -Name 'Dumplings.WinGetManifestFast' -SourcePath $SourcePath -TypeName 'Dumplings.WinGet.WinGetManifestFast' -MutexName 'Local\Dumplings-WinGetManifestFast-Loader'
}

function ConvertTo-WinGetNameWithoutNoise {
  param (
    [Parameter()]
    [string]$Value,

    [Parameter()]
    [switch]$Publisher
  )

  Import-WinGetNormalizationFast
  return [Dumplings.WinGet.WinGetManifestFast]::RemoveNoise($Value, $Publisher.IsPresent)
}

function ConvertTo-WinGetNormalizedTokenString {
  param (
    [Parameter()]
    [string]$Value,

    [Parameter()]
    [switch]$Publisher
  )

  Import-WinGetNormalizationFast
  return [Dumplings.WinGet.WinGetManifestFast]::NormalizeTokenString($Value, $Publisher.IsPresent)
}

function ConvertTo-WinGetNormalizedNameAndPublisher {
  <#
  .SYNOPSIS
    Generate a WinGet-style normalized name and publisher pair
  .DESCRIPTION
    Generate the normalized package name, normalized publisher, and combined normalized pair used by Dumplings installed-entry matching.
    This follows WinGet's NameNormalizer behavior closely enough for validation workflows, but WinGet itself remains the authority for final repository matching.
  .PARAMETER Name
    The package display name to normalize
  .PARAMETER Publisher
    The package publisher to normalize
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, Mandatory, ValueFromPipelineByPropertyName, HelpMessage = 'The package display name to normalize')]
    [Alias('DisplayName', 'PackageName')]
    [string]$Name,

    [Parameter(Position = 1, ValueFromPipelineByPropertyName, HelpMessage = 'The package publisher to normalize')]
    [AllowNull()]
    [string]$Publisher
  )

  process {
    $NormalizedName = ConvertTo-WinGetNormalizedTokenString -Value $Name
    $NormalizedPublisher = ConvertTo-WinGetNormalizedTokenString -Value $Publisher -Publisher

    [pscustomobject]@{
      Name                       = $Name
      Publisher                  = $Publisher
      NormalizedName             = $NormalizedName
      NormalizedPublisher        = $NormalizedPublisher
      NormalizedNameAndPublisher = "${NormalizedPublisher}.${NormalizedName}"
    }
  }
}

Export-ModuleMember -Function ConvertTo-WinGetNormalizedNameAndPublisher
