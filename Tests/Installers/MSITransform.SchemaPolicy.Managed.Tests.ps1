#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
  Initialize-TestCompoundStorage

  function Read-PolicyTable ($File) {
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($File, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Names = @($Db.ExecuteStringQuery('SELECT `Name` FROM `_Tables`') | Sort-Object -CaseSensitive)
      [ordered]@{
        Tables   = $Names
        Columns  = if ('Extra' -cin $Names) { @($Db.ExecuteQuery('SELECT `Name`, `Type` FROM `_Columns` WHERE `Table` = ''Extra'' ORDER BY `Number`')) }
        Rows     = if ('Extra' -cin $Names) { @($Db.ExecuteQuery('SELECT * FROM `Extra` ORDER BY `Id`')) }
        Property = @($Db.ExecuteQuery('SELECT * FROM `Property` ORDER BY `Property`'))
      } | ConvertTo-Json -Depth 5 -Compress
    } finally { $Db.Dispose() }
  }
}

Describe 'MST table-conflict policies' -Tag Unit, NativeOracle, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item $CaseDirectory -ItemType Directory
    $Source = Join-Path $CaseDirectory source.msi
    $Changed = Join-Path $CaseDirectory changed.msi
    $Mst = Join-Path $CaseDirectory policy.mst
    $Destination = Join-Path $CaseDirectory managed.msi
    New-TestTransformDatabase $Source
  }

  AfterEach {
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'matches native suppressed creation with <Shape>, <Policy>, embedded <Embedded>' -ForEach @(
    @{ Shape = 'Same'; Policy = 'AddExistingTable'; Embedded = $false }
    @{ Shape = 'Extra'; Policy = 'AddExistingTable'; Embedded = $false }
    @{ Shape = 'Same'; Policy = 'AddExistingTable, AddExistingRow'; Embedded = $false }
    @{ Shape = 'Extra'; Policy = 'AddExistingTable, AddExistingRow'; Embedded = $false }
    @{ Shape = 'Same'; Policy = 'AddExistingTable, DelMissingTable'; Embedded = $true }
    @{ Shape = 'Extra'; Policy = 'AddExistingTable, DelMissingTable'; Embedded = $true }
  ) {
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Text` CHAR(30) PRIMARY KEY `Id`)')
      $Db.Execute('INSERT INTO `Extra` (`Id`, `Text`) VALUES (1, ''new'')')
      $Db.Execute('UPDATE `Property` SET `Value` = ''policy'' WHERE `Property` = ''ProductName''')
    }
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy $Policy
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Text` CHAR(30) PRIMARY KEY `Id`)')
      if ($Shape -eq 'Extra') { $Db.Execute('ALTER TABLE `Extra` ADD `More` CHAR(30)') }
      $Db.Execute('INSERT INTO `Extra` (`Id`, `Text`) VALUES (7, ''retained'')')
      if ($Policy -match 'AddExistingRow') { $Db.Execute('INSERT INTO `Extra` (`Id`, `Text`) VALUES (1, ''preserved'')') }
      if ($Shape -eq 'Extra') { $Db.Execute('UPDATE `Extra` SET `More` = ''target-only'' WHERE `Id` = 7') }
    }
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, $Policy) }
    $Stream = [IO.File]::OpenRead($Source)
    $InputStream = [IO.File]::OpenRead($Mst)
    try {
      $Catalog = Get-MsiTableCatalog $Stream
      $Result = Get-MsiTransformData $InputStream -BaseSchema $Catalog.Tables
      $Result.Status | Should -BeExactly Complete -Because $Result.Diagnostic
      $Creation = $Result.SchemaChanges.Where({ $_.Table -ceq 'Extra' })[0]
      $Creation.Operation | Should -BeExactly Create
      $Creation.Suppressed | Should -BeTrue
      $Creation.Columns | Should -HaveCount 2
      $Catalog.Tables.Where({ $_.Name -ceq 'Extra' })[0].Columns | Should -HaveCount $(if ($Shape -eq 'Extra') { 3 } else { 2 })
    } finally { $Stream.Dispose(); $InputStream.Dispose() }
    $Before = (Get-FileHash -LiteralPath $Source).Hash
    $MstHash = (Get-FileHash -LiteralPath $Mst).Hash
    $Parameters = @{ TransformPath = $Mst }
    if ($Embedded) {
      $Patch = Join-Path $CaseDirectory selected.msp
      [Dumplings.Tests.CompoundStorage]::PackTransform($Mst, $Patch, '#Policy')
      $Parameters = @{ TransformPath = $Patch; StorageName = '#Policy' }
    }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination @Parameters -WarningAction SilentlyContinue
    (Read-PolicyTable $Destination) | Should -BeExactly (Read-PolicyTable $Native)
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
    (Get-FileHash -LiteralPath $Mst).Hash | Should -BeExactly $MstHash
  }

  It 'matches native missing-table deletion with <Policy>, unrelated edit <Edit>' -ForEach @(
    @{ Policy = 'DelMissingTable'; Edit = $false }
    @{ Policy = 'DelMissingTable'; Edit = $true }
    @{ Policy = 'AddExistingTable, DelMissingTable'; Edit = $false }
    @{ Policy = 'AddExistingTable, DelMissingTable'; Edit = $true }
  ) {
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Text` CHAR(30) PRIMARY KEY `Id`)') }
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('DROP TABLE `Extra`')
      if ($Edit) { $Db.Execute('UPDATE `Property` SET `Value` = ''policy'' WHERE `Property` = ''ProductName''') }
    }
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy $Policy
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute('DROP TABLE `Extra`') }
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, $Policy) }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-PolicyTable $Destination) | Should -BeExactly (Read-PolicyTable $Native)
  }

  It 'rejects unsuppressed <Kind> conflicts without publishing a copy' -ForEach @(@{ Kind = 'Create' }, @{ Kind = 'Drop' }) {
    if ($Kind -eq 'Drop') { Edit-TestTransformDatabase $Source { param($Db) $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL PRIMARY KEY `Id`)') } }
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      if ($Kind -eq 'Create') { $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL PRIMARY KEY `Id`)') }
      else { $Db.Execute('DROP TABLE `Extra`') }
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    Edit-TestTransformDatabase $Source {
      param($Db)
      if ($Kind -eq 'Create') { $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL PRIMARY KEY `Id`)') }
      else { $Db.Execute('DROP TABLE `Extra`') }
    }
    { Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst } | Should -Throw '*conflict policy*'
    $Destination | Should -Not -Exist
  }

  It 'rejects incompatible existing columns despite the suppression flag' {
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Text` CHAR(30) PRIMARY KEY `Id`)') }
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy AddExistingTable
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute('CREATE TABLE `Extra` (`Id` LONG NOT NULL, `Text` CHAR(30) PRIMARY KEY `Id`)') }
    { Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst } | Should -Throw '*authored column layout*'
    $Destination | Should -Not -Exist
  }
}
