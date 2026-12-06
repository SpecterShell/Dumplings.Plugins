# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.InstallAware'
  Version           = '1.0.0'
  Description       = 'Reads InstallAware setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/InstallAware.psm1')
  Runtime           = 'Runtime.ps1'
}
