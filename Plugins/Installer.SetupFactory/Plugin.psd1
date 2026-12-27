# SPDX-License-Identifier: GPL-3.0-or-later
@{
  Id                = 'Installer.SetupFactory'
  Version           = '0.1.0'
  Description       = 'Inspect and extract Setup Factory 3.1-10 installers.'
  License           = 'GPL-3.0-or-later'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/SetupFactory.psm1')
  Exports           = @(
    'Expand-SetupFactoryInstaller'
    'Get-SetupFactoryInfo'
    'Get-SetupFactoryProbe'
    'Read-FileExtensionsFromSetupFactory'
    'Read-ProductCodeFromSetupFactory'
    'Read-ProductNameFromSetupFactory'
    'Read-ProductVersionFromSetupFactory'
    'Read-ProtocolsFromSetupFactory'
    'Read-PublisherFromSetupFactory'
    'Read-ScopeFromSetupFactory'
    'Test-SetupFactory'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
