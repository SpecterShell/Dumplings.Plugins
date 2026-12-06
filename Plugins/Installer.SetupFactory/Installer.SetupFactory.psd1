# SPDX-License-Identifier: GPL-3.0-or-later
@{
  RootModule           = 'Installer.SetupFactory.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = 'a6aefaa4-25a8-4e28-a86f-40080c7d961d'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-SetupFactoryFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'setup-factory'
      Factory         = 'New-SetupFactoryFamilyPlugin'
      Requires        = @()
    }
  }
}
