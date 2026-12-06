# SPDX-License-Identifier: Apache-2.0

# Return the release verbatim so each task can use its own asset and metadata rules.
param (
  [Parameter(Mandatory)][System.Collections.IDictionary]$Options,
  $Services,
  $Scope,
  [scriptblock]$Request
)

$Uri = [uri]"https://api.github.com/repos/$($Options.Repository)/releases/latest"
if ($Request) { & $Request $Uri }
else { Invoke-GitHubApi -Uri $Uri -ErrorAction Stop }
