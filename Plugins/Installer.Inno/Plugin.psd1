# SPDX-License-Identifier: GPL-3.0-or-later
@{
  Id                = 'Installer.Inno'
  Version           = '0.1.0'
  Description       = 'Inspect and extract Inno Setup installers.'
  License           = 'GPL-3.0-or-later'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/Inno.psm1', 'Libraries/Installers/InnoHelpers.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
