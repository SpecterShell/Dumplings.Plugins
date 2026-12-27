# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.Burn'
  Version           = '0.1.0'
  Description       = 'Reads WiX Burn bundle metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/Burn.psm1')
  Exports           = @(
    'Expand-BurnInstaller'
    'Get-BurnBootstrapperApplicationData'
    'Get-BurnEngineInfo'
    'Get-BurnInfo'
    'Get-BurnManifest'
    'Get-BurnPackageArchitectureInfo'
    'Get-BurnPartialMsiInfo'
    'Get-BurnScopeInfo'
    'Get-BurnStub'
    'Get-BurnUXPayload'
    'Read-ProductCodeFromBurn'
    'Read-ProductNameFromBurn'
    'Read-ScopeFromBurn'
    'Read-SupportedScopesFromBurn'
    'Read-UnsupportedArchitecturesFromBurn'
    'Read-UpgradeCodeFromBurn'
    'Test-BurnDualScope'
    'Test-BurnUnsupportedArchitecture'
  )
  Runtime           = 'Runtime.ps1'
}
