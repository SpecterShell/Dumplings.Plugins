. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  $ModuleRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  $Infrastructure = Join-Path $ModuleRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure'
  foreach ($Name in 'Runtime', 'Binary', 'FileSystem', 'Archive', 'PE', 'InstallerDiagnostics') {
    Import-Module (Join-Path $Infrastructure "$Name.psm1")
  }
  Import-Module (Join-Path $ModuleRoot 'Plugins/Installer.Install4j/Libraries/Installers/Install4j.psm1')
  . (Join-Path $PSScriptRoot '../Support/TestFixture.ps1')
}

Describe 'Official install4j 13 Windows media' -Tag RealFixture {
  It 'probes, inspects and selectively extracts <Version> <Architecture>' -ForEach @(
    @{ Version = '13.1'; Architecture = 'x64'; Runtime = '25.0.3'; MinJava = '21'; Hash = '112FA3F757010796A02F458E067A087F2C7D84712C38A9A60510AF64D8997148' }
    @{ Version = '13.1.1'; Architecture = 'x64'; Runtime = '25.0.4'; MinJava = '25'; Hash = '6C9453EA7F19329C63F1A6389DD476C1CD073C887375B52F08373B9F54ACD12B' }
    @{ Version = '13.1.2'; Architecture = 'x64'; Runtime = '25.0.4'; MinJava = '25'; Hash = '260BC1DAEF41853367DBE7B1A8E20F63F41C3812328C8A4E453EB3BAA7A549D8' }
    @{ Version = '13.1.3'; Architecture = 'x64'; Runtime = '25.0.4.1'; MinJava = '25'; Hash = 'F966A3A24CFEDF7855EBCF38E3A6BED35C0EA97510D192B4712658230C295947' }
    @{ Version = '13.2'; Architecture = 'x64'; Runtime = '25.0.4.1'; MinJava = '25'; Hash = '471BBE314A9FF36D8F6769093C199A358A09030B1810CFC59A02F66D73923E36' }
    @{ Version = '13.2'; Architecture = 'arm64'; Runtime = '25.0.4.1'; MinJava = '25'; Hash = '9B39D12BFF16B3D98B8A735A47D1310A19DCFC499029DB7EA239D38F8B3F4997' }
  ) {
    $Name = "install4j_windows-${Architecture}_$($Version.Replace('.', '_')).exe"
    $Relative = "Builders/Install4j/$Version/OfficialInstaller/$Name"
    if ($env:DUMPLINGS_TEST_OFFLINE -eq '1' -and -not (Test-Path -LiteralPath (Resolve-DumplingsTestFixturePath -RelativePath $Relative) -PathType Leaf)) {
      Set-ItResult -Skipped -Because "The official fixture is not cached: $Relative"
      return
    }
    $Fixture = Get-DumplingsTestFixture -RelativePath $Relative -Uri "https://download.ej-technologies.com/install4j/$Name" -Sha256 $Hash
    Test-Install4jInstaller -Path $Fixture | Should -BeTrue
    $Format = Get-Install4jFormatInfo -Path $Fixture
    $Format.IsSupported | Should -BeTrue
    $Format.Architecture | Should -BeExactly $Architecture
    $Format.FormatGeneration | Should -Be 13
    $Format.IsFallback | Should -BeFalse
    $Format.LauncherRoute | Should -BeExactly 'ModernOverlayV1'
    $Format.PayloadRoute | Should -BeExactly 'LzmaZipContent'
    $Format.BuilderVersion | Should -BeNullOrEmpty
    $Info = Get-Install4jInfo -Path $Fixture
    $Info.DisplayVersion | Should -BeExactly $Version
    $Info.ProductCode | Should -BeExactly '7240-3284-9406-4137'
    $Info.BundledRuntimeVersion | Should -BeExactly $Runtime
    $Info.MinimumJavaVersion | Should -BeExactly $MinJava
    $Info.Diagnostics | Should -BeNullOrEmpty

    $Selected = 'samples/hello/media/README.txt'
    $Output = Join-Path $TestDrive "$Version-$Architecture"
    $null = Expand-Install4jInstaller -Path $Fixture -Name $Selected -DestinationPath $Output -CollisionAction Error
    @(Get-ChildItem -LiteralPath $Output -File -Recurse) | Should -HaveCount 1
    (Get-DumplingsTestFixtureHash -Path (Join-Path $Output $Selected)) | Should -BeExactly '2E741302CF71948B24AB112721F0C3E97E30EF535336703C82D9259E0F161B3B'
  }
}
