#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }

  function Read-TestDatabaseEvidence ($Path) {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Tables = foreach ($Name in $Database.ExecuteStringQuery('SELECT `Name` FROM `_Tables`') | Sort-Object -CaseSensitive) {
        $Columns = @($Database.ExecuteQuery(('SELECT `Number`, `Name`, `Type` FROM `_Columns` WHERE `Table` = ''{0}'' ORDER BY `Number`' -f $Name)))
        $Types = @(for ($i = 2; $i -lt $Columns.Count; $i += 3) { [int]$Columns[$i] })
        $View = $Database.OpenView(('SELECT * FROM `{0}`' -f $Name))
        try {
          $Definitions = @($View.Columns | ForEach-Object { [ordered]@{ Name = $_.Name; Definition = $_.ColumnDefinitionString } })
          $Keys = @(for ($i = 0; $i -lt $Columns.Count; $i += 3) { if ([int]$Columns[$i + 2] -band 0x2000) { $Columns[$i + 1] } })
          $View.Execute()
          $Rows = @(while ($Record = $View.Fetch()) {
              try {
                $Cells = for ($c = 1; $c -le $Record.FieldCount; $c++) {
                  if ($Record.IsNull($c)) { $null }
                  elseif (($Types[$c - 1] -band 0x0FFF) -eq 0x0900) {
                    $Payload = $Record.GetStream($c)
                    try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload)) } finally { $Payload.Dispose() }
                  } elseif ($Types[$c - 1] -band 0x0800) { $Record.GetString($c) }
                  else { $Record.GetInteger($c) }
                }
                ConvertTo-Json -InputObject @($Cells) -Compress
              } finally { $Record.Dispose() }
            })
          [ordered]@{ Table = $Name; Columns = $Definitions; Keys = $Keys; Rows = @($Rows | Sort-Object -CaseSensitive) }
        } finally { $View.Dispose() }
      }
      ConvertTo-Json -InputObject @($Tables) -Depth 7 -Compress
    } finally { $Database.Dispose() }
  }
}

