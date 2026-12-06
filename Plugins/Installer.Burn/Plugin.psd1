# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.Burn'
  Version           = '0.1.0'
  Description       = 'Reads WiX Burn bundle metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/Burn.psm1')
  Runtime           = 'Runtime.ps1'
}
