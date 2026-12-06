# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'codeberg-release'
  Requires        = @{ 'http' = 'Source.CodebergRelease' }
  Reader          = 'Libraries/Read-CodebergRelease.ps1'
  Validator       = 'Libraries/Test-CodebergReleaseOptions.ps1'
}
