. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  $Script:DumplingsTestRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
  $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsTestRoot '..'))
  $Script:DumplingsModulesRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModuleRoot '..'))
  $Script:DumplingsRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModulesRoot '..'))
  . (Join-Path $Script:DumplingsTestRoot 'Support\TestFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Installer.InstallAware

  $Script:FixtureDirectory = $TestDrive
}

Describe 'InstallAware static parser' {
  It 'reads the Maestro 2025 project and extracts its pinned library without running setup' -Tag RealFixture {
    $path = Get-DumplingsTestFixture -RelativePath 'Installers/InstallAware/MaestroSoft.MaestroAarsoppgjoer.2025/38.05.60/mas380560.exe' -Uri 'https://maestro-mas.s3.eu-central-1.amazonaws.com/mas380560.exe' -Sha256 '3AD2CCF3C27A05DE335A4CFCD869DC0FF3F6064125BFBD0606FCA2A0E6336C2C'
    $info = Get-InstallAwareInfo -Path $path
    $info.ExtractedFiles | Should -Contain 'mia.lib'
    $info.MsiPayloads | Should -Contain 'data/mas380560.msi'
    $info.ProductCode | Should -BeNullOrEmpty
    $file = Expand-InstallAwareInstaller -Path $path -DestinationPath (Join-Path $TestDrive 'project') -Name 'mia.lib' -MaximumExpandedBytes 1MB -CollisionAction Error
    $file.Length | Should -Be 606500
    (Get-FileHash -LiteralPath $file.FullName).Hash | Should -BeExactly 'C2AF48F2DB7F900BA6501CDF2F694BDAF5F08D68C5B0A57DB76D9DBCCDEC6428'
  }

  It 'Should require InstallAware project evidence in a validated embedded 7z' {
    $ArchiveBytes = [Convert]::FromBase64String('N3q8ryccAASC6rZeGQAAAAAAAABqAAAAAAAAAIO0oUEBABTvu79NWiBzeW50aGV0aWMgc2V0dXAAAQQGAAEJGQAHCwEAASEhAQAMFQAICgEliOZUAAAFARkMAAAAAAAAAAAAAAAAESUARQB4AGEAbQBwAGwAZQBfAFMAZQB0AHUAcAAuAGUAeABlAAAAFAoBALa5/FNLEN0BFQYBACAAAAAAAA==')
    $FixturePath = Join-Path $Script:FixtureDirectory 'installaware-archive.bin'
    [IO.File]::WriteAllBytes($FixturePath, ([byte[]]::new(1024) + $ArchiveBytes))

    InModuleScope InstallAware -Parameters @{ FixturePath = $FixturePath } {
      param($FixturePath)
      Mock Get-PEOverlayOffset { 512 }
      $ArchiveData = Get-InstallAwareArchiveData -Path $FixturePath
      $ArchiveData.Range.Offset | Should -Be 1024
      $ArchiveData.Entries.FullName | Should -Contain 'Example_Setup.exe'
      $ArchiveData.SourcePath | Should -Be (Get-Item -LiteralPath $FixturePath).FullName
    }
  }
}
