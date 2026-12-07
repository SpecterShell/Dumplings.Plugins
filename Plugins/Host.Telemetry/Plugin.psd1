# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Host.Telemetry'
  Version           = '0.2.0'
  Description       = 'Collect unified sanitized host performance, memory, CPU, GC, and thread-pool telemetry with crash-resilient heartbeats and performance.json export.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Host'
  Dependencies      = @()
  Modules           = @()
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
