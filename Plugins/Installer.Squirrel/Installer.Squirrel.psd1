# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.Squirrel.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = 'd234d9af-2873-4eb0-9edc-5eaae0890162'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'squirrel'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'Squirrel'
      Probe                 = 'Test-SquirrelSetupLauncher'
      Inspect               = 'Get-SquirrelInfo'
      Aliases               = @('velopack', 'Squirrel/Velopack')
      Imports               = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PEArchitecture.psm1'
        'Installer.PE:Libraries/Infrastructure/PEDependency.psm1'
        'Content.Text:Libraries/Data/Text.psm1'
        'Data.Object:Libraries/Data/Object.psm1'
      )
    }
  }
}
