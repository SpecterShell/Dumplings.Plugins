# SPDX-License-Identifier: Apache-2.0 AND MIT
@{
  Id                = 'Installer.Kachina'
  Version           = '1.0.0'
  Description       = 'Reads Kachina installer metadata and payloads.'
  License           = 'Apache-2.0 AND MIT'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/Kachina.psm1')
  Runtime           = 'Runtime.ps1'
}
