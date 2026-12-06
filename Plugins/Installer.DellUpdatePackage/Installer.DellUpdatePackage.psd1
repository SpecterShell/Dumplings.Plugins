# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.DellUpdatePackage.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '625b2111-af3d-445b-9bde-101a34575a1d'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'dell-update-package'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'DellUpdatePackageNative'
      Probe                   = 'Test-DellUpdatePackage'
      Inspect                 = 'Get-DellUpdatePackageStandaloneInfo'
      Expand                  = 'Expand-DellUpdatePackage'
      SupportsCollisionAction = $true
      Aliases                 = @('Dell Update Package', 'Dell DUP')
      Imports                 = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Cabinet.psm1'
        'Installer.Toolkit:Libraries/Installers/Bootstrapper.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerEvidence.psm1'
        'Content.Text:Libraries/Data/Text.psm1'
        'Data.Object:Libraries/Data/Object.psm1'
        'Installer.Toolkit:Libraries/NativeFamily/Initialize-NativeMsiCabinet.psm1'
        'Installer.MSI:Libraries/Installers/MSI.psm1'
      )
    }
  }
}
