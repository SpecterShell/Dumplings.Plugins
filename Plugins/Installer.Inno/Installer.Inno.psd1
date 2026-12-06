# SPDX-License-Identifier: GPL-3.0-or-later
@{
  RootModule           = 'Installer.Inno.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '25bf291c-a8c8-40b7-aa5b-c83bed1dd188'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-InnoFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'inno'
      Factory         = 'New-InnoFamilyPlugin'
      Requires        = @()
    }
  }
}
