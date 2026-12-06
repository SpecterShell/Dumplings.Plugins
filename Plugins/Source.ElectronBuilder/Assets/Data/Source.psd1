# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'electron-builder'
  Requires        = @{ 'http' = 'Source.ElectronBuilder' }
  Reader          = 'Libraries/Read-ElectronBuilder.ps1'
  Validator       = 'Libraries/Test-ElectronBuilderOptions.ps1'
}
