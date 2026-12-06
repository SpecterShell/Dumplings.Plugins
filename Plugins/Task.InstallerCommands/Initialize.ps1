# SPDX-License-Identifier: Apache-2.0

# Task scripts call these functions directly. Import the original commands so their
# pipeline, parameter sets, help and module-qualified names survive in each worker.
& {
  $Modules = Split-Path -Parent $PSScriptRoot
  $Commands = [ordered]@{
    'Toolkit/Bootstrapper' = @('Resolve-BootstrapperCommand')
    AKInstaller            = @('Read-ProductVersionFromAKInstaller')
    Burn                   = @('Read-ProductCodeFromBurn', 'Read-UpgradeCodeFromBurn')
    DotNetInstaller        = @('Expand-DotNetInstaller', 'Get-DotNetInstallerInfo')
    InstallBuilder         = @('Read-ProductVersionFromInstallBuilder')
    MSIX                   = @('Get-AppInstallerInfo', 'Get-MSIXInfo', 'Get-MSIXManifest', 'Get-MSIXSignatureHash', 'Read-ProductVersionFromMSIX')
    SevenZipSfx            = @('Expand-SevenZipSfx')
    Squirrel               = @('ConvertFrom-SquirrelReleases')
  }
  foreach ($Entry in $Commands.GetEnumerator()) {
    $Family, $Library = $Entry.Key.Split('/')
    if (!$Library) { $Library = $Family }
    Import-Module (Join-Path $Modules "Installer.$Family/Libraries/Installers/$Library.psm1") -Function $Entry.Value -Global -DisableNameChecking -ErrorAction Stop
  }
}
