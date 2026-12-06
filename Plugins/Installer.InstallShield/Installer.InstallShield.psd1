# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.InstallShield.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = 'ae5d9211-0027-44fa-aaea-a8d8f3ea1e57'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-InstallShieldFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'installshield'
      Factory         = 'New-InstallShieldFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      Module         = 'InstallShieldNative'
      Probe          = 'Test-InstallShieldSetup'
      Inspect        = 'Get-InstallShieldSetupInfo'
      Expand         = 'Expand-InstallShieldSetup'
      AdvancedUI     = 'Get-InstallShieldSuiteInfo'
      InstallScript  = 'Get-InstallShieldSetupScriptInfo'
      'Selected-Msi' = 'Get-InstallShieldSetupMsi'
      Aliases        = @('InstallScript', 'InstallShield Advanced UI')
      Imports        = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Cabinet.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerEvidence.psm1'
        'Content.Text:Libraries/Data/Text.psm1'
        'Data.Object:Libraries/Data/Object.psm1'
        'Libraries/Installers/InstallShieldMsi.psm1'
      )
    }
  }
}
