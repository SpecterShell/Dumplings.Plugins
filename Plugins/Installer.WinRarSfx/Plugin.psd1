# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.WinRarSfx'
  Version           = '1.0.0'
  Description       = 'Reads WinRAR self-extracting archives.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/WinRarSfx.psm1')
  Exports           = @(
    'ConvertFrom-WinRarSfxConfiguration'
    'Expand-WinRarSfx'
    'Get-WinRarSfxInfo'
    'Test-WinRarSfx'
  )
  Runtime           = 'Runtime.ps1'
}
