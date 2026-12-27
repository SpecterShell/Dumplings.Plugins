# SPDX-License-Identifier: Apache-2.0

BeforeDiscovery {
  . (Join-Path $PSScriptRoot '../Support/TestFixture.ps1')
  $Source = Resolve-DumplingsTestModulePath 'Plugins'
  $Excluded = 'Installer.MSI', 'Installer.Toolkit', 'Installer.PE', 'Installer.Licenses'
  $Owners = @(Get-ChildItem -LiteralPath $Source -Directory -Filter 'Installer.*' |
      Where-Object { $_.Name -notin $Excluded } | ForEach-Object { @{ Owner = $_.Name } })
  $Native = @($Owners | Where-Object { Test-Path -LiteralPath (Join-Path $Source "$($_.Owner)/$($_.Owner).psd1") })

  $Fixtures = @(
    @{ Owner = 'Installer.AdvancedInstaller'; Relative = 'AdvancedInstaller/CodeSector.TeraCopy/3.9/teracopy3.9.exe' }
    @{ Owner = 'Installer.Burn'; Relative = 'Burn/Python.Python.3.13/3.13.9/python-3.13.9-amd64.exe' }
    @{ Owner = 'Installer.CreateInstall'; Relative = 'CreateInstall/CrossPlusA.Balabolka/Current/CrossPlusA.Balabolka.setup.exe' }
    @{ Owner = 'Installer.Inno'; Relative = 'Inno/Alibaba.Qoder/1.14.1/QoderUserSetup-1.14.1-x64.exe' }
    @{ Owner = 'Installer.InstallBuilder'; Relative = 'InstallBuilder/JXplorer.JXplorer/3.3.1.2/jxplorer-3.3.1.2-windows-installer.exe' }
    @{ Owner = 'Installer.InstallShield'; Relative = 'InstallShield/AFAS.ProfitCommunicationCenter.7/7.00/AFAS.ProfitCommunicationCenter.7.exe' }
    @{ Owner = 'Installer.Kachina'; Relative = 'Kachina/AkashaNavigator.AkashaNavigator/1.4.0/AkashaNavigator.Install.1.4.0.exe' }
    @{ Owner = 'Installer.MicaSetup'; Relative = 'MicaSetup/MicaSetup.MicaSetup/1.1.0/MicaSetup-v1.1.0.exe' }
    @{ Owner = 'Installer.MSIX'; Relative = 'MSIX/Microsoft.VCLibs.Desktop.14/14.0.33321.0/Microsoft.VCLibs.x86.14.00.Desktop.appx' }
    @{ Owner = 'Installer.NSIS'; Relative = 'NSIS/3d-io.Exr-IO/2.06.00/Exr-IO_2.06.00.exe' }
    @{ Owner = 'Installer.PaquetBuilder'; Relative = 'PaquetBuilder/GDGSoftware.PaquetBuilder/20000914091301/pbinst.exe' }
    @{ Owner = 'Installer.QtInstallerFramework'; Relative = 'QtInstallerFramework/Qt.QtLinguist/5.12.2/qtlinguistinstaller-5.12.2.exe' }
    @{ Owner = 'Installer.SetupFactory'; Relative = 'SetupFactory/BicomSystems.OutCALL/2.0/OutCALL-2.0.exe' }
    @{ Owner = 'Installer.Squirrel'; Relative = 'Squirrel/Amazon.Chime/5.23.32138/Chime-5.23.32138.exe' }
    @{ Owner = 'Installer.TigerSetup'; Relative = 'TigerSetup/IT-Tiger.TigerSetup/0.12.0/TigerSetup-0.12.0-Setup.exe' }
    @{ Owner = 'Installer.Wise'; Relative = 'Wise/TexasInstruments.TIConnect/4.0.0.218/TI-Connect-4.0.0.218.exe' }
    @{ Owner = 'Installer.ZeroInstall'; Relative = 'ZeroInstall/ZeroInstall.ZeroInstall/2.16.0/zero-install.exe' }
  ) | ForEach-Object {
    $_.Path = Resolve-DumplingsTestFixturePath "Installers/$($_.Relative)"
    $_
  }
}

