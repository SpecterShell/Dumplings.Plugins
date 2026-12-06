# SPDX-License-Identifier: MIT AND Apache-2.0 AND Unicode-3.0
@{
  Id                = 'Installer.MSI'
  Version           = '1.0.0'
  Description       = 'Native and portable Windows Installer database services.'
  License           = 'MIT AND Apache-2.0 AND Unicode-3.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.ChromiumSetup', 'Installer.InstallShield', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/MSI.psm1', 'Libraries/Installers/MSIPartial.psm1', 'Libraries/Installers/MSIManaged.psm1', 'Libraries/Installers/MSIExtraction.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
