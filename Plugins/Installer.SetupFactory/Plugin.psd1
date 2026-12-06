# SPDX-License-Identifier: GPL-3.0-or-later
@{
  Id                = 'Installer.SetupFactory'
  Version           = '0.1.0'
  Description       = 'Inspect and extract Setup Factory 3.1-10 installers.'
  License           = 'GPL-3.0-or-later'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/SetupFactory.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
