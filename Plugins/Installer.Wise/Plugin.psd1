# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.Wise'
  Version           = '0.1.0'
  Description       = 'Reads Wise setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.MSI', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/Wise.psm1')
  Runtime           = 'Runtime.ps1'
}
