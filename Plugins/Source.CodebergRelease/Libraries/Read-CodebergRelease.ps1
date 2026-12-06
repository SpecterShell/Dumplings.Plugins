# SPDX-License-Identifier: Apache-2.0

param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

$Repository = $Options['Repository']
$Uri = "https://codeberg.org/api/v1/repos/$Repository/releases/latest"
[Net.Http.HttpClient]$Client = $Services['http']
$Content = $Client.GetStringAsync([uri]$Uri).GetAwaiter().GetResult()
$Release = ConvertFrom-Json -InputObject $Content -NoEnumerate -ErrorAction Stop
if ($Release -is [array] -or $Release -isnot [pscustomobject] -or
  $Release.tag_name -isnot [string] -or [string]::IsNullOrWhiteSpace($Release.tag_name)) {
  throw 'Expected a Codeberg release object with a nonempty tag_name.'
}
$Release
