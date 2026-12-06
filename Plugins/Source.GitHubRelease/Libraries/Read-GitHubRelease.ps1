# SPDX-License-Identifier: Apache-2.0
# Import the exact client bound at startup into this worker, without exporting
# the client's helpers or relying on commands from PackageModule in global scope.
param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

$Client = Import-Module -Name $Services['github-api'] -Scope Local -PassThru -ErrorAction Stop
& $Client {
  param ($Reader, $ReleaseOptions)
  & $Reader -Options $ReleaseOptions
} (Join-Path $PSScriptRoot 'Read-GitHubLatestRelease.ps1') $Options
