# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.TigerSetup'
  Version           = '0.1.0'
  Description       = 'Reads Tiger Setup installer metadata.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/TigerSetup.psm1')
  Runtime           = 'Runtime.ps1'
}
