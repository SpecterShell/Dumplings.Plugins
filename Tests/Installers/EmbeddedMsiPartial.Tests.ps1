#Requires -Version 7.6
# SPDX-License-Identifier: MIT

Describe 'Wrapper-owned MSI byte ranges' -Skip:(-not $IsWindows) {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $Root = $Script:DumplingsPluginRoot
    $FacadePath = Join-Path $Root 'Plugins/Installer.AdvancedInstaller/Libraries/Installers/AdvancedInstaller.psm1'
    $HadFacade = [bool](Get-Module -Name AdvancedInstaller -All | Where-Object Path -EQ $FacadePath)
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Installer.AdvancedInstaller, Installer.MSI, Installer.Wise

    $Id = 'Installer.AdvancedInstaller'
    $Export = & (Join-Path $Root 'Utilities/Export-InstallerPluginArchive.ps1') -Plugin $Id -Destination "$TestDrive/advanced.zip"
    $Expanded = Join-Path $TestDrive 'standalone plugin'
    [IO.Compression.ZipFile]::ExtractToDirectory($Export.FullName, $Expanded)
    $Manifest = Join-Path $Expanded "Plugins/$Id/$Id.psd1"
    $Service = @{ 'installer.msi' = (Get-Command 'AdvancedInstaller\Get-AdvancedInstallerMsiInfo').ScriptBlock }
    $Registry = New-InstallerFamilyRegistry -Plugin (Import-InstallerFamilyPlugin -Path $Manifest -Service $Service)
    $NoRead = { throw 'The MSI reader must not run for unsupported media.' }
    $Zip = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'AccountResetInstaller.zip')
    $Cjwdev = Join-Path $TestDrive 'Cjwdev/AccountResetInstaller.exe'
    if (Test-Path -LiteralPath $Zip -PathType Leaf) {
      (Get-DumplingsTestFixtureHash -Path $Zip) | Should -BeExactly 'E1E2E1391F6EE398FDE9C1F9282EA1F97E2E51E26E5CACFF31FAFA1174DEAD27'
      [IO.Compression.ZipFile]::ExtractToDirectory($Zip, (Split-Path -Parent $Cjwdev))
    }
  }

  AfterAll {
    # The retained parser tests load their own AdvancedInstaller module by name.
    if (!$HadFacade) {
      Get-Module -Name AdvancedInstaller -All | Where-Object Path -EQ $FacadePath | Remove-Module
    }
  }

  It 'maps the relocated standalone Advanced Installer export without installing an MSI reader' {
    if (!(Test-Path -LiteralPath $Cjwdev -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $Zip"; return }
    $Toolkit = Join-Path $Root 'Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1'
    $output = & (Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')) -NoProfile -NonInteractive -Command {
      param($Toolkit, $Manifest, $Fixture)
      $ErrorActionPreference = 'Stop'
      Import-Module $Toolkit
      $family = Import-InstallerFamilyPlugin -Path $Manifest -Service @{ 'installer.msi' = { throw 'Full MSI service must not run.' } }
      $result = & $family.Operations['Partial-Msi'] $Fixture @{ Architecture = 'x64'; ReadMsi = {
          param($Stream, $Offset, $Length)
          if ($Offset -ne 0 -or $Stream.Length -ne $Length) { throw 'The XOR view is not limited to the selected record.' }
          $bytes = [byte[]]::new(8)
          $Stream.ReadExactly($bytes, 0, 8)
          [Convert]::ToHexString($bytes)
        } 
      }
      if ((Get-Module PackageModule, MSI, MsiPartial) -or (Get-Command Get-MsiPartialInfo -ErrorAction Ignore)) { throw 'The family imported an MSI implementation.' }
      $result | ConvertTo-Json -Compress
    } -args $Toolkit, $Manifest, $Cjwdev 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
    $r = $output | ConvertFrom-Json
    $r.Info | Should -BeExactly 'D0CF11E0A1B11AE1'
    $r.Offset | Should -Be 1015296
    $r.Length | Should -Be 564736
  }

  It 'selects the same real Cjwdev <Architecture> MSI as the full reader' -ForEach @(
    @{ Architecture = 'x86'; Offset = 450048; Length = 565248; Sha256 = 'DBAB4256C01F6C600749EBD502181DA62AD9D653668EADE714AF21041327D1C7' }
    @{ Architecture = 'x64'; Offset = 1015296; Length = 564736; Sha256 = 'B91113D02CEB6C94CF7EF4059183D6923199EDA82885692B2C8A204E60BF1818' }
  ) {
    if (!(Test-Path -LiteralPath $Cjwdev -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $Zip"; return }
    $full = (Invoke-InstallerFamilyOperation -Path $Cjwdev -Registry $Registry -Family AdvancedInstaller -Operation Selected-Msi -Options @{ Architecture = $Architecture }).Result
    $options = @{ Architecture = $Architecture; ReadMsi = {
        param($Stream, $Offset, $Length)
        $Stream.Position = $Offset
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Stream))
      } 
    }
    $partial = (Invoke-InstallerFamilyOperation -Path $Cjwdev -Registry $Registry -Family AdvancedInstaller -Operation Partial-Msi -Options $options).Result
    $partial.Status | Should -BeExactly 'Supported'
    $partial.SelectedMsiPath | Should -BeExactly $full.SelectedMsiPath
    $partial.Offset | Should -Be $Offset
    $partial.Length | Should -Be $Length
    $partial.PrefixXorBytes | Should -Be 512
    $partial.Info | Should -BeExactly $Sha256
    $full.PackageArchitecture | Should -BeExactly $Architecture

    $options.ReadMsi = { param($Stream, $Offset, $Length) Get-MsiPartialInfo -Stream $Stream -Offset $Offset -Length $Length }
    $partial = (Invoke-InstallerFamilyOperation -Path $Cjwdev -Registry $Registry -Family AdvancedInstaller -Operation Partial-Msi -Options $options).Result.Info
    $partial.Status | Should -BeExactly 'Complete' -Because $partial.Diagnostic
    $partial.BytesRead | Should -BeLessThan $Length
    $partial.Metadata.ProductCode | Should -BeExactly $full.ProductCode
    $partial.Metadata.UpgradeCode | Should -BeExactly $full.UpgradeCode
    $partial.Metadata.ProductVersion | Should -BeExactly $full.DisplayVersion
    $partial.Metadata.ProductName | Should -BeExactly $full.DisplayName
    $partial.Metadata.Manufacturer | Should -BeExactly $full.Publisher
  }

  It 'passes the physical offset for plain data and rejects a selected record below the payload boundary' {
    if (!(Test-Path -LiteralPath $Cjwdev -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $Zip"; return }
    $family = $Registry.ByName['advanced-installer']
    $outer = (Invoke-InstallerFamilyOperation -Path $Cjwdev -Registry $Registry -Operation Inspect).Result
    $record = $outer.Files | Where-Object Name -EQ 'AccountResetInstaller.msi'
    $copy = Join-Path $TestDrive 'plain.exe'
    $raw = [IO.File]::ReadAllBytes($Cjwdev)
    [byte[]]::new(4).CopyTo($raw, $outer.InfoOffset + 8)
    for ($i = 0; $i -lt 512; $i++) { $raw[$record.Offset + $i] = $raw[$record.Offset + $i] -bxor 0xff }
    [IO.File]::WriteAllBytes($copy, $raw)
    $r = & $family.Operations['Partial-Msi'] $copy @{ Architecture = 'x86'; ReadMsi = {
        param($Stream, $Offset, $Length)
        $Stream.Position = $Offset
        $bytes = [byte[]]::new(8)
        $Stream.ReadExactly($bytes, 0, 8)
        [pscustomobject]@{ Offset = $Offset; Length = $Length; Magic = [Convert]::ToHexString($bytes) }
      } 
    }
    $r.Info.Offset | Should -Be $record.Offset
    $r.Info.Length | Should -Be $record.Size
    $r.Info.Magic | Should -BeExactly 'D0CF11E0A1B11AE1'
    $r.PrefixXorBytes | Should -Be 0

    [BitConverter]::GetBytes([uint32]1).CopyTo($raw, $outer.InfoOffset + 16)
    [IO.File]::WriteAllBytes($copy, $raw)
    { & $family.Operations['Partial-Msi'] $copy @{ Architecture = 'x86'; ReadMsi = $NoRead } } |
      Should -Throw '*declared payload bounds*'

    [BitConverter]::GetBytes([uint32]$record.Offset).CopyTo($raw, $outer.InfoOffset + 16)
    [BitConverter]::GetBytes([uint32]9).CopyTo($raw, $outer.InfoOffset + 8)
    [IO.File]::WriteAllBytes($copy, $raw)
    $unsupported = & $family.Operations['Partial-Msi'] $copy @{ Architecture = 'x86'; ReadMsi = $NoRead }
    $unsupported.Reason | Should -BeExactly 'UnsupportedTransform'
    $unsupported.Offset | Should -BeNullOrEmpty

    $withoutArchitecture = & $family.Operations['Partial-Msi'] $Cjwdev @{ ReadMsi = $NoRead }
    $withoutArchitecture.Reason | Should -BeExactly 'ArchitectureRequired'
  }

  It 'returns Unsupported without calling the MSI reader for <Fixture>' -ForEach @(
    @{ Fixture = 'Installers/AdvancedInstaller/CodeSector.TeraCopy/3.9/teracopy3.9.exe'; Hash = '9DFA57C6DD935F72E7E8254146CD143528FE962D2C2F518C2D6511D4D1150A3A' }
    @{ Fixture = 'Builders/AdvancedInstaller/8.6/diehard-aes-86.exe'; Hash = '45FCDFB418893C783AE398CDC63D3ED452E1857B5BF722DBF5A9C254949F9762' }
  ) {
    $path = Resolve-DumplingsTestFixturePath $Fixture
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $path"; return }
    (Get-DumplingsTestFixtureHash -Path $path) | Should -BeExactly $Hash
    $r = (Invoke-InstallerFamilyOperation -Path $path -Registry $Registry -Family AdvancedInstaller -Operation Partial-Msi -Options @{ Architecture = 'x86'; ReadMsi = $NoRead }).Result
    $r.Status | Should -BeExactly 'Unsupported'
    $r.Reason | Should -BeExactly 'CompressedOrEncrypted'
    $r.Offset | Should -BeNullOrEmpty
    $r.Info | Should -BeNullOrEmpty
  }

  It 'passes only the CRC-validated direct Wise section record' {
    $path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'TI-Connect-4.0.0.218.exe')
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $path"; return }
    (Get-DumplingsTestFixtureHash -Path $path) | Should -BeExactly 'A418288D872E4A9FF130F0828541F27FDA0076C37F9F5BA4B8A87459991EBE67'
    $r = Get-WisePartialMsiInfo $path -ReadMsi {
      param($Stream, $Offset, $Length)
      $view = [Dumplings.InstallerInfrastructure.BoundedReadStream]::new($Stream, $Offset, $Length, $true)
      try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($view)) } finally { $view.Dispose() }
    }
    $r.Status | Should -BeExactly 'Supported'
    $r.Length | Should -Be 17976320
    $r.Info | Should -BeExactly '395BA7E994A92A6CB93050C3024E1A022DDE70D32A3158E4770744B75F3EB8B4'
    $full = Get-WiseInfo $path
    $full.ProductCode | Should -BeExactly '{D06BA64C-4447-49B4-B99D-E85BEA9E1035}'
    $partial = (Get-WisePartialMsiInfo $path).Info
    # The native MSI API tolerates this fixture's out-of-range DIFAT terminator.
    # Preserve the partial reader's incomplete result instead of hiding it with extraction.
    $partial.Status | Should -BeExactly 'Incomplete'
    $partial.Reason | Should -BeExactly 'Malformed'
    $partial.Diagnostic | Should -Match 'DIFAT'
    $partial.BytesRead | Should -BeLessThan $r.Length
    $partial.Metadata | Should -BeNullOrEmpty
  }

  It 'does not expose a range in the compressed WiseScript prerequisite wrapper' {
    $path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'NavigatorPlus-1.42-x64.exe')
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $path"; return }
    (Get-DumplingsTestFixtureHash -Path $path) | Should -BeExactly '7D740E864BCE3984E74FD5FC816B09EDB4A25700428551CD98B890F6200EE1CC'
    $r = Get-WisePartialMsiInfo $path -ReadMsi $NoRead
    $r.Status | Should -BeExactly 'Unsupported'
    $r.Reason | Should -BeExactly 'NoDirectMsiRange'
    $r.Offset | Should -BeNullOrEmpty
  }
}
