# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'squirrel-releases'
  Requires        = @{ 'http' = 'Source.SquirrelReleases' }
  Reader          = 'Libraries/Read-SquirrelReleases.ps1'
  Validator       = 'Libraries/Test-SquirrelReleasesOptions.ps1'
}
