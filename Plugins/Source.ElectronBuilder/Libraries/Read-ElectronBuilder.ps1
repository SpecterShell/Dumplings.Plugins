# SPDX-License-Identifier: Apache-2.0

param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

[Net.Http.HttpClient]$Client = $Services['http']
$Content = $Client.GetStringAsync([uri]$Options['Uri']).GetAwaiter().GetResult()

# Keep file order and relative URLs intact; choosing an installer is a task decision.
ConvertFrom-ElectronBuilderUpdateFeed -Content $Content
