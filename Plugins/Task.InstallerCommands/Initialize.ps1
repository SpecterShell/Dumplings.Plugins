# SPDX-License-Identifier: Apache-2.0

# Task scripts call these functions directly. All owning plugins are declared in
# Plugin.psd1 Dependencies and imported globally before this initializer runs;
# verify that each expected command and module identity is present without
# cross-plugin path traversal.
& {
  $ExpectedCommands = [ordered]@{
    'Resolve-BootstrapperCommand'         = @('Bootstrapper')
    'Read-ProductVersionFromAKInstaller'  = @('AKInstaller')
    'Read-ProductCodeFromBurn'            = @('Burn')
    'Read-UpgradeCodeFromBurn'            = @('Burn')
    'Expand-DotNetInstaller'              = @('DotNetInstaller')
    'Get-DotNetInstallerInfo'             = @('DotNetInstaller')
    'Read-ProductVersionFromInstallBuilder' = @('InstallBuilder')
    'Get-AppInstallerInfo'                = @('MSIX')
    'Get-MSIXInfo'                        = @('MSIX')
    'Get-MSIXManifest'                    = @('MSIX')
    'Get-MSIXSignatureHash'               = @('MSIX')
    'Read-ProductVersionFromMSIX'         = @('MSIX')
    'Expand-SevenZipSfx'                  = @('SevenZipSfx')
    'ConvertFrom-SquirrelReleases'        = @('Squirrel', 'Source.SquirrelReleases')
  }
  foreach ($Entry in $ExpectedCommands.GetEnumerator()) {
    $Resolved = Get-Command -Name $Entry.Key -CommandType Function -ErrorAction Stop | Select-Object -First 1
    if ($Resolved.ModuleName -notin $Entry.Value) {
      throw "Task.InstallerCommands expected '$($Entry.Key)' from module [$($Entry.Value -join ', ')], but resolved '$($Resolved.ModuleName)'."
    }
  }
}
