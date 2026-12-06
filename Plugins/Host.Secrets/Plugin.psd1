# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Host.Secrets'
  Version           = '0.1.0'
  Description       = 'Load DUMPLINGS_SECRET and Secret.yaml into the Cordis host context.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Host'
  Dependencies      = @()
  Modules           = @()
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
