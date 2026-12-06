# SPDX-License-Identifier: Apache-2.0 AND MIT
@{
  Id                = 'WinGet.Download'
  Version           = '0.1.0'
  Description       = 'Download or probe installers with WinGet-compatible clients.'
  License           = 'Apache-2.0 AND MIT'
  PowerShellVersion = '7.4'
  Dependencies      = @('Installer.Toolkit', 'Network.Web')
  Modules           = @('Libraries/WinGet/WinGetDownload.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
