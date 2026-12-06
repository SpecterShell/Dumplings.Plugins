# SPDX-License-Identifier: Apache-2.0
@{
  RootModule           = 'Installer.MSIX.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '324b6713-1518-4ad7-b2fa-4364a5750120'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'msix'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'MSIX'
      Probe                 = 'Test-MSIXInstaller'
      Inspect               = 'Get-MSIXInfo'
      Partial               = @{ Command = 'Get-MSIXPartialInfo'; Fields = @('Manifest', 'PackageKind', 'SignatureSha256') }
      Aliases               = @('appx', 'msixbundle', 'appxbundle')
      Imports               = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
      )
    }
  }
}
