# SPDX-License-Identifier: Apache-2.0

param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

$Repository = $Options['Repository']
$Uri = "https://gitee.com/api/v5/repos/$Repository/releases/latest"
[Net.Http.HttpClient]$Client = $Services['http']
$Credential = $Services['credential.token']
if ($null -eq $Credential -or !$Credential.PSObject.Methods['GetToken']) {
  throw 'gitee-release requires a bound credential.token service.'
}
$Token = $Credential.GetToken()
if ($Token -isnot [securestring]) { throw 'gitee-release requires a valid GiteeToken from its bound credential service.' }
try {
  $Value = [Net.NetworkCredential]::new('', $Token).Password
  if (!$Value.Length -or $Value -match '[\s\p{Cc}]') {
    throw 'gitee-release requires a valid GiteeToken from its bound credential service.'
  }
  $Request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $Uri)
  try {
    $Request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $Value)
    $Value = $null
    $Response = $Client.SendAsync($Request, [Net.Http.HttpCompletionOption]::ResponseContentRead).GetAwaiter().GetResult()
    try {
      $null = $Response.EnsureSuccessStatusCode()
      $Content = $Response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    } finally { $Response.Dispose() }
  } finally { $Request.Dispose() }
} finally { $Token.Dispose() }

$Release = ConvertFrom-Json -InputObject $Content -NoEnumerate -ErrorAction Stop
if ($Release -is [array] -or $Release -isnot [pscustomobject] -or
  $Release.tag_name -isnot [string] -or [string]::IsNullOrWhiteSpace($Release.tag_name)) {
  throw 'Expected a Gitee release object with a nonempty tag_name.'
}
$Release
