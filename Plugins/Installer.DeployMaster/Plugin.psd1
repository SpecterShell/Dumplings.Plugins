# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.DeployMaster'
  Version           = '1.0.0'
  Description       = 'Reads DeployMaster setup files.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/DeployMaster.psm1')
  Exports           = @(
    'Expand-DeployMasterInstaller'
    'Get-DeployMasterInfo'
    'Read-FileExtensionsFromDeployMaster'
    'Read-ProductCodeFromDeployMaster'
    'Read-ProductNameFromDeployMaster'
    'Read-ProductVersionFromDeployMaster'
    'Read-ProtocolsFromDeployMaster'
    'Read-PublisherFromDeployMaster'
    'Read-ScopeFromDeployMaster'
    'Test-DeployMaster'
  )
  Runtime           = 'Runtime.ps1'
}
