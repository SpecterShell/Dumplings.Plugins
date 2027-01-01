# SPDX-License-Identifier: MIT AND Apache-2.0
@{
  Id                = 'Installer.Toolkit'
  Version           = '0.1.0'
  Description       = 'Shared binary, archive, PE and installer family infrastructure.'
  License           = 'MIT AND Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @()
  Modules           = @('Libraries/Infrastructure/Runtime.psm1', 'Libraries/Infrastructure/Binary.psm1', 'Libraries/Infrastructure/FileSystem.psm1', 'Libraries/Infrastructure/Archive.psm1', 'Libraries/Infrastructure/Cabinet.psm1', 'Libraries/Infrastructure/Zip.psm1', 'Libraries/Infrastructure/PE.psm1', 'Libraries/Infrastructure/PEArchitecture.psm1', 'Libraries/Infrastructure/InstallerDiagnostics.psm1', 'Libraries/Infrastructure/InstallerEvidence.psm1', 'Libraries/Infrastructure/InstallerInspectionContract.psm1', 'Libraries/Infrastructure/InstallerFamilyRegistry.psm1', 'Libraries/Installers/Bootstrapper.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
