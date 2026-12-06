# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.InstallAnywhere.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '6b8e87aa-0e07-4b58-ad6d-36c7da9d875a'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'install-anywhere'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'InstallAnywhere'
      Probe                 = 'Test-InstallAnywhereInstaller'
      Inspect               = 'Get-InstallAnywhereInfo'
      Expand                = 'Expand-InstallAnywhereInstaller'
      Aliases               = @('InstallAnywhere', 'Install Anywhere')
      Imports               = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerEvidence.psm1'
      )
    }
  }
}
