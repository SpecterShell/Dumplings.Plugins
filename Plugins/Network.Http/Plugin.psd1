# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Network.Http'
  Version           = '0.1.0'
  Description       = 'Shared cross-worker HTTP rate limiting, cooldowns, and bounded retry utilities.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @()
  Modules           = @('Libraries/Networking/Http.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
