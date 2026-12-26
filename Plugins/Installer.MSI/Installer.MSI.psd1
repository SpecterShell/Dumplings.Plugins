# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.MSI.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = '93d1f861-d29d-48c8-a66f-9e08077468a6'
  PowerShellVersion    = '7.6'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-MsiInProcessFamilyPlugin', 'New-MsiFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'msi'
      Factory         = 'New-MsiInProcessFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      Module  = 'MSIPlugin'
      Probe   = 'Get-MsiPluginProbe'
      Inspect = 'Get-MsiPluginInspection'
      Imports = @(
        'Libraries/Infrastructure/Runtime.psm1'
        'Libraries/Infrastructure/Binary.psm1'
        'Libraries/Infrastructure/FileSystem.psm1'
        'Libraries/Infrastructure/Archive.psm1'
        'Libraries/Infrastructure/Cabinet.psm1'
        'Libraries/Infrastructure/PE.psm1'
        'Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Libraries/Infrastructure/InstallerEvidence.psm1'
        'Libraries/Infrastructure/InstallerFamilyRegistry.psm1'
        'Installer.InstallShield:Libraries/Installers/InstallShieldMsi.psm1'
        'Installer.ChromiumSetup:Libraries/Installers/ChromiumUpdater.psm1'
        'Libraries/Installers/MSI.psm1'
      )
    }
    ManagedParser            = @{
      Module  = 'MSIManagedPlugin'
      Probe   = 'Get-MsiManagedPluginProbe'
      Inspect = 'Get-MsiManagedPluginInspection'
      Imports = @(
        'Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Libraries/Infrastructure/InstallerEvidence.psm1'
        'Libraries/Infrastructure/InstallerFamilyRegistry.psm1'
        'Installer.InstallShield:Libraries/Installers/InstallShieldMsi.psm1'
        'Installer.ChromiumSetup:Libraries/Installers/ChromiumUpdater.psm1'
        'Libraries/Installers/MSIManaged.psm1'
      )
    }
  }
}
