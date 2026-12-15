# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.ElectronBuilder'
  Version           = '0.1.0'
  Description       = 'Reads electron-builder update feeds.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Source.Core', 'Content.ElectronBuilderFeed', 'Network.Http')
  Modules           = @()
  Runtime           = 'Runtime.ps1'
}
