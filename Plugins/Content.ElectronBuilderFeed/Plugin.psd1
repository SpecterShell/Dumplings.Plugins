# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Content.ElectronBuilderFeed'
  Version           = '0.1.0'
  Description       = 'Parse electron-builder YAML update feeds.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @()
  Modules           = @('Libraries/Data/ElectronBuilderFeed.psm1')
}
