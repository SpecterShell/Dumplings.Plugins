# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Host.MemoryProfiler'
  Version           = '0.1.0'
  Description       = 'Sample sanitized process working set, private memory, and managed GC telemetry during host runs and export memory-profile.json on stop.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Host'
  Dependencies      = @()
  Modules           = @()
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
