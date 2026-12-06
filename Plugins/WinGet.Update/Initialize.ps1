# SPDX-License-Identifier: Apache-2.0

& {
  $Modules = Split-Path -Parent $PSScriptRoot
  $UpdaterPath = Join-Path $PSScriptRoot 'Libraries/WinGet/WinGetManifestUpdate.psm1'
  $Updater = Get-Module -Name WinGetManifestUpdate | Where-Object Path -EQ $UpdaterPath
  & $Updater {
    param($Modules)
    foreach ($Id in 'Burn', 'DotNetInstaller', 'InstallShield', 'MSIX') {
      $Parser = Import-Module (Join-Path $Modules "Installer.$Id/Libraries/Installers/$Id.psm1") -Scope Local -PassThru -DisableNameChecking -ErrorAction Stop
      foreach ($Command in $Parser.ExportedFunctions.Values) {
        Set-Item -Path "Function:script:$($Command.Name)" -Value $Command.ScriptBlock
      }
    }
  } $Modules
}
