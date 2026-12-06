# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Host.Telemetry'
  Version           = '0.1.0'
  Description       = 'Collect sanitized host performance telemetry and export performance.json on host stop.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Host'
  Dependencies      = @()
  Modules           = @()
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
