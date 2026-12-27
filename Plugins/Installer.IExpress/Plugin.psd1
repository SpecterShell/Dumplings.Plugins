# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.IExpress'
  Version           = '0.1.0'
  Description       = 'Reads IExpress cabinet-based self-extractors.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/IExpress.psm1')
  Exports           = @(
    'ConvertFrom-IExpressResourceText'
    'Expand-IExpressInstaller'
    'Get-IExpressInfo'
    'Test-IExpress'
  )
  Runtime           = 'Runtime.ps1'
}
