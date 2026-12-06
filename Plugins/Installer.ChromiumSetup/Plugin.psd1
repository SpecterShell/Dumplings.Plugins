# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.ChromiumSetup'
  Version           = '0.1.0'
  Description       = 'Reads Chromium setup, mini-installer and updater metadata.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/ChromiumUpdater.psm1', 'Libraries/Installers/ChromiumMiniInstaller.psm1', 'Libraries/Installers/ChromiumSetup.psm1')
  Runtime           = 'Runtime.ps1'
}
