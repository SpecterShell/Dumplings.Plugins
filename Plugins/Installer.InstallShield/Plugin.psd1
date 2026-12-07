# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.InstallShield'
  Version           = '0.1.0'
  Description       = 'Reads InstallShield setup, suite and InstallScript media.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.MSI', 'Installer.MSIX', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/InstallShieldInstallScript.psm1', 'Libraries/Installers/InstallShieldMsi.psm1', 'Libraries/Installers/InstallShieldContainer.psm1', 'Libraries/Installers/InstallShieldAdvancedUI.psm1', 'Libraries/Installers/InstallShield.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
