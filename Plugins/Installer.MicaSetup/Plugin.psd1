# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.MicaSetup'
  Version           = '1.0.0'
  Description       = 'Reads MicaSetup self-extracting installers.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/MicaSetup.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
