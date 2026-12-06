# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.InstallAnywhere'
  Version           = '0.1.0'
  Description       = 'Reads InstallAnywhere setup files.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/InstallAnywhere.psm1')
  Runtime           = 'Runtime.ps1'
}
