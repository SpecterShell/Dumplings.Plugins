#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiNativeEvidence.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
  Initialize-TestCompoundStorage
}

Describe 'Managed MSI creation and compaction' -Tag Unit, NativeOracle, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $Folder = (New-Item -Path $TestDrive -Name ([guid]::NewGuid().ToString('N')) -ItemType Directory).FullName
    $Source = Join-Path $Folder source.msi
    $Destination = Join-Path $Folder result.msi
  }

  AfterEach {
    @(Get-ChildItem -LiteralPath $Folder -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'creates a native-readable empty database in <SectorSize>-byte sectors' -ForEach @(@{SectorSize = 512 }, @{SectorSize = 4096 }) {
    $null = New-MsiDatabase $Destination -CodePage 1252 -SectorSize $SectorSize
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Destination, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { @($Db.ExecuteStringQuery('SELECT `Name` FROM `_Tables`')) | Should -HaveCount 0; $Db.CodePage | Should -Be 1252 }
    finally { $Db.Dispose() }
    $InputStream = [IO.File]::OpenRead($Destination)
    try { (Get-MsiTableCatalog $InputStream).Status | Should -BeExactly Complete }
    finally { $InputStream.Dispose() }
  }

  It 'authors typed tables and rows matching native creation in code page <CodePage>' -ForEach @(@{CodePage = 1252 }, @{CodePage = 932 }, @{CodePage = 65001 }) {
    $Schema = @{Table = 'Test'; Operation = 'Create'; Columns = @(
        @{Name = 'Id'; StorageType = 'Int32'; PrimaryKey = $true; Nullable = $false },
        @{Name = 'Text'; StorageType = 'String'; Width = 64 }, @{Name = 'Data'; StorageType = 'Binary' }
      )
    }
    $null = New-MsiDatabase $Destination -CodePage $CodePage -SchemaChange $Schema -Change @{Table = 'Test'; Operation = 'Insert'; Values = @{Id = 123456; Text = 'created' } }
    $Native = Join-Path $Folder native.msi
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Native, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Create)
    try {
      $Db.CodePage = $CodePage
      $Db.Execute('CREATE TABLE `Test` (`Id` LONG NOT NULL, `Text` CHAR(64), `Data` OBJECT PRIMARY KEY `Id`)')
      $Db.Execute('INSERT INTO `Test` (`Id`, `Text`) VALUES (123456, ''created'')')
      $Db.Commit()
    } finally { $Db.Dispose() }
    (Read-TestMsiDatabaseEvidence $Destination) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Native)
  }

  It 'compacts a native <SectorSize>-byte database without changing logical content' -ForEach @(@{SectorSize = 512 }, @{SectorSize = 4096 }) {
    $Native = Join-Path $Folder native.msi
    New-TestTransformDatabase $Native
    [Dumplings.Tests.CompoundStorage]::Copy($Native, $Source, $SectorSize)
    $Large = Join-Path $Folder payload.bin
    $Data = [IO.File]::Create($Large)
    try { $Data.SetLength(8MB) } finally { $Data.Dispose() }
    $WithPayload = Join-Path $Folder with-payload.msi
    $null = Copy-MsiWithCreatedStream $Source -DestinationPath $WithPayload -Name Discard -PayloadPath $Large -WarningAction SilentlyContinue
    $Fragmented = Join-Path $Folder fragmented.msi
    $null = Copy-MsiWithDeletedStream $WithPayload -DestinationPath $Fragmented -Name Discard -WarningAction SilentlyContinue
    $Before = (Get-FileHash -LiteralPath $Fragmented).Hash
    $null = Copy-MsiWithCompaction $Fragmented -DestinationPath $Destination -WarningAction SilentlyContinue
    (Get-Item -LiteralPath $Destination).Length | Should -BeLessThan (Get-Item -LiteralPath $Fragmented).Length
    (Read-TestMsiDatabaseEvidence $Destination) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Fragmented)
    [Convert]::ToHexString([Dumplings.Tests.CompoundStorage]::ReadRootBytes($Destination, ([string][char]5 + 'SummaryInformation'))) | Should -BeExactly ([Convert]::ToHexString([Dumplings.Tests.CompoundStorage]::ReadRootBytes($Fragmented, ([string][char]5 + 'SummaryInformation'))))
    (Get-FileHash -LiteralPath $Fragmented).Hash | Should -BeExactly $Before
    $Second = Join-Path $Folder second.msi
    $null = Copy-MsiWithCompaction $Destination -DestinationPath $Second -WarningAction SilentlyContinue
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly (Get-FileHash -LiteralPath $Second).Hash
  }

  It 'preserves an embedded transform storage through compaction' {
    New-TestTransformDatabase $Source
    $Changed = Join-Path $Folder changed.msi
    $Transform = Join-Path $Folder change.mst
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Property` SET `Value` = ''new'' WHERE `Property` = ''ProductName''') }
    New-TestStandaloneTransform $Source $Changed $Transform
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Transact)
    $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
    try { $Record[1] = 'Embedded'; $Record.SetStream(2, $Transform); $Db.Execute('INSERT INTO `_Storages` (`Name`, `Data`) VALUES (?, ?)', $Record); $Db.Commit() }
    finally { $Record.Dispose(); $Db.Dispose() }
    $null = Copy-MsiWithCompaction $Source -DestinationPath $Destination -WarningAction SilentlyContinue
    $Export = Join-Path $Folder exported.mst
    [Dumplings.Tests.CompoundStorage]::ExtractTransform($Destination, 'Embedded', $Export)
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Changed, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Transact)
    try { $Db.ApplyTransform($Export); $Db.ExecuteStringQuery('SELECT `Value` FROM `Property` WHERE `Property` = ''ProductName''') | Should -BeExactly new }
    finally { $Db.Dispose() }
  }

  It 'does not overwrite destinations or leave seeds after invalid creation' {
    @(New-MsiDatabase $Destination -CodePage 1252 -WhatIf) | Should -HaveCount 0
    $Destination | Should -Not -Exist
    { New-MsiDatabase $Destination -CodePage 1252 -Change @{Table = 'Missing'; Operation = 'Insert'; Values = @{Id = 1 } } } | Should -Throw
    $Destination | Should -Not -Exist
    $null = New-MsiDatabase $Destination -CodePage 1252
    $Hash = (Get-FileHash -LiteralPath $Destination).Hash
    { New-MsiDatabase $Destination -CodePage 1252 } | Should -Throw '*already exists*'
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly $Hash
  }
}
