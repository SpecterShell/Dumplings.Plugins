# SPDX-License-Identifier: GPL-2.0-or-later AND Apache-2.0 AND MIT
@{
  Id                = 'Installer.AdvancedInstaller'
  Version           = '0.1.0'
  Description       = 'Inspect and extract Advanced Installer packages and embedded MSI payloads.'
  License           = 'GPL-2.0-or-later AND Apache-2.0 AND MIT'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.MSI', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/AdvancedInstaller.psm1')
  Exports           = @(
    'Expand-AdvancedInstaller'
    'Get-AdvancedInstallerCommandLineLanguageId'
    'Get-AdvancedInstallerFormatInfo'
    'Get-AdvancedInstallerInfo'
    'Get-AdvancedInstallerMsiInfo'
    'Get-AdvancedInstallerMsiRange'
    'Get-AdvancedInstallerPartialMsiInfo'
    'Read-ProductCodeFromAdvancedInstaller'
    'Read-ProductVersionFromAdvancedInstaller'
    'Read-UpgradeCodeFromAdvancedInstaller'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
