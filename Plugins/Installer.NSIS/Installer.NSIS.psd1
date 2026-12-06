# SPDX-License-Identifier: GPL-3.0-or-later
@{
  RootModule           = 'Installer.NSIS.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '14ec4277-db58-4ded-adbb-d219df3fc249'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NSISFamilyPlugin', 'Invoke-NSISInstallerCommand')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'nsis'
      Factory         = 'New-NSISFamilyPlugin'
      Requires        = @()
    }
  }
}
