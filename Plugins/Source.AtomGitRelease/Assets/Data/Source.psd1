# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'atomgit-release'
  Requires        = @{ 'http' = 'Source.AtomGitRelease' }
  Reader          = 'Libraries/Read-AtomGitRelease.ps1'
  Validator       = 'Libraries/Test-AtomGitReleaseOptions.ps1'
}
