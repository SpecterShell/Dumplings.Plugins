# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'gitee-release'
  Requires        = @{ 'credential.token' = 'Source.GiteeRelease'; 'http' = 'Source.GiteeRelease' }
  Reader          = 'Libraries/Read-GiteeRelease.ps1'
  Validator       = 'Libraries/Test-GiteeReleaseOptions.ps1'
}