Describe 'Installer family sibling layout' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestFixture.ps1')
    $Source = Resolve-DumplingsTestModulePath 'Plugins'
    $Negative = Join-Path $TestDrive 'unrelated.exe'
    [IO.File]::WriteAllBytes($Negative, [byte[]]::new(4096))

    function Copy-FamilyOwner {
      param ([string]$Id, [string]$Stage)

      $Target = Join-Path $Stage $Id
      if (Test-Path -LiteralPath $Target) { return }
      $Directory = Join-Path $Source $Id
      $Descriptor = Import-PowerShellDataFile -LiteralPath (Join-Path $Directory 'Plugin.psd1')
      Copy-Item -LiteralPath $Directory -Destination $Target -Recurse
      foreach ($Dependency in $Descriptor.Dependencies) { Copy-FamilyOwner $Dependency $Stage }
    }

    function Invoke-StagedFamilyTest {
      param ([string]$Owner, [string]$InputPath, [string]$Operation)

      $Stage = Join-Path $TestDrive "$Owner/Plugins"
      $null = New-Item -ItemType Directory -Path $Stage -Force
      Copy-FamilyOwner $Owner $Stage
      # The child owns the managed DLLs so Windows releases them before TestDrive cleanup.
      $Inspect = {
        $ErrorActionPreference = 'Stop'
        $Stage, $Owner, $InputPath, $Operation = $args
        $Toolkit = Join-Path $Stage 'Installer.Toolkit/Libraries/Infrastructure'
        Import-Module (Join-Path $Toolkit 'FileSystem.psm1')
        Import-Module (Join-Path $Toolkit 'InstallerFamilyRegistry.psm1')
        $Manifest = Join-Path $Stage "$Owner/$Owner.psd1"
        $Services = if ($Owner -eq 'Installer.AdvancedInstaller') {
          @{ 'installer.msi' = { throw 'The test does not call the MSI service.' } }
        } else { @{} }
        $Definition = @(& (Join-Path $Stage "$Owner/Runtime.ps1"))
        if ($Definition.Count -ne 1 -or (($Definition[0].Keys | Sort-Object) -join ',') -cne 'Apply,Provides,Requires' -or
          $Definition[0].Provides.Count -ne 1 -or $Definition[0].Provides[0] -cne 'installer.family') {
          throw "Invalid runtime definition for $Owner."
        }
        $Family = Import-InstallerFamilyPlugin -Path $Manifest -Service $Services
        $Registry = New-InstallerFamilyRegistry -Plugin $Family
        $Options = if ($Owner -eq 'Installer.InstallShield' -and $Operation -eq 'Inspect') {
          @{ DestinationPath = Join-Path (Split-Path -Parent $Stage) 'Extracted' }
        } else { @{} }
        $Result = Invoke-InstallerFamilyOperation -Registry $Registry -Path $InputPath -Operation $Operation -Options $Options
        [ordered]@{ Applicability = $Result.Applicability; DiagnosticKind = $Result.DiagnosticKind; DiagnosticMessage = $Result.DiagnosticMessage; HasResult = $null -ne $Result.Result } |
          ConvertTo-Json -Compress
      }
      $Output = @(& (Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')) -NoProfile -NonInteractive -CommandWithArgs $Inspect.ToString() $Stage $Owner $InputPath $Operation)
      if ($LASTEXITCODE) { throw "Staged $Owner $Operation failed (exit $LASTEXITCODE)." }
      $Output[-1] | ConvertFrom-Json
    }
  }

  It '<Owner> declares real modules without globally importing its native factory' -ForEach $Owners {
    $Directory = Join-Path $Source $Owner
    $Descriptor = Import-PowerShellDataFile -LiteralPath (Join-Path $Directory 'Plugin.psd1')
    $Descriptor.Id | Should -BeExactly $Owner
    foreach ($Key in 'Id', 'Version', 'Description', 'License', 'PowerShellVersion', 'Dependencies', 'Modules') {
      $Descriptor.ContainsKey($Key) | Should -BeTrue -Because "$Owner requires $Key"
    }
    foreach ($Key in $Descriptor.Keys) {
      $Key | Should -BeIn @('Id', 'Version', 'Description', 'License', 'PowerShellVersion', 'Dependencies', 'Modules', 'Initialize', 'Runtime', 'Defaults', 'ConfigSchema', 'Activation')
    }
    foreach ($Module in $Descriptor.Modules) {
      (Join-Path $Directory $Module) | Should -Exist
      $Module | Should -Not -Be "$Owner.psd1"
      $Module | Should -Not -Be "$Owner.psm1"
    }
  }

  It '<Owner> imports and rejects unrelated bytes from copied sibling owners' -ForEach $Native {
    (Invoke-StagedFamilyTest -Owner $Owner -InputPath $Negative -Operation Detect).Applicability | Should -BeExactly 'mismatch'
  }

  It '<Owner> statically inspects <Relative> without an export map' -ForEach $Fixtures {
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
      Set-ItResult -Skipped -Because "the durable fixture is absent: $Relative"
      return
    }
    $Result = Invoke-StagedFamilyTest -Owner $Owner -InputPath $Path -Operation Inspect
    $Result.Applicability | Should -BeExactly 'match'
    $Result.DiagnosticKind | Should -BeNullOrEmpty -Because $Result.DiagnosticMessage
    $Result.HasResult | Should -BeTrue
  }
}
