# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Messaging.Matrix'
  Version           = '0.1.0'
  Description       = 'Send Matrix messages and handle transport retries.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @('Content.Html', 'Messaging.Core', 'Network.Http', 'Network.Web')
  Modules           = @('Libraries/Messaging/Matrix.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