Describe 'Managed MST schema transactions' -Tag WindowsOnly, NativeOracle -Skip:(-not $IsWindows) {
  BeforeEach {
    $CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item $CaseDirectory -ItemType Directory
    $Source = Join-Path $CaseDirectory source.msi
    $Changed = Join-Path $CaseDirectory changed.msi
    $Mst = Join-Path $CaseDirectory changes.mst
    $Destination = Join-Path $CaseDirectory result.msi
    New-TestTransformDatabase $Source
    [IO.File]::Copy($Source, $Changed)
  }

  It 'matches native <Scenario> including catalog and typed rows' -ForEach @(
    @{Scenario = 'Create' }, @{Scenario = 'EmptyCreate' }, @{Scenario = 'Drop' }, @{Scenario = 'DropBinary' },
    @{Scenario = 'AppendText' }, @{Scenario = 'AppendInteger' }, @{Scenario = 'AppendNull' }, @{Scenario = 'CreateBinary' }, @{Scenario = 'CreateNullBinary' }, @{Scenario = 'Combined' }
  ) {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      if ($Scenario -in 'Create', 'EmptyCreate', 'Combined') {
        $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Text` CHAR(30) PRIMARY KEY `Id`)')
        if ($Scenario -ne 'EmptyCreate') { $Db.Execute('INSERT INTO `Extra` (`Id`, `Text`) VALUES (1, ''new'')') }
      }
      if ($Scenario -in 'Drop', 'Combined') { $Db.Execute('DROP TABLE `Sample`') }
      if ($Scenario -eq 'DropBinary') { $Db.Execute('DROP TABLE `Binary`') }
      if ($Scenario -in 'AppendText', 'AppendNull', 'Combined') {
        $Db.Execute('ALTER TABLE `Zulu` ADD `More` CHAR(30)')
        if ($Scenario -ne 'AppendNull') { $Db.Execute('UPDATE `Zulu` SET `More` = ''added'' WHERE `Id` = 1') }
      }
      if ($Scenario -eq 'AppendInteger') {
        $Db.Execute('ALTER TABLE `Zulu` ADD `More` LONG')
        $Db.Execute('UPDATE `Zulu` SET `More` = -70000 WHERE `Id` = 1')
      }
      if ($Scenario -eq 'CreateBinary') {
        $Db.Execute('CREATE TABLE `NewBinary` (`Name` CHAR(30) NOT NULL, `Data` OBJECT NOT NULL PRIMARY KEY `Name`)')
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
        $Bytes = [IO.MemoryStream]::new([byte[]]@(4, 0, 8, 7), $false)
        try { $Record.SetString(1, 'file'); $Record.SetStream(2, $Bytes); $Db.Execute('INSERT INTO `NewBinary` (`Name`, `Data`) VALUES (?, ?)', $Record) }
        finally { $Record.Dispose(); $Bytes.Dispose() }
      }
      if ($Scenario -eq 'CreateNullBinary') {
        $Db.Execute('CREATE TABLE `NewBinary` (`Name` CHAR(30) NOT NULL, `Data` OBJECT PRIMARY KEY `Name`)')
        $Db.Execute('INSERT INTO `NewBinary` (`Name`) VALUES (''file'')')
      }
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $MstHash = (Get-FileHash -LiteralPath $Mst).Hash
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestDatabaseEvidence $Destination) | Should -BeExactly (Read-TestDatabaseEvidence $Native)
    $Stream = [IO.File]::OpenRead($Destination)
    try {
      $Catalog = Get-MsiTableCatalog $Stream
      $Catalog.Status | Should -BeExactly Complete -Because $Catalog.Diagnostic
      $Rows = Get-MsiTableData $Stream -Table $Catalog.Tables.Name
      $Rows.Status | Should -BeExactly Complete -Because $Rows.Diagnostic
    } finally { $Stream.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (Get-FileHash -LiteralPath $Mst).Hash | Should -BeExactly $MstHash
  }

  It 'combines schema migration and missing-row suppression without decoding old rows under the new layout' {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('ALTER TABLE `Zulu` ADD `More` LONG')
      $Db.Execute('UPDATE `Zulu` SET `More` = -70000 WHERE `Id` = 1')
    }
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy UpdateMissingRow
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'UpdateMissingRow') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestDatabaseEvidence $Destination) | Should -BeExactly (Read-TestDatabaseEvidence $Native)
  }

  It 'preserves DBCS catalog values and source files during schema creation' {
    New-TestTransformDatabase $Source -CodePage 932
    [IO.File]::Copy($Source, $Changed, $true)
    $Text = [string][char]0x65B0 + [char]0x898F
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Text` CHAR(30) PRIMARY KEY `Id`)')
      $Db.Execute(('INSERT INTO `Extra` (`Id`, `Text`) VALUES (1, ''{0}'')' -f $Text))
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestDatabaseEvidence $Destination) | Should -BeExactly (Read-TestDatabaseEvidence $Native)
  }

  It 'migrates a numeric-only table when appending the first string columns' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `NumericOnly` (`Id` SHORT NOT NULL PRIMARY KEY `Id`)')
      $Db.Execute('INSERT INTO `NumericOnly` (`Id`) VALUES (1)')
    }
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('ALTER TABLE `NumericOnly` ADD `Text` CHAR(20)')
      $Db.Execute('ALTER TABLE `NumericOnly` ADD `More` SHORT')
      $Db.Execute('UPDATE `NumericOnly` SET `Text` = ''first'', `More` = -7 WHERE `Id` = 1')
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestDatabaseEvidence $Destination) | Should -BeExactly (Read-TestDatabaseEvidence $Native)
  }

  It 'reads native-created empty column definitions without requiring the 0x0100 flag' {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('CREATE TABLE `EmptyNew` (`Id` SHORT NOT NULL, `Data` OBJECT PRIMARY KEY `Id`)')
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $Stream = [IO.File]::OpenRead($Native)
    try {
      $Catalog = Get-MsiTableCatalog $Stream
      $Columns = $Catalog.Tables.Where({ $_.Name -ceq 'EmptyNew' })[0].Columns
      $Columns.RawType | Should -Be @(0x2402, 0x1800)
      $Columns.StorageType | Should -Be @('Int16', 'Binary')
      $Read = Get-MsiTableData $Stream -Table EmptyNew
      $Read.Status | Should -BeExactly Complete -Because $Read.Diagnostic
      $Read.Tables[0].Rows | Should -HaveCount 0
    } finally { $Stream.Dispose() }
  }

  It 'preserves nullable binary key segments when inserting a payload row' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `Blob` (`Group` CHAR(20), `Id` LONG NOT NULL, `Data` OBJECT NOT NULL, `Caption` CHAR(20) PRIMARY KEY `Group`, `Id`)')
    }
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(3)
      $Payload = [IO.MemoryStream]::new([byte[]]@(9, 0, 2), $false)
      try { $Record.SetInteger(1, 1); $Record.SetStream(2, $Payload); $Record.SetString(3, 'new'); $Db.Execute('INSERT INTO `Blob` (`Id`, `Data`, `Caption`) VALUES (?, ?, ?)', $Record) }
      finally { $Record.Dispose(); $Payload.Dispose() }
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestDatabaseEvidence $Destination) | Should -BeExactly (Read-TestDatabaseEvidence $Native)
    $Stream = [IO.File]::OpenRead($Destination)
    try { (Get-MsiTableData $Stream -Table Blob).Tables[0].Rows[0][2].StreamName | Should -BeExactly 'Blob..1' }
    finally { $Stream.Dispose() }
  }

  It 'preserves a shared binary stream for scalar-only edits and rejects ambiguous partial removal' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `Blob` (`A` CHAR(20) NOT NULL, `B` CHAR(20) NOT NULL, `Data` OBJECT NOT NULL, `Caption` CHAR(20) PRIMARY KEY `A`, `B`)')
      foreach ($Key in @(@('a.b', 'c'), @('a', 'b.c'))) {
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(3)
        $Payload = [IO.MemoryStream]::new([byte[]]@(9, 0, 2), $false)
        try { $Record.SetString(1, $Key[0]); $Record.SetString(2, $Key[1]); $Record.SetStream(3, $Payload); $Db.Execute('INSERT INTO `Blob` (`A`, `B`, `Data`, `Caption`) VALUES (?, ?, ?, ''old'')', $Record) }
        finally { $Record.Dispose(); $Payload.Dispose() }
      }
    }
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Blob` SET `Caption` = ''new'' WHERE `A` = ''a.b''') }
    New-TestStandaloneTransform $Source $Changed $Mst
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestDatabaseEvidence $Destination) | Should -BeExactly (Read-TestDatabaseEvidence $Native)
    $Rejected = Join-Path $CaseDirectory rejected.msi
    { Copy-MsiWithDeletedRow $Source -DestinationPath $Rejected -Table Blob -Key @{ A = 'a.b'; B = 'c' } } | Should -Throw '*Ambiguous shared binary payload*'
    $Rejected | Should -Not -Exist
  }
}
