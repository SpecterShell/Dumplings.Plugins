# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.AKInstaller.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = 'c0c50196-e7e2-4582-a38e-cfb96720aab5'
  Author               = 'Dumplings contributors'
  Description          = 'Standalone native AKInstaller installer family for Dumplings.'
  PowerShellVersion    = '7.6'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'akinstaller'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'AKInstaller'
      Probe                   = 'Test-AKInstaller'
      Inspect                 = 'Get-AKInstallerInfo'
      Expand                  = 'Expand-AKInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('AK Installer')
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
        'Content.Text:Libraries/Data/Text.psm1'
        'Data.Object:Libraries/Data/Object.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Cabinet.psm1'
        'Installer.Toolkit:Libraries/NativeFamily/Initialize-NativeMsiCabinet.psm1'
        'Installer.MSI:Libraries/Installers/MSI.psm1'
        'Installer.MSI:Libraries/Installers/MSIPartial.psm1'
      )
    }
  }
}
