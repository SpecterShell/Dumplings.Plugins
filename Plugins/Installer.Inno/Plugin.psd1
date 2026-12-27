# SPDX-License-Identifier: GPL-3.0-or-later
@{
  Id                = 'Installer.Inno'
  Version           = '0.1.0'
  Description       = 'Inspect and extract Inno Setup installers.'
  License           = 'GPL-3.0-or-later'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/Inno.psm1', 'Libraries/Installers/InnoHelpers.psm1')
  Exports           = @(
    'Expand-InnoInstaller'
    'Get-InnoFormatInfo'
    'Get-InnoInfo'
    'Get-InnoPascalScriptInfo'
    'Get-InnoProbe'
    'Read-ProductCodeFromInno'
    'Read-ProductNameFromInno'
    'Read-ProductVersionFromInno'
    'Read-PublisherFromInno'
    'Read-SupportedScopesFromInno'
    'Read-UnsupportedArchitecturesFromInno'
    'Test-InnoAppsAndFeaturesEntry'
    'Test-InnoDualScope'
    'Test-InnoUnsupportedArchitecture'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
