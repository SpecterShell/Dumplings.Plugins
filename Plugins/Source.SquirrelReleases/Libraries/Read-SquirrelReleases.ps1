# SPDX-License-Identifier: Apache-2.0

param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

. (Join-Path $PSScriptRoot 'ConvertFrom-SquirrelReleases.ps1')

[Net.Http.HttpClient]$Client = $Services['http']
$Response = $Client.GetAsync([uri]$Options['Uri'], [Net.Http.HttpCompletionOption]::ResponseContentRead).GetAwaiter().GetResult()
try {
  $null = $Response.EnsureSuccessStatusCode()
  # The old stream reader uses UTF-8 unless a BOM indicates another encoding.
  $Reader = [IO.StreamReader]::new($Response.Content.ReadAsStream())
  try { $Content = $Reader.ReadToEnd() }
  finally { $Reader.Dispose() }
} finally { $Response.Dispose() }

ConvertFrom-SquirrelReleases -Content $Content
