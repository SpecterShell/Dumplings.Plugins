# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.AstrumInstallWizard'
  Version           = '0.1.0'
  Description       = 'Reads Astrum InstallWizard setup files.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/AstrumInstallWizard.psm1')
  Exports           = @(
    'Expand-AstrumInstallWizard'
    'Get-AstrumInstallWizardInfo'
    'Read-FileExtensionsFromAstrumInstallWizard'
    'Read-ProductCodeFromAstrumInstallWizard'
    'Read-ProductNameFromAstrumInstallWizard'
    'Read-ProductVersionFromAstrumInstallWizard'
    'Read-ProtocolsFromAstrumInstallWizard'
    'Read-PublisherFromAstrumInstallWizard'
    'Read-ScopeFromAstrumInstallWizard'
    'Test-AstrumInstallWizard'
  )
  Runtime           = 'Runtime.ps1'
}
