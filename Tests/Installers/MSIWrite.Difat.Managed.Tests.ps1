#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiNativeEvidence.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
  Initialize-TestCompoundStorage
}

Describe 'Large v4 compound-file writer' -Tag Benchmark, NativeOracle, WindowsOnly -Skip:(-not $IsWindows -or $env:DUMPLINGS_RUN_LARGE_MSI_WRITER_TESTS -ne '1') {
  It 'creates and compacts the first v4 DIFAT without buffering payloads' {
    $Payload = Join-Path $TestDrive payload.bin
    $File = [IO.File]::Create($Payload)
    try { $File.SetLength(96MB) } finally { $File.Dispose() }
    $Source = Join-Path $TestDrive initial.msi
    $null = New-MsiDatabase $Source -CodePage 1252 -SectorSize 4096
    for ($i = 0; $i -lt 5; $i++) {
      $Next = Join-Path $TestDrive "stage-$i.msi"
      $null = Copy-MsiWithCreatedStream $Source -DestinationPath $Next -Name "Payload$i" -PayloadPath $Payload -WarningAction SilentlyContinue
      [IO.File]::Delete($Source)
      $Source = $Next
    }
    $Header = [byte[]]::new(512)
    $InputStream = [IO.File]::OpenRead($Source)
    try { $InputStream.ReadExactly($Header) } finally { $InputStream.Dispose() }
    [BitConverter]::ToUInt16($Header, 30) | Should -Be 12
    [BitConverter]::ToUInt32($Header, 72) | Should -BeGreaterThan 0
    $Before = Read-TestMsiDatabaseEvidence $Source
    $Compacted = Join-Path $TestDrive compacted.msi
    $null = Copy-MsiWithCompaction $Source -DestinationPath $Compacted -WarningAction SilentlyContinue
    (Read-TestMsiDatabaseEvidence $Compacted) | Should -BeExactly $Before
    $InputStream = [IO.File]::OpenRead($Compacted)
    try { $InputStream.ReadExactly($Header) } finally { $InputStream.Dispose() }
    [BitConverter]::ToUInt32($Header, 72) | Should -BeGreaterThan 0
    $Native = Join-Path $TestDrive native.msi
    [Dumplings.Tests.CompoundStorage]::Copy($Compacted, $Native, 4096)
    (Read-TestMsiDatabaseEvidence $Native) | Should -BeExactly $Before
    @(Get-ChildItem -LiteralPath $TestDrive -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }
}
