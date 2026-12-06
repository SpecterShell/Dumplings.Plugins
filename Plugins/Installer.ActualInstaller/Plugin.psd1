# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.ActualInstaller'
  Version           = '0.1.0'
  Description       = 'Reads Actual Installer setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/ActualInstaller.psm1')
  Runtime           = 'Runtime.ps1'
}
