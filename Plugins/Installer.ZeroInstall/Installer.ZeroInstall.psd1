# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.ZeroInstall.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '64dd21d8-550c-43f2-b388-bcde85a1b64d'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'zero-install'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'ZeroInstall'
      Probe                   = 'Test-ZeroInstallInstaller'
      Inspect                 = 'Get-ZeroInstallInfo'
      Expand                  = 'Expand-ZeroInstallInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('ZeroInstall', 'Zero Install')
      Imports                 = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Content.Text:Libraries/Data/Text.psm1'
        'Data.Object:Libraries/Data/Object.psm1'
      )
    }
  }
}
