#Requires -Version 7.4
# SPDX-License-Identifier: GPL-3.0-or-later

Describe 'Setup Factory 6 file-record primitive reader' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/InstallerParserTestPaths.ps1')
    $Family = Join-Path $Script:DumplingsInstallerPlugins 'Installer.SetupFactory'
    Import-Module (Get-DumplingsParserToolkitModulePath Runtime) -ErrorAction Stop
    Import-Module (Join-Path $Family 'Libraries/Installers/SetupFactoryProject.psm1') -ErrorAction Stop
    $null = Import-InstallerManagedSource -Path (Join-Path $Family 'Source/Managed/SetupFactory/SetupFactory6RecordReader.cs') `
      -TypeName 'Dumplings.InstallerParsers.SetupFactory6RecordReader'
  }

  It 'reads unsigned integers at the caller offset and consumes the entire encoded string' {
    $Bytes = [byte[]](99, 0xFF, 0xFF, 0xFF, 0xFF, 6, 0x63, 0x61, 0x66, 0xE9, 0, 0x41, 0xFF, 0xA5)
    $Reader = [Dumplings.InstallerParsers.SetupFactory6RecordReader]::new($Bytes, 1)
    $Reader.ReadUInt32() | Should -Be ([long][uint32]::MaxValue)
    $Reader.ReadSmallString() | Should -BeExactly "caf$([char]0xE9)"
    $Reader.ReadUInt16() | Should -Be 0xA5FF
    $Reader.Position | Should -Be $Bytes.Length
  }

  It 'uses a one-byte string length even at 255, and preserves list positions and empty strings' {
    $Bytes = [byte[]](@(2, 0, 0, 255) + @(65) * 255 + @(42))
    $Reader = [Dumplings.InstallerParsers.SetupFactory6RecordReader]::new($Bytes, 0)
    $Values = $Reader.ReadSmallStringList(64, 'file option')
    $Values.Count | Should -Be 2
    $Values[0] | Should -BeExactly ''
    $Values[1] | Should -BeExactly ('A' * 255)
    $Reader.ReadByte() | Should -Be 42

    $Reader = [Dumplings.InstallerParsers.SetupFactory6RecordReader]::new([byte[]](65, 0), 0)
    { $Reader.ReadSmallStringList(64, 'file option') } | Should -Throw -ExpectedMessage '*The Setup Factory file option count exceeds the configured limit*'
    $Reader.Position | Should -Be 2
  }

  It 'preserves exact <Kind> diagnostics and the cursor at the failed field' -ForEach @(
    @{ Kind = 'integer'; InputBytes = [byte[]](0); Position = 0; Message = 'The Setup Factory project integer is truncated' }
    @{ Kind = 'string'; InputBytes = [byte[]](0, 0, 0, 0, 2, 65); Position = 5; Message = 'The Setup Factory project string is truncated' }
    @{ Kind = 'Boolean'; InputBytes = [byte[]](@(0) * 26 + @(2)); Position = 27; Message = 'The Setup Factory UseTrueVersion field has unsupported serialized Boolean value 2' }
  ) {
    $Offset = [ref]0L
    $Failure = try { Read-SetupFactoryFileRecord6 -Bytes $InputBytes -Offset $Offset } catch { $_.Exception.Message }
    $Failure | Should -BeExactly $Message
    $Offset.Value | Should -Be $Position
  }

  It 'extracts the exact compressed Data\builtinvars.ini member from the 6.0.1.4 demo' {
    $Fixture = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'SetupFactory-6.0.1.4-builder.exe')
    if (!(Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because "Missing offline fixture: $Fixture"
      return
    }
    (Get-DumplingsTestFixtureHash -Path $Fixture) | Should -BeExactly '20AD3DE80FDC8CCA8034E67E3B4BCA3281C330F193E29A8371E7D4B91825CB8B'

    foreach ($Name in 'Binary', 'FileSystem', 'Archive', 'PE', 'InstallerDiagnostics', 'InstallerEvidence') {
      Import-Module (Get-DumplingsParserToolkitModulePath $Name) -ErrorAction Stop
    }
    Import-Module (Join-Path $Family 'Libraries/Installers/SetupFactory.psm1') -ErrorAction Stop
    $Files = @(Expand-SetupFactoryInstaller -Path $Fixture -DestinationPath $TestDrive -Name 'Data\builtinvars.ini' -CollisionAction Error -MaximumExpandedBytes 64MB)
    $Files | Should -HaveCount 1
    [IO.Path]::GetRelativePath($TestDrive, $Files[0].FullName) | Should -BeExactly (Join-Path 'Data' 'builtinvars.ini')
    $Files[0].Length | Should -Be 2313
    (Get-DumplingsTestFixtureHash -Path $Files[0].FullName) | Should -BeExactly 'B1E644775B6A28C8D35308166D125E2B2DED66B6D1971DF7BE23FA0D5EAB4F42'
  }
}
