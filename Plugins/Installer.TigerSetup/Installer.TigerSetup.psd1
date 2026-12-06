@{
  RootModule           = 'Installer.TigerSetup.psm1'
  ModuleVersion        = '0.1.0'
  GUID                 = '0a594738-05a1-4ad7-b8ae-19bb91f6d820'
  PowerShellVersion    = '7.4'
  CompatiblePSEditions = @('Core')
  FunctionsToExport    = @('New-NativeInstallerFamilyPlugin')
  CmdletsToExport      = @()
  AliasesToExport      = @()
  VariablesToExport    = @()
  PrivateData          = @{
    DumplingsInstallerPlugin = @{
      ContractVersion = 1
      Id              = 'tiger-setup'
      Factory         = 'New-NativeInstallerFamilyPlugin'
      Requires        = @()
    }
    NativeParser             = @{
      ShareDefaultTypeTable = $true
      Module                = 'TigerSetup'
      Probe                 = 'Test-TigerSetupInstaller'
      Inspect               = 'Get-TigerSetupInfo'
      Expand                = 'Expand-TigerSetupInstaller'
      Aliases               = @('TigerSetup', 'Tiger Setup')
      Imports               = @(
        'Installer.Toolkit:Libraries/Infrastructure/Runtime.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Binary.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/FileSystem.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/Archive.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/PE.psm1'
        'Installer.Toolkit:Libraries/Infrastructure/InstallerDiagnostics.psm1'
      )
    }
  }
}
