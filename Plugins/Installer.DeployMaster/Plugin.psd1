# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.DeployMaster'
  Version           = '1.0.0'
  Description       = 'Reads DeployMaster setup files.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/DeployMaster.psm1')
  Runtime           = 'Runtime.ps1'
}
