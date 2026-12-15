# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Messaging.Core'
  Version           = '0.1.0'
  Description       = 'Manage message queues and message formatting.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @('Content.Text', 'Network.Http')
  Modules           = @('Libraries/Messaging/Messaging.psm1', 'Libraries/Messaging/MessageQueue.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
