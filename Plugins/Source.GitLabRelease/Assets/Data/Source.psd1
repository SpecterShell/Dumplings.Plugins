# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'gitlab-release'
  Requires        = @{ 'http' = 'Source.GitLabRelease' }
  Reader          = 'Libraries/Read-GitLabRelease.ps1'
  Validator       = 'Libraries/Test-GitLabReleaseOptions.ps1'
}
