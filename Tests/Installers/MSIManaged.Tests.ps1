#Requires -Version 7.4
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

Describe 'Managed MSI installer inspection' -Tag RealFixture {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $Root = $Script:DumplingsPluginRoot
    foreach ($TkMod in 'Runtime', 'Binary', 'FileSystem', 'InstallerDiagnostics', 'InstallerEvidence') {
      Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/$TkMod.psm1" -ErrorAction Stop
    }
    Import-Module "$Root/Plugins/Installer.InstallShield/Libraries/Installers/InstallShieldMsi.psm1" -ErrorAction Stop
    Import-Module "$Root/Plugins/Installer.ChromiumSetup/Libraries/Installers/ChromiumUpdater.psm1" -ErrorAction Stop
    Import-Module "$Root/Plugins/Installer.MSI/Libraries/Installers/MSIManaged.psm1" -ErrorAction Stop
    $PowerShell = (Get-Process -Id $PID).Path
    function Read-ChildMsiInspection ([string]$Mode, [string]$Source) {
      $script = {
        param($Root, $Mode, $Source)
        $ErrorActionPreference = 'Stop'
        if ($Mode -ceq 'Native') {
          $null = . "$Root/Tests/Support/Import-TestPluginSelection.ps1" -Plugin Installer.MSI
          $result = Get-MsiInstallerInfo -Path $Source
        } else {
          foreach ($TkMod in 'Runtime', 'Binary', 'FileSystem', 'InstallerDiagnostics', 'InstallerEvidence') {
            Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/$TkMod.psm1" -ErrorAction Stop
          }
          Import-Module "$Root/Plugins/Installer.InstallShield/Libraries/Installers/InstallShieldMsi.psm1" -ErrorAction Stop
          Import-Module "$Root/Plugins/Installer.ChromiumSetup/Libraries/Installers/ChromiumUpdater.psm1" -ErrorAction Stop
          foreach ($TkMod in 'Runtime', 'Binary', 'FileSystem', 'InstallerDiagnostics', 'InstallerEvidence') {
            Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/$TkMod.psm1" -ErrorAction Stop
          }
          Import-Module "$Root/Plugins/Installer.InstallShield/Libraries/Installers/InstallShieldMsi.psm1" -ErrorAction Stop
          Import-Module "$Root/Plugins/Installer.ChromiumSetup/Libraries/Installers/ChromiumUpdater.psm1" -ErrorAction Stop
          Import-Module "$Root/Plugins/Installer.MSI/Libraries/Installers/MSIManaged.psm1" -ErrorAction Stop
          $result = Get-MsiManagedInstallerInfo -Path $Source
          if ('Microsoft.Deployment.WindowsInstaller.Database' -as [type]) { throw 'Managed inspection loaded DTF.' }
          if (Get-Module PackageModule) { throw 'Managed inspection loaded the aggregate bootstrap.' }
        }
        if (!$result) { throw 'No installer metadata was returned.' }
        ConvertTo-Json -InputObject $result -Depth 90 -Compress
      }
      $output = & $PowerShell -NoProfile -NonInteractive -Command $script -args $Root, $Mode, $Source
      if ($LASTEXITCODE) { throw "Child $Mode inspection failed: $output" }
      $output -join "`n"
    }
  }

  It 'matches the full native metadata in a cold process for <Name>' -Skip:(-not $IsWindows) -ForEach @(
    @{ Name = 'ScreenToGif-2.43.2-x64.msi'; Hash = '37AA0A58DAEAFBB068ED5039D93892399A25568610B63B7D1E6C3F007D10B8CC' }
    @{ Name = 'BoxDrive-2.51.234.msi'; Hash = 'B45ED2DC6CD1ECFA901A93FBC9CB8B14D0AE77E486A3D40EF13D744BB2F2B840' }
    @{ Name = 'Cisco.NetworkRecordingPlayer.x86.msi'; Hash = 'BBA842EA1B003EA134F5F113C9C74DBF729AA0CC0EC3617E9673380DA92B5175' }
    @{ Name = 'GoogleChromeStandaloneEnterprise-current-x64.msi'; Hash = '8AA9863B32E9BA413ACB1ACA9B50AF11660B368C10802A54588DD00F7A6BC307' }
    @{ Name = 'Housatonic.ProjectViewer365.x64.msi'; Hash = 'B41DDFE07DD0424813B819F184D0880C4AFDA1788F16F5EB962FF36C24B25EDE' }
    @{ Name = 'prisma-arm64.msi'; Hash = 'F544ECCC2682B5623A623227865895E091F30294E37DDF897EFCE5B273AD352A' }
  ) {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath $Name)
    if (!(Test-Path -LiteralPath $Path)) { Set-ItResult -Skipped -Because "Offline fixture unavailable: $Name"; return }
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $Hash
    $native = Read-ChildMsiInspection Native $Path
    $managed = Read-ChildMsiInspection Managed $Path
    $managed | Should -BeExactly $native
  }

  It 'preserves a caller-owned stream and omits path identity' {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'ScreenToGif-2.43.2-x64.msi')
    if (!(Test-Path -LiteralPath $Path)) { Set-ItResult -Skipped -Because 'Offline fixture unavailable.'; return }
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Stream.Position = 29
      $result = Get-MsiManagedInstallerInfo -Stream $Stream
      $result.Path | Should -BeNullOrEmpty
      $result.DisplayName | Should -BeExactly 'ScreenToGif'
      $Stream.Position | Should -Be 29
      $Stream.CanRead | Should -BeTrue
      { Get-MsiManagedInstallerInfo -Stream $Stream -MaximumReadBytes 512 } | Should -Throw '*LimitExceeded*'
      $Stream.Position | Should -Be 29
    } finally { $Stream.Dispose() }
  }

  It 'rejects a non-MSI stream instead of returning empty metadata' {
    $Stream = [IO.MemoryStream]::new([byte[]]::new(512))
    try { { Get-MsiManagedInstallerInfo -Stream $Stream } | Should -Throw '*Managed MSI inspection is incomplete*' }
    finally { $Stream.Dispose() }
  }
}
