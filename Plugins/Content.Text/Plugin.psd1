# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Content.Text'
  Version           = '0.1.0'
  Description       = 'Normalize text and read bounded text streams.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Data/Text.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
