# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'sparkle-appcast'
  Requires        = @{ 'http' = 'Source.Sparkle' }
  Reader          = 'Libraries/Read-Sparkle.ps1'
  Validator       = 'Libraries/Test-SparkleOptions.ps1'
}
