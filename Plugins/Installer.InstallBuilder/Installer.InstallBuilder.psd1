# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.InstallBuilder.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = '93269c40-5713-423b-b46c-99158b0fcd23'
  Author               = 'Dumplings contributors'
  Description          = 'Standalone native InstallBuilder installer family for Dumplings.'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'installbuilder'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'InstallBuilder'
      Probe                   = 'Test-InstallBuilder'
      Inspect                 = 'Get-InstallBuilderInfo'
      Expand                  = 'Expand-InstallBuilderInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('install-builder', 'BitRock')
      Imports                 = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerEvidence.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PEArchitecture.psm1'
        'Installer.PE:Libraries/Infrastructure/PEDependency.psm1'
      )
    }
  }
}
