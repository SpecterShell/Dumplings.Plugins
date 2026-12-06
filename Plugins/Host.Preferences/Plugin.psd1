# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Host.Preferences'
  Version           = '0.1.0'
  Description       = 'Load Preference.yaml, CLI overrides, and DefaultParameterValues for the Cordis host.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Host'
  Dependencies      = @()
  Modules           = @()
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
