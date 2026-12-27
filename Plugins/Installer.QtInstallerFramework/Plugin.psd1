# SPDX-License-Identifier: GPL-3.0-or-later
@{
  Id                = 'Installer.QtInstallerFramework'
  Version           = '0.1.0'
  Description       = 'Inspect and extract Qt Installer Framework packages.'
  License           = 'GPL-3.0-or-later'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/QtInstallerFramework.psm1')
  Exports           = @(
    'Expand-QtInstallerFramework'
    'Get-QtInstallerFrameworkBinaryLayout'
    'Get-QtInstallerFrameworkFormatInfo'
    'Get-QtInstallerFrameworkInfo'
    'Get-QtInstallerFrameworkProbe'
    'Read-ProductCodeFromQtInstallerFramework'
    'Read-ProductNameFromQtInstallerFramework'
    'Read-ProductVersionFromQtInstallerFramework'
    'Read-PublisherFromQtInstallerFramework'
    'Read-ScopeFromQtInstallerFramework'
    'Read-SupportedScopesFromQtInstallerFramework'
    'Read-UpgradeBehaviorFromQtInstallerFramework'
    'Test-QtInstallerFrameworkCLI'
    'Test-QtInstallerFrameworkDualScope'
    'Test-QtInstallerFrameworkRequiresInstallLocation'
    'Test-QtInstallerFrameworkSilentInstallation'
    'Test-QtInstallerFrameworkSupportsExistingInstallationOverride'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
