#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiNativeEvidence.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }

  function Assert-MutationFailure ($Schema, $Change, $Pattern) {
    $Before = (Get-FileHash -LiteralPath $Source).Hash
    $Arguments = @{Path = $Source; DestinationPath = $Destination; Change = $Change }
    if ($Schema) { $Arguments.SchemaChange = $Schema; { Copy-MsiWithSchemaChanges @Arguments } | Should -Throw $Pattern }
    else { { Copy-MsiWithTableChanges @Arguments } | Should -Throw $Pattern }
    $Destination | Should -Not -Exist
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
  }
}

Describe 'Managed MSI column and key mutations' -Tag Unit, NativeOracle, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $CaseDirectory = (New-Item -Path $TestDrive -Name ([guid]::NewGuid().ToString('N')) -ItemType Directory).FullName
    $Source = Join-Path $CaseDirectory 'source[1].msi'
    $Destination = Join-Path $CaseDirectory result.msi
    $Native = Join-Path $CaseDirectory native.msi
    New-TestTransformDatabase $Source
    [IO.File]::Copy($Source, $Native)
  }

  AfterEach {
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'matches a native table rebuild for <Scenario>' -ForEach @(
    @{ Scenario = 'Rename' }, @{ Scenario = 'Remove' }, @{ Scenario = 'WidenInteger' },
    @{ Scenario = 'Reorder' }, @{ Scenario = 'ChangeKey' }, @{ Scenario = 'WidenText' },
    @{ Scenario = 'AddNullable' }, @{ Scenario = 'Required' }
  ) {
    $Id = @{Name = 'Id'; StorageType = 'Int16'; Nullable = $false; PrimaryKey = $true }
    $Caption = @{Name = 'Caption'; StorageType = 'String'; Width = 64 }
    $Sql = 'CREATE TABLE `Zulu` (`Id` SHORT NOT NULL, `Caption` CHAR(64) PRIMARY KEY `Id`)'
    switch ($Scenario) {
      Rename { $Caption.Name = 'Text'; $Caption.SourceName = 'Caption'; $Sql = 'CREATE TABLE `Zulu` (`Id` SHORT NOT NULL, `Text` CHAR(64) PRIMARY KEY `Id`)' }
      Remove { $Caption = $null; $Sql = 'CREATE TABLE `Zulu` (`Id` SHORT NOT NULL PRIMARY KEY `Id`)' }
      WidenInteger { $Id.StorageType = 'Int32'; $Sql = 'CREATE TABLE `Zulu` (`Id` LONG NOT NULL, `Caption` CHAR(64) PRIMARY KEY `Id`)' }
      Reorder { $Sql = 'CREATE TABLE `Zulu` (`Id` SHORT NOT NULL, `Extra` LONG, `Caption` CHAR(64) PRIMARY KEY `Id`)' }
      ChangeKey {
        $Id.StorageType = 'Int32'; $Id.PrimaryKey = $false; $Id.Nullable = $true
        $Caption.PrimaryKey = $true; $Caption.Nullable = $false
        $Sql = 'CREATE TABLE `Zulu` (`Caption` CHAR(64) NOT NULL, `Id` LONG PRIMARY KEY `Caption`)'
      }
      WidenText { $Caption.Width = 255; $Sql = 'CREATE TABLE `Zulu` (`Id` SHORT NOT NULL, `Caption` CHAR(255) PRIMARY KEY `Id`)' }
      Required { $Caption.Nullable = $false; $Sql = 'CREATE TABLE `Zulu` (`Id` SHORT NOT NULL, `Caption` CHAR(64) NOT NULL PRIMARY KEY `Id`)' }
      AddNullable { $Sql = 'CREATE TABLE `Zulu` (`Id` SHORT NOT NULL, `Caption` CHAR(64), `Extra` LONG PRIMARY KEY `Id`)' }
    }
    $Columns = @($Id)
    if ($Scenario -eq 'ChangeKey') { $Columns = @($Caption, $Id) }
    elseif ($Scenario -eq 'Reorder') { $Columns += @{Name = 'Extra'; StorageType = 'Int32' }; $Columns += $Caption }
    elseif ($null -ne $Caption) { $Columns += $Caption }
    if ($Scenario -eq 'AddNullable') { $Columns += @{Name = 'Extra'; StorageType = 'Int32' } }
    Edit-TestTransformDatabase $Native {
      param($Db)
      $Db.Execute('DROP TABLE `Zulu`')
      $Db.Execute($Sql)
      foreach ($Row in @(@(1, 'old'), @(2, 'shared'))) {
        if ($Scenario -eq 'Remove') { $Db.Execute(('INSERT INTO `Zulu` (`Id`) VALUES ({0})' -f $Row[0])) }
        else { $Db.Execute(('INSERT INTO `Zulu` (`Id`, `{0}`) VALUES ({1}, ''{2}'')' -f $(if ($Scenario -eq 'Rename') { 'Text' } else { 'Caption' }), $Row[0], $Row[1])) }
      }
    }
    $Before = (Get-FileHash -LiteralPath $Source).Hash
    $null = Copy-MsiWithSchemaChanges $Source -DestinationPath $Destination -SchemaChange @{Table = 'Zulu'; Operation = 'Alter'; Columns = $Columns } -WarningAction SilentlyContinue
    (Read-TestMsiDatabaseEvidence $Destination) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Native)
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
  }

  It 'matches native reconstruction for <Scenario> binary columns' -ForEach @(
    @{Scenario = 'Rename' }, @{Scenario = 'Remove' }, @{Scenario = 'ChangeKey' }
  ) {
    $Columns = @(@{Name = 'Name'; StorageType = 'String'; Width = 72; Nullable = $false; PrimaryKey = $true })
    if ($Scenario -ne 'Remove') { $Columns += @{Name = $(if ($Scenario -eq 'Rename') { 'Payload' } else { 'Data' }); SourceName = 'Data'; StorageType = 'Binary'; Nullable = $false } }
    $Columns += @{Name = 'Label'; StorageType = 'String'; Width = 20 }
    if ($Scenario -eq 'ChangeKey') { $Columns[0].PrimaryKey = $false; $Columns[2].PrimaryKey = $true; $Columns[2].Nullable = $false; $Columns = @($Columns[2], $Columns[0], $Columns[1]) }
    Edit-TestTransformDatabase $Native {
      param($Db)
      $Db.Execute('DROP TABLE `Binary`')
      if ($Scenario -eq 'Remove') {
        $Db.Execute('CREATE TABLE `Binary` (`Name` CHAR(72) NOT NULL, `Label` CHAR(20) PRIMARY KEY `Name`)')
        $Db.Execute('INSERT INTO `Binary` (`Name`, `Label`) VALUES (''existing'', ''old'')')
      } else {
        $PayloadName = if ($Scenario -eq 'Rename') { 'Payload' } else { 'Data' }
        $ColumnsSql = if ($Scenario -eq 'ChangeKey') { '`Label` CHAR(20) NOT NULL, `Name` CHAR(72) NOT NULL, `Data` OBJECT NOT NULL PRIMARY KEY `Label`' } else { '`Name` CHAR(72) NOT NULL, `Payload` OBJECT NOT NULL, `Label` CHAR(20) PRIMARY KEY `Name`' }
        $Db.Execute(('CREATE TABLE `Binary` ({0})' -f $ColumnsSql))
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
        $Bytes = [IO.MemoryStream]::new([byte[]]@(17, 27, 0, 9), $false)
        try {
          $Record.SetStream(1, $Bytes)
          $Db.Execute(('INSERT INTO `Binary` (`Name`, `{0}`, `Label`) VALUES (''existing'', ?, ''old'')' -f $PayloadName), $Record)
        } finally { $Record.Dispose(); $Bytes.Dispose() }
      }
    }
    $null = Copy-MsiWithSchemaChanges $Source -DestinationPath $Destination -SchemaChange @{Table = 'Binary'; Operation = 'Alter'; Columns = $Columns } -WarningAction SilentlyContinue
    (Read-TestMsiDatabaseEvidence $Destination) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Native)
  }

  It 'rekeys <Kind> rows against an equivalent native delete and insert' -ForEach @(@{Kind = 'Integer' }, @{Kind = 'String' }, @{Kind = 'Binary' }) {
    $Table = if ($Kind -eq 'Binary') { 'Binary' } elseif ($Kind -eq 'String') { 'Property' } else { 'Zulu' }
    $Key = if ($Kind -eq 'Binary') { @{Name = 'existing' } } elseif ($Kind -eq 'String') { @{Property = 'ProductName' } } else { @{Id = 1 } }
    $Values = if ($Kind -eq 'Binary') { @{Name = 'renamed' } } elseif ($Kind -eq 'String') { @{Property = 'RenamedName' } } else { @{Id = 9 } }
    Edit-TestTransformDatabase $Native {
      param($Db)
      switch ($Kind) {
        Integer { $Db.Execute('DELETE FROM `Zulu` WHERE `Id` = 1'); $Db.Execute('INSERT INTO `Zulu` (`Id`, `Caption`) VALUES (9, ''old'')') }
        String { $Db.Execute('DELETE FROM `Property` WHERE `Property` = ''ProductName'''); $Db.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''RenamedName'', ''Original fixture'')') }
        Binary { $Db.Execute('DELETE FROM `Binary` WHERE `Name` = ''existing'''); Add-TestTransformBinaryRow $Db 'renamed' }
      }
    }
    $null = Copy-MsiWithTableChanges $Source -DestinationPath $Destination -Change @{Table = $Table; Operation = 'Rekey'; Key = $Key; Values = $Values } -WarningAction SilentlyContinue
    (Read-TestMsiDatabaseEvidence $Destination) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Native)
  }

  It 'rejects destructive or lossy schema changes atomically: <Case>' -ForEach @(
    @{Case = 'text truncation'; Columns = @(@{Name = 'Id'; StorageType = 'Int16'; PrimaryKey = $true }, @{Name = 'Caption'; StorageType = 'String'; Width = 2 }); Pattern = '*length limit*' }
    @{Case = 'duplicate new keys'; Columns = @(@{Name = 'Count'; StorageType = 'Int16'; PrimaryKey = $true }); Pattern = '*duplicate primary keys*' }
    @{Case = 'required new column'; Columns = @(@{Name = 'Id'; StorageType = 'Int16'; PrimaryKey = $true }, @{Name = 'New'; StorageType = 'Int32'; Nullable = $false }); Pattern = '*non-null*' }
    @{Case = 'missing rename source'; Columns = @(@{Name = 'Id'; SourceName = 'Missing'; StorageType = 'Int16'; PrimaryKey = $true }); Pattern = '*existing column*' }
    @{Case = 'type coercion'; Columns = @(@{Name = 'Id'; StorageType = 'String'; PrimaryKey = $true }); Pattern = '*conversion between*' }
  ) {
    Assert-MutationFailure @{Table = 'Zulu'; Operation = 'Alter'; Columns = $Columns } @() $Pattern
  }

  It 'rejects conflicting or non-key rekeys without changing the source' {
    Assert-MutationFailure $null @(@{Table = 'Zulu'; Operation = 'Rekey'; Key = @{Id = 1 }; Values = @{Id = 2 } }) '*already has*'
    Assert-MutationFailure $null @(@{Table = 'Zulu'; Operation = 'Rekey'; Key = @{Id = 1 }; Values = @{Caption = 'wrong' } }) '*only primary-key*'
  }
}
