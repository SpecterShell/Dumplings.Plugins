# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Browser.WebDriver'
  Version           = '0.1.0'
  Description       = 'Scoped Selenium WebDriver sessions and task lease cleanup.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Browser.Common', 'Installer.Toolkit')
  Modules           = @('Libraries/Browser/WebDriver.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
