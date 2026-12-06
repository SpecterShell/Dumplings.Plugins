# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.PaquetBuilder'
  Version           = '1.0.0'
  Description       = 'Reads Paquet Builder setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.MSI', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/PaquetBuilder.psm1')
  Runtime           = 'Runtime.ps1'
}
