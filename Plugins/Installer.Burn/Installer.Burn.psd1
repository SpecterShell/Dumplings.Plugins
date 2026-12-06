# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.Burn.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = 'b9c2231a-ea30-4b2d-97ee-518c30cbea49'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'burn'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'BurnNative'
      Probe                 = 'Test-BurnBundle'
      Inspect               = 'Get-BurnInfo'
      Expand                = 'Expand-BurnInstaller'
      Partial               = @{
        Fields  = @('Msi')
        Command = 'Get-BurnPartialMsiInfo'
      }
      Aliases               = @('WiX Burn', 'WiX Bootstrapper')
      Imports               = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PEArchitecture.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Cabinet.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
      )
    }
  }
}
