# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Data.Object'
  Version           = '0.1.0'
  Description       = 'Convert XML and INI data and read dictionary entries.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Content.Text')
  Modules           = @('Libraries/Data/Object.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
