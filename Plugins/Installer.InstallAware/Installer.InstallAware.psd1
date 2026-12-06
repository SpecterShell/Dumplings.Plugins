# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.InstallAware.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = 'd83b9493-2f53-4fd7-8458-a896b4d1626b'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'install-aware'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'InstallAwarePlugin'
      Probe                 = 'Test-InstallAwarePluginStructure'
      Inspect               = 'Get-InstallAwareInfo'
      Expand                = 'Expand-InstallAwareInstaller'
      Aliases               = @('InstallAware')
      Imports               = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerEvidence.psm1'
      )
    }
  }
}
