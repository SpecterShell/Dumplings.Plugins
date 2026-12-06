# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Runner.TaskLoop'
  Version           = '0.1.0'
  Description       = 'Run scheduled Dumplings tasks through the Cordis host entrypoint.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Host'
  Dependencies      = @()
  Modules           = @('Libraries/Runner/TaskLoopPlugin.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
