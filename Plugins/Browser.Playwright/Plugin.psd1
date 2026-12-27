# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Browser.Playwright'
  Version           = '0.1.0'
  Description       = 'Scoped Playwright browser sessions and task lease cleanup.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Browser.Common')
  Modules           = @('Libraries/Browser/Playwright.psm1')
  Exports           = @(
    'Complete-DumplingsPlaywrightLease'
    'Exit-PlaywrightLease'
    'Get-PlaywrightPage'
    'Get-PlaywrightSession'
    'Import-PlaywrightRuntime'
    'Install-PlaywrightBrowser'
    'Invoke-PlaywrightCloudflareChallenge'
    'Invoke-PlaywrightFetch'
    'Invoke-PlaywrightJavaScript'
    'Open-PlaywrightPage'
    'Read-PlaywrightLocator'
    'Read-PlaywrightPageContent'
    'Stop-Playwright'
    'Use-PlaywrightPage'
    'Wait-PlaywrightTask'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
