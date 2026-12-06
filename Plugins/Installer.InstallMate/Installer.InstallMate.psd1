# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.InstallMate.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = '3bfdc740-c45a-4a12-a8ec-24906cd3edbd'
  Author               = 'Dumplings contributors'
  Description          = 'Standalone native InstallMate installer family for Dumplings.'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'installmate'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'InstallMate'
      Probe                   = 'Test-InstallMate'
      Inspect                 = 'Get-InstallMateInfo'
      Expand                  = 'Expand-InstallMateInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('Tarma Installer')
      Imports                 = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerEvidence.psm1'
      )
    }
  }
}
