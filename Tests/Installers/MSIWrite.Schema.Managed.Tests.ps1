#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Managed direct MSI schema writes' -Tag Unit, WindowsOnly, NativeOracle -Skip:(-not $IsWindows) {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
    Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
    $null = New-MsiTableQuery -Table Property
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      Add-Type -Path (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll')
    }

    function Read-SchemaWriteEvidence ($Path) {
      $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        $Names = @($Db.ExecuteStringQuery('SELECT `Name` FROM `_Tables` ORDER BY `Name`'))
        $Columns = @($Db.ExecuteQuery('SELECT `Table`, `Number`, `Name`, `Type` FROM `_Columns` ORDER BY `Table`, `Number`'))
        $Data = [ordered]@{}
        foreach ($Name in $Names) {
          $Types = @($Db.ExecuteQuery(('SELECT `Type` FROM `_Columns` WHERE `Table` = ''{0}'' ORDER BY `Number`' -f $Name)))
          $View = $Db.OpenView(('SELECT * FROM `{0}`' -f $Name))
          try {
            $View.Execute()
            $Rows = @(while ($Record = $View.Fetch()) {
                try {
                  $Cells = @(for ($c = 1; $c -le $Record.FieldCount; $c++) {
                      if ($Record.IsNull($c)) { $null }
                      elseif (($Types[$c - 1] -band 0x0FFF) -eq 0x0900) {
                        $Payload = $Record.GetStream($c)
                        try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload)) }
                        finally { $Payload.Dispose() }
                      } elseif ($Types[$c - 1] -band 0x0800) { $Record.GetString($c) }
                      else { $Record.GetInteger($c) }
                    })
                  ConvertTo-Json -InputObject $Cells -Compress
                } finally { $Record.Dispose() }
              })
            $Data[$Name] = @($Rows | Sort-Object -CaseSensitive)
          } finally { $View.Dispose() }
        }
        [ordered]@{ Tables = $Names; Columns = $Columns; Rows = $Data } | ConvertTo-Json -Depth 7 -Compress
      } finally { $Db.Dispose() }
    }

    function Read-SchemaPreservedHash ($Path, [switch]$DropBinary) {
      $InputStream = [IO.File]::OpenRead($Path)
      try {
        foreach ($Name in 'Payload', ([char]5 + 'SummaryInformation'), $(if (!$DropBinary) { 'Binary.existing' })) {
          if (!$Name) { continue }
          $Output = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
          $null = Export-MsiStream -Stream $InputStream -Name $Name -DestinationPath $Output
          (Get-FileHash -LiteralPath $Output).Hash
        }
      } finally { $InputStream.Dispose() }
    }

    function Assert-SchemaWriteFailure ($Schema, $Expected, $Changes = @()) {
      $Hash = (Get-FileHash -LiteralPath $Source).Hash
      { Copy-MsiWithSchemaChanges -Path $Source -DestinationPath $Destination -SchemaChange $Schema -Change $Changes } | Should -Throw $Expected
      $Destination | Should -Not -Exist
      @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
      (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
    }
  }

  BeforeEach {
    $CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $CaseDirectory -ItemType Directory
    $Source = Join-Path $CaseDirectory 'base[1].msi'
    $Destination = Join-Path $CaseDirectory 'result[1].msi'
    $Native = Join-Path $CaseDirectory 'native.msi'
    New-TestTransformDatabase $Source
    [IO.File]::Copy($Source, $Native)
  }

  It 'matches native DTF for <Scenario> including every catalog row and typed cell' -ForEach @(
    @{ Scenario = 'CreateEmpty' }, @{ Scenario = 'CreateValues' }, @{ Scenario = 'CreateBinaryEmpty' },
    @{ Scenario = 'CreateBinaryNull' }, @{ Scenario = 'DropScalar' }, @{ Scenario = 'DropBinary' },
    @{ Scenario = 'AppendMany' }, @{ Scenario = 'AppendObject' }, @{ Scenario = 'Combined' },
    @{ Scenario = 'CreateComposite' }
  ) {
    $Schema = [Collections.Generic.List[Collections.IDictionary]]::new()
    $Changes = [Collections.Generic.List[Collections.IDictionary]]::new()
    if ($Scenario -cin 'CreateEmpty', 'CreateValues', 'Combined') {
      $Schema.Add(@{ Table = 'Extra'; Operation = 'Create'; Columns = @(
            @{ Name = 'Id'; StorageType = 'Int16'; Nullable = $false; PrimaryKey = $true },
            @{ Name = 'Count'; StorageType = 'Int32' }, @{ Name = 'Label'; StorageType = 'String'; Width = 20 },
            @{ Name = 'Text'; StorageType = 'String'; Localizable = $true }
          ) 
        })
      if ($Scenario -ne 'CreateEmpty') { $Changes.Add(@{ Table = 'Extra'; Operation = 'Insert'; Values = @{ Id = -7; Count = -70000; Label = 'shared'; Text = 'unbounded text' } }) }
    }
    if ($Scenario -cin 'CreateBinaryEmpty', 'CreateBinaryNull') {
      $Schema.Add(@{ Table = 'Extra'; Operation = 'Create'; Columns = @(
            @{ Name = 'Id'; StorageType = 'Int16'; Nullable = $false; PrimaryKey = $true }, @{ Name = 'Data'; StorageType = 'Binary' }
          ) 
        })
      if ($Scenario -eq 'CreateBinaryNull') { $Changes.Add(@{ Table = 'Extra'; Operation = 'Insert'; Values = @{ Id = 1 } }) }
    }
    if ($Scenario -cin 'DropScalar', 'Combined') { $Schema.Add(@{ Table = 'Sample'; Operation = 'Drop' }) }
    if ($Scenario -eq 'DropBinary') { $Schema.Add(@{ Table = 'Binary'; Operation = 'Drop' }) }
    if ($Scenario -cin 'AppendMany', 'Combined') {
      $Schema.Add(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(
            @{ Name = 'Small'; StorageType = 'Int16' }, @{ Name = 'Large'; StorageType = 'Int32' },
            @{ Name = 'Text'; StorageType = 'String'; Width = 0 }, @{ Name = 'Localized'; StorageType = 'String'; Width = 30; Localizable = $true }
          ) 
        })
      $Changes.Add(@{ Table = 'Zulu'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Small = -9; Large = 123456; Text = 'zero-width text'; Localized = 'shared' } })
    }
    if ($Scenario -eq 'AppendObject') {
      $Schema.Add(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Data'; StorageType = 'Binary' }, @{ Name = 'Text'; StorageType = 'String' }) })
      $Changes.Add(@{ Table = 'Zulu'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Text = 'shared' } })
    }
    if ($Scenario -eq 'CreateComposite') {
      $Columns = @(@{ Name = 'Id'; StorageType = 'Int16'; PrimaryKey = $true; Nullable = $false }, @{ Name = 'Group'; StorageType = 'String'; Width = 12; PrimaryKey = $true })
      $Schema.Add(@{ Table = 'Extra'; Operation = 'Create'; Columns = $Columns })
      $Changes.Add(@{ Table = 'Extra'; Operation = 'Insert'; Values = @{ Id = 1; Group = $null } })
    }
    Edit-TestTransformDatabase $Native {
      param($Db)
      if ($Scenario -cin 'CreateEmpty', 'CreateValues', 'Combined') {
        $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Count` LONG, `Label` CHAR(20), `Text` CHAR(0) LOCALIZABLE PRIMARY KEY `Id`)')
        if ($Scenario -ne 'CreateEmpty') { $Db.Execute('INSERT INTO `Extra` (`Id`, `Count`, `Label`, `Text`) VALUES (-7, -70000, ''shared'', ''unbounded text'')') }
      }
      if ($Scenario -cin 'CreateBinaryEmpty', 'CreateBinaryNull') {
        $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Data` OBJECT PRIMARY KEY `Id`)')
        if ($Scenario -eq 'CreateBinaryNull') { $Db.Execute('INSERT INTO `Extra` (`Id`) VALUES (1)') }
      }
      if ($Scenario -cin 'DropScalar', 'Combined') { $Db.Execute('DROP TABLE `Sample`') }
      if ($Scenario -eq 'DropBinary') { $Db.Execute('DROP TABLE `Binary`') }
      if ($Scenario -cin 'AppendMany', 'Combined') {
        foreach ($Sql in 'ALTER TABLE `Zulu` ADD `Small` SHORT', 'ALTER TABLE `Zulu` ADD `Large` LONG', 'ALTER TABLE `Zulu` ADD `Text` CHAR(0)', 'ALTER TABLE `Zulu` ADD `Localized` CHAR(30) LOCALIZABLE') { $Db.Execute($Sql) }
        $Db.Execute('UPDATE `Zulu` SET `Small` = -9, `Large` = 123456, `Text` = ''zero-width text'', `Localized` = ''shared'' WHERE `Id` = 1')
      }
      if ($Scenario -eq 'AppendObject') {
        $Db.Execute('ALTER TABLE `Zulu` ADD `Data` OBJECT')
        $Db.Execute('ALTER TABLE `Zulu` ADD `Text` CHAR(0)')
        $Db.Execute('UPDATE `Zulu` SET `Text` = ''shared'' WHERE `Id` = 1')
      }
      if ($Scenario -eq 'CreateComposite') {
        $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Group` CHAR(12) PRIMARY KEY `Id`, `Group`)')
        $Db.Execute('INSERT INTO `Extra` (`Id`) VALUES (1)')
      }
    }
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Results = @(Copy-MsiWithSchemaChanges -Path $Source -DestinationPath $Destination -SchemaChange $Schema.ToArray() -Change $Changes.ToArray() -WarningVariable Notice -WarningAction SilentlyContinue)
    $Results | Should -HaveCount 1
    $Results[0].DestinationPath | Should -BeExactly $Destination
    "$Notice" | Should -Match 'unsigned'
    (Read-SchemaWriteEvidence $Destination) | Should -BeExactly (Read-SchemaWriteEvidence $Native)
    (Read-SchemaPreservedHash $Destination -DropBinary:($Scenario -eq 'DropBinary')) -join ',' | Should -BeExactly ((Read-SchemaPreservedHash $Source -DropBinary:($Scenario -eq 'DropBinary')) -join ',')
    $InputStream = [IO.File]::OpenRead($Destination)
    try {
      $Catalog = Get-MsiTableCatalog -Stream $InputStream
      $Catalog.Status | Should -BeExactly Complete -Because $Catalog.Diagnostic
      (Get-MsiTableData -Stream $InputStream -Table $Catalog.Tables.Name).Status | Should -BeExactly Complete
      if ($Scenario -eq 'DropBinary') {
        $Absent = Join-Path $CaseDirectory absent.bin
        Export-MsiStream -Stream $InputStream -Name 'Binary.existing' -DestinationPath $Absent -AllowMissing | Should -BeNullOrEmpty
        $Absent | Should -Not -Exist
      }
    } finally { $InputStream.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'rejects <Case> without publishing any partial schema' -ForEach @(
    @{ Case = 'system table'; Schema = @(@{ Table = '_Tables'; Operation = 'Drop' }); Why = '*non-system*' },
    @{ Case = 'two DDL operations on one table'; Schema = @(@{ Table = 'Zulu'; Operation = 'Drop' }, @{ Table = 'Zulu'; Operation = 'Drop' }); Why = '*one schema change per table*' },
    @{ Case = 'creating an existing table'; Schema = @(@{ Table = 'Zulu'; Operation = 'Create'; Columns = @(@{ Name = 'Id'; StorageType = 'Int16'; PrimaryKey = $true }) }); Why = '*Create requires*' },
    @{ Case = 'appending a required column'; Schema = @(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Added'; StorageType = 'String'; Nullable = $false }) }); Why = '*nullable non-key*' },
    @{ Case = 'appending a key'; Schema = @(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Added'; StorageType = 'String'; PrimaryKey = $true }) }); Why = '*nullable non-key*' },
    @{ Case = 'duplicate column'; Schema = @(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Id'; StorageType = 'String' }) }); Why = '*unique nonempty column names*' },
    @{ Case = 'invalid width'; Schema = @(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Added'; StorageType = 'String'; Width = 256 }) }); Why = '*only strings accept*' },
    @{ Case = 'non-Boolean option'; Schema = @(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Added'; StorageType = 'String'; Nullable = 'false' }) }); Why = '*must be Boolean*' },
    @{ Case = 'unknown schema field'; Schema = @(@{ Table = 'Zulu'; Operation = 'Drop'; Wrong = 1 }); Why = '*Unknown schema-change field*' },
    @{ Case = 'unknown column type'; Schema = @(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Added'; StorageType = 'Integer' }) }); Why = '*Use Int16*' },
    @{ Case = 'dropping an absent table'; Schema = @(@{ Table = 'Absent'; Operation = 'Drop' }); Why = '*Drop requires*' },
    @{ Case = 'a table with no key'; Schema = @(@{ Table = 'Extra'; Operation = 'Create'; Columns = @(@{ Name = 'Id'; StorageType = 'Int16' }) }); Why = '*requires a primary key*' },
    @{ Case = 'two binary columns'; Schema = @(@{ Table = 'Binary'; Operation = 'Append'; Columns = @(@{ Name = 'Other'; StorageType = 'Binary' }) }); Why = '*one non-key binary*' }
  ) {
    Assert-SchemaWriteFailure $Schema $Why
  }

  It 'rejects row changes against a dropped table and late row errors atomically' {
    Assert-SchemaWriteFailure -Schema @(@{ Table = 'Zulu'; Operation = 'Drop' }) -Expected '*cannot target a dropped table*' -Changes @(@{ Table = 'Zulu'; Operation = 'Delete'; Key = @{ Id = 1 } })
    $Schema = @(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Extra'; StorageType = 'Int32' }) })
    Assert-SchemaWriteFailure -Schema $Schema -Expected '*integral value*' -Changes @(@{ Table = 'Zulu'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Extra = 'wrong' } })
  }

  It 'rejects more than 32 columns and more than 512 changed tables' {
    $Columns = @(@{ Name = 'Id'; StorageType = 'Int16'; PrimaryKey = $true }) + @(1..32 | ForEach-Object { @{ Name = "C$_"; StorageType = 'Int16' } })
    Assert-SchemaWriteFailure @(@{ Table = 'Extra'; Operation = 'Create'; Columns = $Columns }) '*1 through 32 columns*'
    $Changes = @(1..513 | ForEach-Object { @{ Table = "T$_"; Operation = 'Delete'; Key = @{ Id = 1 } } })
    Assert-SchemaWriteFailure -Schema @(@{ Table = 'Zulu'; Operation = 'Drop' }) -Expected '*changed-table limit*' -Changes $Changes
  }

  It 'accepts typed managed DTOs without mutating the declarations' {
    $Column = [Dumplings.WindowsInstaller.Partial.MsiColumnDefinition]@{ Name = 'Text'; StorageType = 'String' }
    $Schema = [Dumplings.WindowsInstaller.Partial.MsiSchemaChange]@{ Table = 'Zulu'; Operation = 'Append'; Columns = @($Column) }
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplySchemaChanges($Source, $Destination, @($Schema), $null)
    $Result.DestinationPath | Should -BeExactly $Destination
    $Schema.Columns.Count | Should -Be 1
    $Column.Width | Should -Be 0
    $Column.Nullable | Should -BeTrue
    $Column.PrimaryKey | Should -BeFalse
    Edit-TestTransformDatabase $Native { param($Db) $Db.Execute('ALTER TABLE `Zulu` ADD `Text` CHAR(0)') }
    (Read-SchemaWriteEvidence $Destination) | Should -BeExactly (Read-SchemaWriteEvidence $Native)
  }

  It 'resolves relative literal paths, honors WhatIf, and refuses an existing destination' {
    $Schema = @(@{ Table = 'Zulu'; Operation = 'Append'; Columns = @(@{ Name = 'Extra'; StorageType = 'Int32' }) })
    Push-Location -LiteralPath $CaseDirectory
    try {
      @(Copy-MsiWithSchemaChanges './base[1].msi' -DestinationPath './result[1].msi' -SchemaChange $Schema -WhatIf) | Should -HaveCount 0
      $Destination | Should -Not -Exist
      $null = Copy-MsiWithSchemaChanges './base[1].msi' -DestinationPath './result[1].msi' -SchemaChange $Schema -WarningAction SilentlyContinue
    } finally { Pop-Location }
    $Hash = (Get-FileHash -LiteralPath $Destination).Hash
    { Copy-MsiWithSchemaChanges $Source -DestinationPath $Destination -SchemaChange $Schema } | Should -Throw '*destination already exists*'
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly $Hash
  }

  It 'removes temporary output after a late atomic move failure' {
    $Schema = @(@{ Table = 'Zulu'; Operation = 'Drop' })
    $BadDestination = Join-Path $CaseDirectory (('x' * 300) + '.msi')
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Failure = $null
    try { $null = Copy-MsiWithSchemaChanges $Source -DestinationPath $BadDestination -SchemaChange $Schema } catch { $Failure = $_ }
    $Failure | Should -Not -BeNullOrEmpty
    $Failure.Exception.InnerException.StackTrace | Should -Match '(FileSystem.MoveFile|File.Move)'
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'rejects destructive changes to a cross-table shared binary stream but permits scalar edits' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      Add-TestTransformBinaryRow $Db 'existing.a'
      $Db.Execute('CREATE TABLE `Binary.existing` (`Name` CHAR(24) NOT NULL, `Data` OBJECT PRIMARY KEY `Name`)')
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
      $Bytes = [IO.MemoryStream]::new([byte[]]@(17, 27, 0, 9), $false)
      try {
        $Record.SetStream(1, $Bytes)
        $Db.Execute('INSERT INTO `Binary.existing` (`Name`, `Data`) VALUES (''a'', ?)', $Record)
      } finally { $Record.Dispose(); $Bytes.Dispose() }
    }
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    { Copy-MsiWithSchemaChanges $Source -DestinationPath $Destination -SchemaChange @(@{ Table = 'Binary'; Operation = 'Drop' }) } | Should -Throw '*Ambiguous*'
    { Copy-MsiWithDeletedRow $Source -DestinationPath $Destination -Table Binary -Key @{ Name = 'existing.a' } } | Should -Throw '*Ambiguous*'
    { Copy-MsiWithBinaryCellEdit $Source -DestinationPath $Destination -Table 'Binary.existing' -Key @{ Name = 'a' } -Column Data -Clear } | Should -Throw '*Ambiguous*'
    $Destination | Should -Not -Exist
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
    $null = Copy-MsiWithStringCellEdit $Source -DestinationPath $Destination -Table Binary -Key @{ Name = 'existing.a' } -Column Label -Value 'safe' -WarningAction SilentlyContinue
    $InputStream = [IO.File]::OpenRead($Destination)
    try {
      $Export = Join-Path $CaseDirectory shared.bin
      $null = Export-MsiStream -Stream $InputStream -Name 'Binary.existing.a' -DestinationPath $Export
      [Convert]::ToHexString([IO.File]::ReadAllBytes($Export)) | Should -BeExactly '111B0009'
    } finally { $InputStream.Dispose() }
  }
}
