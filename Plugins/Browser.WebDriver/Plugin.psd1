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
  Exports           = @(
    'Complete-DumplingsWebDriverLease'
    'Exit-WebDriverLease'
    'Get-EdgeDriver'
    'Get-FirefoxDriver'
    'New-EdgeDriver'
    'New-FirefoxDriver'
    'Stop-EdgeDriver'
    'Stop-FirefoxDriver'
    'Use-EdgeDriver'
    'Use-FirefoxDriver'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
