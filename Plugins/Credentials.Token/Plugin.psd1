# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Credentials.Token'
  Version           = '0.1.0'
  Description       = 'Token credentials from an explicit environment or local YAML source.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @()
  Modules           = @('Credentials.Token.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
