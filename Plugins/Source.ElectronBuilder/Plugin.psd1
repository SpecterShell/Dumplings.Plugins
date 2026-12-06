# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.ElectronBuilder'
  Version           = '0.1.0'
  Description       = 'Reads electron-builder update feeds.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Content.ElectronBuilderFeed')
  Modules           = @()
  Runtime           = 'Runtime.ps1'
}
