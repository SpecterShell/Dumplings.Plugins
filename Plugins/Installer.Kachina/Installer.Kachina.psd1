# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.Kachina.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = 'b34f61fc-654c-4413-85d5-26afdf597ac6'
  Author               = 'Dumplings contributors'
  Description          = 'Standalone native Kachina installer family for Dumplings.'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'kachina'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'Kachina'
      Probe                   = 'Test-KachinaInstaller'
      Inspect                 = 'Get-KachinaInfo'
      Expand                  = 'Expand-KachinaInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('Kachina Installer')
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
