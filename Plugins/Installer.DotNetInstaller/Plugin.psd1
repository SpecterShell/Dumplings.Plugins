# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.DotNetInstaller'
  Version           = '0.1.0'
  Description       = 'Reads dotNetInstaller bootstrapper metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.MSI', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/DotNetInstaller.psm1')
  Exports           = @(
    'ConvertFrom-DotNetInstallerConfiguration'
    'Expand-DotNetInstaller'
    'Get-DotNetInstallerInfo'
    'Get-DotNetInstallerNestedMsiSelection'
    'Test-DotNetInstaller'
  )
  Runtime           = 'Runtime.ps1'
}
