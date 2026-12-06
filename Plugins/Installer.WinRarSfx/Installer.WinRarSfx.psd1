# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.WinRarSfx.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = '28450c5b-38e6-4bc7-9e0a-9fb31901250f'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'winrar-sfx'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'WinRarSfx'
      Probe                 = 'Test-WinRarSfx'
      Inspect               = 'Get-WinRarSfxInfo'
      Expand                = 'Expand-WinRarSfx'
      Aliases               = @('WinRAR SFX', 'WinRAR GUI SFX', 'WinRarSfx')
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
