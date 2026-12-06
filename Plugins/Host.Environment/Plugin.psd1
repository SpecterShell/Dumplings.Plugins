# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Host.Environment'
  Version           = '0.1.0'
  Description       = 'Load .env entries and configure UTF-8 console encoding for the Cordis host.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Host'
  Dependencies      = @()
  Modules           = @()
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
