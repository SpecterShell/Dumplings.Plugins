# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Host.StatusReport'
  Version           = '0.1.0'
  Description       = 'Collect sanitized task status outcomes, export static dashboard reports, and merge rolling run history.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @('Task.Base')
  Modules           = @('Libraries/Reporting/StatusHistory.psm1', 'Libraries/Reporting/StatusReport.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
