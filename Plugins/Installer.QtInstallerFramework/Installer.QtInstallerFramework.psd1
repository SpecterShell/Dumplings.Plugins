# SPDX-License-Identifier: GPL-3.0-or-later
@{
  RootModule           = 'Installer.QtInstallerFramework.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = 'ff072b8b-b743-4c1c-8ae6-71dec41ee17b'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-QtInstallerFrameworkFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'qt-installer-framework'
      Factory         = 'New-QtInstallerFrameworkFamilyPlugin'
      Requires        = @()
    }
  }
}
