# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'github-release'
  Requires        = @{ 'github-api' = 'Network.GitHub' }
  Reader          = 'Libraries/Read-GitHubRelease.ps1'
  Validator       = 'Libraries/Test-GitHubReleaseOptions.ps1'
}
