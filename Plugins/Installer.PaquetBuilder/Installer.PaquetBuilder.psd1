# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.PaquetBuilder.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = 'ba03feef-ff80-479e-84e7-f3ba04fe1582'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'paquet-builder'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'PaquetBuilder'
      Probe                 = 'Test-PaquetBuilder'
      Inspect               = 'Get-PaquetBuilderInfo'
      Expand                = 'Expand-PaquetBuilderInstaller'
      Aliases               = @('Paquet Builder')
      Imports               = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Cabinet.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerEvidence.psm1'
        'Installer.Toolkit:Libraries/NativeFamily/Initialize-NativeMsiCabinet.psm1'
        'Installer.MSI:Libraries/Installers/MSI.psm1'
      )
    }
  }
}
