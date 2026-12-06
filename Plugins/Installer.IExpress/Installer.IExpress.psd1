# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.IExpress.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '9dc17871-dce5-4f5a-a92e-3f82597190b0'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'iexpress'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'IExpressNative'
      Probe                   = 'Test-IExpressStructure'
      Inspect                 = 'Get-IExpressInfo'
      Expand                  = 'Expand-IExpressInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('IExpress/WExtract', 'WExtract')
      Imports                 = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Cabinet.psm1'
        'Installer.Toolkit:Libraries/Installers/Bootstrapper.psm1'
      )
    }
  }
}
