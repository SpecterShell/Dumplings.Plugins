# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.Squirrel'
  Version           = '0.1.0'
  Description       = 'Reads Squirrel.Windows and Velopack installer metadata.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.PE', 'Installer.Toolkit', 'Source.SquirrelReleases')
  Modules           = @('Libraries/Installers/Squirrel.psm1')
  Exports           = @(
    'Get-SquirrelInfo'
    'Read-ProductCodeFromSquirrel'
    'Read-ProductNameFromSquirrel'
    'Read-ProductVersionFromSquirrel'
    'Read-PublisherFromSquirrel'
    'Test-SquirrelInstaller'
    'Test-SquirrelSetupLauncher'
  )
  Runtime           = 'Runtime.ps1'
}
