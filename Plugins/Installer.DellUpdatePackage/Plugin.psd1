# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.DellUpdatePackage'
  Version           = '0.1.0'
  Description       = 'Reads Dell Update Package metadata and nested payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.MSI', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/DellUpdatePackage.psm1')
  Exports           = @(
    'ConvertFrom-DellUpdatePackageConfiguration'
    'Expand-DellUpdatePackage'
    'Get-DellUpdatePackageInfo'
    'Test-DellUpdatePackage'
  )
  Runtime           = 'Runtime.ps1'
}
