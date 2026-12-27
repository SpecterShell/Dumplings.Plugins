# SPDX-License-Identifier: GPL-3.0-or-later AND Apache-2.0
@{
  Id                = 'Installer.NSIS'
  Version           = '0.1.0'
  Description       = 'Inspect, simulate, and extract NSIS and NSISBI installers.'
  License           = 'GPL-3.0-or-later AND Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/NSIS.psm1', 'Libraries/Installers/NSISHelpers.psm1')
  Exports           = @(
    'Expand-NSISInstaller'
    'Get-ElectronBuilderNSISInfo'
    'Get-NSISFormatInfo'
    'Get-NSISInfo'
    'Get-NSISInstallerSwitchInfo'
    'Get-NSISProbe'
    'Read-AdditionalInstallerSwitchesFromNSIS'
    'Read-FileExtensionsFromNSIS'
    'Read-ProductCodeFromNSIS'
    'Read-ProductNameFromNSIS'
    'Read-ProductVersionFromNSIS'
    'Read-ProtocolsFromNSIS'
    'Read-PublisherFromNSIS'
    'Test-ElectronBuilder'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
