# SPDX-License-Identifier: Apache-2.0

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Scope', Justification = 'Core supplies a task scope; this reader uses the run-owned HTTP client and creates no task resources.')]
param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

$Repository = $Options['Repository']
$Uri = "https://api.atomgit.com/api/v5/repos/$Repository/releases/latest"
[Net.Http.HttpClient]$Client = $Services['http']
$Content = $Client.GetStringAsync([uri]$Uri).GetAwaiter().GetResult()
$Release = ConvertFrom-Json -InputObject $Content -NoEnumerate -ErrorAction Stop
if ($Release -isnot [pscustomobject] -or $Release.tag_name -isnot [string] -or
  [string]::IsNullOrWhiteSpace($Release.tag_name) -or $Release.assets -isnot [array]) {
  throw 'Expected an AtomGit release object with a nonempty tag_name and an assets array.'
}
$Release
