# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Provider.Tauri'
  Version           = '1.0.0'
  Description       = 'Inspect Tauri application executables and embedded web assets.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/Tauri.psm1')
  Exports           = @(
    'Expand-TauriExecutable'
    'Get-TauriExecutableInfo'
    'Test-TauriExecutable'
  )
}
