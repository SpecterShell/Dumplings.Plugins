# SPDX-License-Identifier: GPL-2.0-or-later
@{
  RootModule           = 'Installer.AdvancedInstaller.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '0f266db8-39ff-4520-bfc8-622244d5ce01'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-AdvancedInstallerFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'advanced-installer'
      Factory         = 'New-AdvancedInstallerFamilyPlugin'
      Requires        = @('installer.msi')
    }
  }
}
