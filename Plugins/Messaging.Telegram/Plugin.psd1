# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Messaging.Telegram'
  Version           = '0.1.0'
  Description       = 'Send Telegram messages and handle transport retries.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Messaging.Core', 'Network.Http', 'Network.Web')
  Modules           = @('Libraries/Messaging/Telegram.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
