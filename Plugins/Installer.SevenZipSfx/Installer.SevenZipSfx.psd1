# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.SevenZipSfx.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = 'e3ee5880-bc9e-4ea7-be4a-c0bb4b8e9691'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'seven-zip-sfx'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'SevenZipSfx'
      Probe                 = 'Test-SevenZipSfx'
      Inspect               = 'Get-SevenZipSfxInfo'
      Expand                = 'Expand-SevenZipSfx'
      Aliases               = @('7-Zip SFX', '7zSfx', 'SevenZipSfx')
      Imports               = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Content.Text:Libraries/Data/Text.psm1'
        'Installer.Toolkit:Libraries/Installers/Bootstrapper.psm1'
      )
    }
  }
}
