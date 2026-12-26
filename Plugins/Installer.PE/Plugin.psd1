# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.PE'
  Version           = '0.1.0'
  Description       = 'Portable executable dependency and runtime analysis.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Infrastructure/PEDependency.psm1')
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
  Runtime           = 'Runtime.ps1'
}
