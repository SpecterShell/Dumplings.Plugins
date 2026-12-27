# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.InstallAnywhere'
  Version           = '0.1.0'
  Description       = 'Reads InstallAnywhere setup files.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/InstallAnywhere.psm1')
  Exports           = @(
    'Expand-InstallAnywhereInstaller'
    'Get-InstallAnywhereActionEligibility'
    'Get-InstallAnywhereInfo'
    'Read-FileExtensionsFromInstallAnywhere'
    'Read-ProductCodeFromInstallAnywhere'
    'Read-ProductNameFromInstallAnywhere'
    'Read-ProductVersionFromInstallAnywhere'
    'Read-ProtocolsFromInstallAnywhere'
    'Read-PublisherFromInstallAnywhere'
    'Resolve-InstallAnywhereRuleExpression'
    'Test-InstallAnywhereInstaller'
  )
  Runtime           = 'Runtime.ps1'
}
