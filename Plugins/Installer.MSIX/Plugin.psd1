# SPDX-License-Identifier: Apache-2.0 AND MIT
@{
  Id                = 'Installer.MSIX'
  Version           = '0.1.0'
  Description       = 'Reads MSIX and AppX package and bundle metadata.'
  License           = 'Apache-2.0 AND MIT'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit', 'Network.Web')
  Modules           = @('Libraries/Installers/MSIX.psm1')
  Runtime           = 'Runtime.ps1'
}
