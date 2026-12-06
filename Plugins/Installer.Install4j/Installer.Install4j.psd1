# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.Install4j.psm1'
  ModuleVersion        = '1.0.0'
  GUID                 = '9c9d2bf8-a690-448c-8d2a-b153a6a8bcdb'
  Author               = 'Dumplings contributors'
  Description          = 'Standalone native install4j installer family for Dumplings.'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'install4j'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'Install4jPlugin'
      Probe                   = 'Test-Install4jPluginStructure'
      Inspect                 = 'Get-Install4jInfo'
      Expand                  = 'Expand-Install4jInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('install4j-exe')
      Imports                 = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
      )
    }
  }
}
