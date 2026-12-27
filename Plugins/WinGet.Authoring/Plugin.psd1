# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Authoring'
  Version           = '0.1.0'
  Description       = 'Create and edit WinGet manifest models and document sets.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @(
    'WinGet.Analysis', 'WinGet.Download', 'WinGet.Manifest'
    'WinGet.Repository'
  )
  Modules           = @('Libraries/WinGet/WinGetManifestAuthoring.psm1')
  Exports           = @(
    'Add-WinGetManifestInstaller'
    'Add-WinGetManifestLocale'
    'ConvertTo-WinGetAuthoringDictionary'
    'Get-WinGetInstallerManifestSuggestion'
    'New-WinGetManifest'
    'Remove-WinGetManifestInstaller'
    'Remove-WinGetManifestLocale'
    'Remove-WinGetManifestValue'
    'Save-WinGetManifest'
    'Set-WinGetManifestInstaller'
    'Set-WinGetManifestLocale'
    'Set-WinGetManifestValue'
  )
}
