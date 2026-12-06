# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Repository.ReadChain'
  Version           = '0.1.0'
  Description       = 'Read from an ordered list of manifest repositories.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Data.Versioning')
  Modules           = @('WinGet.Repository.ReadChain.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
