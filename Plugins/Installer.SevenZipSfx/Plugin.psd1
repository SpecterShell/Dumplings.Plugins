# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.SevenZipSfx'
  Version           = '1.0.0'
  Description       = 'Reads 7-Zip self-extracting archives.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/SevenZipSfx.psm1')
  Runtime           = 'Runtime.ps1'
}
