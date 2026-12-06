# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.MicaSetup.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = 'aa36b655-8622-4d08-b7dd-e07ac9cae58b'
  Author               = 'Dumplings contributors'
  Description          = 'Standalone native MicaSetup installer family for Dumplings.'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'micasetup'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'MicaSetup'
      Probe                   = 'Test-MicaSetupInstaller'
      Inspect                 = 'Get-MicaSetupInfo'
      Expand                  = 'Expand-MicaSetupInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('Mica Setup')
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
