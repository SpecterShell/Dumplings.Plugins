# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.ChromiumSetup.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '0337f27a-8178-4b80-af7b-a51706d154b1'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'chromium-setup'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'ChromiumSetupNative'
      Probe                   = 'Test-ChromiumSetupStructure'
      Inspect                 = 'Get-ChromiumSetupInfo'
      Expand                  = 'Expand-ChromiumSetupInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('Chromium Setup', 'Chromium Mini Installer', 'Chromium Updater', 'Omaha')
      Imports                 = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Cabinet.psm1'
      )
    }
  }
}
