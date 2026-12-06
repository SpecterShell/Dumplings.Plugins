# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.DotNetInstaller.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = 'a3147f9e-5c61-466d-a4c1-c820e133b8a5'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  VariablesToExport    = @()
  AliasesToExport      = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'dotnet-installer'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable   = $true
      Module                  = 'DotNetInstaller'
      Probe                   = 'Test-DotNetInstaller'
      Inspect                 = 'Get-DotNetInstallerInfo'
      Expand                  = 'Expand-DotNetInstaller'
      SupportsCollisionAction = $true
      Aliases                 = @('dotNetInstaller', 'dotNet Installer')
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
