# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.InstallForge'
  Version           = '1.0.0'
  Description       = 'Reads InstallForge setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/InstallForge.psm1')
  Runtime           = 'Runtime.ps1'
}
