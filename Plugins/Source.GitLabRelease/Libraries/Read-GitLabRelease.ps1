# SPDX-License-Identifier: Apache-2.0

param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

$Id = ([long]$Options['ProjectId']).ToString([Globalization.CultureInfo]::InvariantCulture)
$Uri = "https://gitlab.com/api/v4/projects/$Id/releases/permalink/latest"
[Net.Http.HttpClient]$Client = $Services['http']
$Content = $Client.GetStringAsync([uri]$Uri).GetAwaiter().GetResult()
$Release = ConvertFrom-Json -InputObject $Content -NoEnumerate -ErrorAction Stop
if ($Release -is [array] -or $Release -isnot [pscustomobject] -or
  $Release.tag_name -isnot [string] -or [string]::IsNullOrWhiteSpace($Release.tag_name)) {
  throw 'Expected a GitLab release object with a nonempty tag_name.'
}
$Release
