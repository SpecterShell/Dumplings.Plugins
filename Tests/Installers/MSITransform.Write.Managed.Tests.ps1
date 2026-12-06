#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Managed standalone MST application' -Tag WindowsOnly, NativeOracle -Skip:(-not $IsWindows) {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
    Initialize-TestCompoundStorage
    . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
    $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
    $Module = Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -PassThru -ErrorAction Stop
    & $Module { Initialize-MsiManagedReader }
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      Add-Type -Path (Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll') -ErrorAction Stop
    }

  }

  BeforeEach {
    $CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $CaseDirectory -ItemType Directory
    $Source = Join-Path $CaseDirectory 'base[1].msi'
    $Changed = Join-Path $CaseDirectory 'changed.msi'
    $Mst = Join-Path $CaseDirectory 'standalone[1].mst'
    $Destination = Join-Path $CaseDirectory 'destination[1].msi'
    New-TestTransformDatabase $Source
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('UPDATE `Sample` SET `Count` = NULL, `Score` = -70000 WHERE `Code` = ''edit'' AND `Sequence` = 7')
      $Db.Execute('DELETE FROM `Sample` WHERE `Code` = ''drop''')
      $Db.Execute('INSERT INTO `Sample` (`Code`, `Sequence`, `Count`, `Score`, `Label`) VALUES (''add'', -7, 32767, 90000, ''new'')')
      $Db.Execute('UPDATE `Zulu` SET `Caption` = ''new'' WHERE `Id` = 1')
    }
  }

  It 'matches native application for every affected row and preserves untouched streams' {
    New-TestStandaloneTransform $Source $Changed $Mst
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $MstHash = (Get-FileHash -LiteralPath $Mst).Hash
    $Native = Join-Path $CaseDirectory 'native.msi'
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }

    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyTransform($Source, $Destination, $Mst)
    $Result.DestinationPath | Should -BeExactly $Destination
    $Result.SignatureNotice | Should -Match 'unsigned'
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Native)
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Changed)
    (Read-TestPreservedStreams $Destination) | Should -BeExactly (Read-TestPreservedStreams $Source)

    $Stream = [IO.File]::OpenRead($Destination)
    try {
      $Result = Get-MsiTableData -Stream $Stream -Table Sample
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Edit = $Result.Tables[0].Rows.Where({ $_[0] -ceq 'edit' }, 'First')[0]
      $Edit[2] | Should -BeNullOrEmpty
      $Edit[3] | Should -Be -70000
      $Edit[4] | Should -BeExactly 'retained'
    } finally { $Stream.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (Get-FileHash -LiteralPath $Mst).Hash | Should -BeExactly $MstHash
  }

  It 'matches native MST application with explicit NULL composite keys and <Case>' -ForEach @(
    @{ Case = 'strict row handling'; Mode = 'None'; Conflicts = $false }
    @{ Case = 'all supported row suppressions'; Mode = 'AddExistingRow, DelMissingRow, UpdateMissingRow'; Conflicts = $true }
  ) {
    New-TestNullableTransform $Source $Changed $Mst $Mode
    $BaseStream = [IO.File]::OpenRead($Source)
    $MstStream = [IO.File]::OpenRead($Mst)
    try {
      $Catalog = Get-MsiTableCatalog -Stream $BaseStream
      $Decoded = Get-MsiTransformData -Stream $MstStream -BaseSchema $Catalog.Tables
      $Decoded.Status | Should -BeExactly 'Complete' -Because $Decoded.Diagnostic
      $Table = $Decoded.Tables.Where({ $_.Name -ceq 'Nullable' }, 'First')[0]
      $Table.Rows.Count | Should -Be 3
      $Table.Rows.Operation | Should -Contain 'Delete'
      $Table.Rows.Operation | Should -Contain 'Update'
      $Table.Rows.Operation | Should -Contain 'FullRow'
      foreach ($Row in $Table.Rows) {
        ($Row.PresentColumns -band 0x7) | Should -Be 0x7
        ($null -eq $Row.Values[0]) | Should -BeTrue
        ($null -eq $Row.Values[2]) | Should -BeTrue
      }
      $Update = $Table.Rows.Where({ $_.Operation -eq 'Update' }, 'First')[0]
      $Update.PresentColumns | Should -Be 0xF # Keys and Label are present; Score is omitted.
    } finally { $MstStream.Dispose(); $BaseStream.Dispose() }

    if ($Conflicts) {
      Edit-TestTransformDatabase $Source {
        param($Db)
        $Db.Execute('DELETE FROM `Nullable` WHERE `Group` IS NULL AND `Id` = 1 AND `Kind` IS NULL')
        $Db.Execute('DELETE FROM `Nullable` WHERE `Group` IS NULL AND `Id` = 2 AND `Kind` IS NULL')
        $Db.Execute('INSERT INTO `Nullable` (`Id`, `Label`, `Score`) VALUES (3, ''keep'', 17)')
      }
    }
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $MstHash = (Get-FileHash -LiteralPath $Mst).Hash
    $Native = Join-Path $CaseDirectory 'native-nullable.msi'
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, $Mode) }
    $null = Copy-MsiWithTransform -Path $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    $Actual = Read-TestTransformTables $Destination -IncludeNullable
    $Actual | Should -BeExactly (Read-TestTransformTables $Native -IncludeNullable)
    if (!$Conflicts) { $Actual | Should -BeExactly (Read-TestTransformTables $Changed -IncludeNullable) }
    (Read-TestPreservedStreams $Destination) | Should -BeExactly (Read-TestPreservedStreams $Source)
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (Get-FileHash -LiteralPath $Mst).Hash | Should -BeExactly $MstHash
  }

  It 'rejects a NULL key from the same MST when that base column is nonnullable' {
    New-TestNullableTransform $Source $Changed $Mst
    $Source = Join-Path $CaseDirectory 'nonnullable.msi'
    New-TestTransformDatabase $Source
    Add-TestNullableTransformTable $Source -RequireGroup
    Invoke-TestTransformFailure '*Malformed*null primary key in nonnullable column*Group*'
  }

  It 'rejects authored <Case> without changing either input' -ForEach @(
    @{ Case = 'code-page suppression'; Flags = 0x08230020; Expected = '*Unsupported MST error-suppression flags: 0x0020*' }
    @{ Case = 'transform view'; Flags = 0x08230100; Expected = '*Unsupported MST error-suppression flags: 0x0100*' }
    @{ Case = 'unknown suppression alongside supported flags'; Flags = 0x08234013; Expected = '*Unsupported MST error-suppression flags: 0x4000*' }
    @{ Case = 'platform validation'; Flags = 0x08270000; Expected = '*Indeterminate*Platform*Unsupported*' }
    @{ Case = 'unknown validation'; Flags = 0x48230000; Expected = '*Indeterminate*ValidationFlags*Unsupported*' }
  ) {
    New-TestStandaloneTransform $Source $Changed $Mst
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Mst, $true)
    try { $Summary.CharacterCount = $Flags; $Summary.Persist() }
    finally { $Summary.Dispose() }
    Invoke-TestTransformFailure $Expected
  }

  It 'matches native application when the MST suppresses <Case>' -ForEach @(
    @{ Case = 'existing-table conflicts without schema changes'; Policy = 'AddExistingTable' }
    @{ Case = 'missing-table conflicts without schema changes'; Policy = 'DelMissingTable' }
    @{ Case = 'an existing insert'; Policy = 'AddExistingRow'; Duplicate = $true }
    @{ Case = 'a missing delete'; Policy = 'DelMissingRow'; DeleteMissing = $true }
    @{ Case = 'a missing update'; Policy = 'UpdateMissingRow'; UpdateMissing = $true }
    @{ Case = 'all three conflicts'; Policy = 'AddExistingRow, DelMissingRow, UpdateMissingRow'; Duplicate = $true; DeleteMissing = $true; UpdateMissing = $true }
  ) {
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy $Policy
    Edit-TestTransformDatabase $Source {
      param($Db)
      if ($Duplicate) {
        $Db.Execute('INSERT INTO `Sample` (`Code`, `Sequence`, `Count`, `Score`, `Label`) VALUES (''add'', -7, 5, 11, ''keep'')')
      }
      if ($DeleteMissing) { $Db.Execute('DELETE FROM `Sample` WHERE `Code` = ''drop''') }
      if ($UpdateMissing) { $Db.Execute('DELETE FROM `Sample` WHERE `Code` = ''edit''') }
    }
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $MstHash = (Get-FileHash -LiteralPath $Mst).Hash
    $Native = Join-Path $CaseDirectory 'native-conflicts.msi'
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, $Policy) }
    $null = Copy-MsiWithTransform -Path $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Native)
    (Read-TestPreservedStreams $Destination) | Should -BeExactly (Read-TestPreservedStreams $Source)

    $Stream = [IO.File]::OpenRead($Destination)
    try {
      $Result = Get-MsiTableData -Stream $Stream -Table Sample, Zulu
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Sample = $Result.Tables[0]
      $Add = $Sample.Rows.Where({ $_[0] -ceq 'add' }, 'First')[0]
      $Add[2] | Should -Be ($Duplicate ? 5 : 32767)
      $Add[3] | Should -Be ($Duplicate ? 11 : 90000)
      $Add[4] | Should -BeExactly ($Duplicate ? 'keep' : 'new')
      $Sample.Rows.Where({ $_[0] -ceq 'drop' }) | Should -HaveCount 0
      $Sample.Rows.Where({ $_[0] -ceq 'edit' }) | Should -HaveCount ($UpdateMissing ? 0 : 1)
      $Result.Tables[1].GetValue(0, 'Caption') | Should -BeExactly 'new'
    } finally { $Stream.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (Get-FileHash -LiteralPath $Mst).Hash | Should -BeExactly $MstHash
  }

  It 'does not suppress a missing update when only missing deletes are suppressed' {
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy 'DelMissingRow'
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('DELETE FROM `Sample` WHERE `Code` = ''drop''')
      $Db.Execute('DELETE FROM `Zulu` WHERE `Id` = 1')
    }
    $Native = Join-Path $CaseDirectory 'native-unsuppressed-conflict.msi'
    [IO.File]::Copy($Source, $Native)
    { Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'DelMissingRow') } } | Should -Throw
    Invoke-TestTransformFailure '*row*primary key*'
  }

  It 'publishes an unchanged copy when every record is suppressed' {
    $Deleted = Join-Path $CaseDirectory 'deleted.msi'
    [IO.File]::Copy($Source, $Deleted)
    Edit-TestTransformDatabase $Deleted {
      param($Db)
      $Db.Execute('DELETE FROM `Sample` WHERE `Code` = ''drop''')
    }
    New-TestStandaloneTransform $Source $Deleted $Mst -ErrorPolicy 'DelMissingRow'
    $Hash = (Get-FileHash -LiteralPath $Deleted).Hash
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyTransform($Deleted, $Destination, $Mst)
    $Result.BytesWritten | Should -Be 0
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly $Hash
    (Get-FileHash -LiteralPath $Deleted).Hash | Should -BeExactly $Hash
  }

  It 'skips a missing update in a declared empty table under its authored policy' {
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy 'UpdateMissingRow'
    $Source = Join-Path $CaseDirectory 'empty-zulu-with-mask.msi'
    New-TestTransformDatabase $Source -EmptyZulu
    $Native = Join-Path $CaseDirectory 'native-empty-mask.msi'
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'UpdateMissingRow') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Native)
  }

  It 'rejects an MST without an authored summary rather than assuming zero flags' {
    New-TestStandaloneTransform $Source $Changed $Mst -WithoutSummary
    Invoke-TestTransformFailure '*Indeterminate*TransformSummary*Missing*'
  }

  It 'rejects a proven ProductCode mismatch' {
    New-TestStandaloneTransform $Source $Changed $Mst
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('UPDATE `Property` SET `Value` = ''{BA2AA104-4EB9-4A29-808C-C2DFA3697D41}'' WHERE `Property` = ''ProductCode''')
    }
    Invoke-TestTransformFailure '*Inapplicable*ProductCode*Mismatch*'
  }

  It 'rejects unsupported nonnullable column additions' {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('ALTER TABLE `Zulu` ADD `Required` CHAR(20) NOT NULL')
      $Db.Execute('UPDATE `Zulu` SET `Required` = ''filled''')
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    Invoke-TestTransformFailure '*nullable non-key column additions*'
  }

  It 'matches native binary <Operation> and preserves untouched scalar tables' -ForEach @(
    @{Operation = 'Insert' }, @{Operation = 'Replace' }, @{Operation = 'Delete' }, @{Operation = 'Label' }
  ) {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      switch ($Operation) {
        Insert { Add-TestTransformBinaryRow $Db 'newblob' }
        Replace {
          $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
          $Stream = [IO.MemoryStream]::new([byte[]]@(5, 0, 8, 9, 11))
          try { $Record.SetStream(1, $Stream); $Record.SetString(2, 'existing'); $Db.Execute('UPDATE `Binary` SET `Data` = ? WHERE `Name` = ?', $Record) }
          finally { $Record.Dispose(); $Stream.Dispose() }
        }
        Delete { $Db.Execute('DELETE FROM `Binary` WHERE `Name` = ''existing''') }
        Label { $Db.Execute('UPDATE `Binary` SET `Label` = ''new'' WHERE `Name` = ''existing''') }
      }
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $Native = Join-Path $CaseDirectory 'native.msi'
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestBinaryEvidence $Destination) | Should -BeExactly (Read-TestBinaryEvidence $Native)
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Native)
  }

  It 'rejects an unknown MST substorage before decoding row records' {
    $Fixture = New-TestMsiTableDataCompoundMember -Entries @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      @{ Name = 'Unknown'; Start = 0; Size = 0; LiteralName = $true }
    )
    ([guid]'000c1082-0000-0000-c000-000000000046').ToByteArray().CopyTo($Fixture.Bytes, $Fixture.RootClsidOffset)
    $Fixture.Bytes[$Fixture.SizeOffsets['Unknown'] - 120 + 66] = 1 # Directory object type: storage.
    [IO.File]::WriteAllBytes($Mst, $Fixture.Bytes)
    Invoke-TestTransformFailure '*compound substorages*'
  }

  It 'preserves binary payload bytes across the <Size>-byte storage boundary' -ForEach @(
    @{Size = 0 }, @{Size = 4095 }, @{Size = 4096 }, @{Size = 65537 }
  ) {
    $Bytes = [byte[]]::new($Size)
    [Random]::new(351).NextBytes($Bytes)
    Edit-TestTransformDatabase $Changed { param($Db) Add-TestTransformBinaryRow $Db newblob $Bytes }
    New-TestStandaloneTransform $Source $Changed $Mst
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestBinaryEvidence $Destination) | Should -BeExactly (Read-TestBinaryEvidence $Native)
  }

  It 'rejects a missing binary payload before creating output' {
    Edit-TestTransformDatabase $Changed { param($Db) Add-TestTransformBinaryRow $Db newblob }
    New-TestStandaloneTransform $Source $Changed $Mst
    [Dumplings.Tests.CompoundStorage]::RemoveRoot($Mst, (ConvertTo-TestMsiTableDataStreamName Binary.newblob $false))
    Invoke-TestTransformFailure '*missing or noncanonical payload stream*'
  }

  It 'rejects unclaimed transform payload streams' {
    New-TestStandaloneTransform $Source $Changed $Mst
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Mst, 'Unclaimed', 42)
    Invoke-TestTransformFailure '*unclaimed non-table streams*'
  }

  It 'rejects a different database code page without recoding the base' {
    New-TestStandaloneTransform $Source $Changed $Mst
    $Source = Join-Path $CaseDirectory 'japanese.msi'
    New-TestTransformDatabase $Source -CodePage 932
    Invoke-TestTransformFailure '*same transform and base MSI string-pool code page*'
  }

  It 'creates two absent table streams in one MST transaction' {
    $Source = Join-Path $CaseDirectory 'empty-tables.msi'
    New-TestTransformDatabase $Source -EmptyZulu
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `Second` (`Id` SHORT NOT NULL, `Label` CHAR(64) PRIMARY KEY `Id`)')
    }
    $Changed = Join-Path $CaseDirectory 'changed-empty-tables.msi'
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('INSERT INTO `Zulu` (`Id`, `Caption`) VALUES (7, ''new shared'')')
      $Db.Execute('INSERT INTO `Second` (`Id`, `Label`) VALUES (9, ''new shared'')')
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $Native = Join-Path $CaseDirectory 'native-created-tables.msi'
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Native)
    $Stream = [IO.File]::OpenRead($Destination)
    try {
      $Read = Get-MsiTableData $Stream -Table Zulu, Second
      $Read.Status | Should -BeExactly Complete -Because $Read.Diagnostic
      $Read.Tables[0].GetValue(0, 'Caption') | Should -BeExactly 'new shared'
      $Read.Tables[1].GetValue(0, 'Label') | Should -BeExactly 'new shared'
    } finally { $Stream.Dispose() }
    (Read-TestPreservedStreams $Destination) | Should -BeExactly (Read-TestPreservedStreams $Source)
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
  }

  It 'rejects a strict update to a row missing from a declared empty table' {
    New-TestStandaloneTransform $Source $Changed $Mst
    $Source = Join-Path $CaseDirectory 'empty-zulu.msi'
    New-TestTransformDatabase $Source -EmptyZulu
    Invoke-TestTransformFailure '*No row matches*'
  }

  It 'rolls back an early edit when a later table update does not match a target row' {
    New-TestStandaloneTransform $Source $Changed $Mst
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('DELETE FROM `Zulu` WHERE `Id` = 1')
    }
    Invoke-TestTransformFailure '*row*primary key*'
  }

  It 'treats full rows as inserts and rejects a duplicate key under the zero-error policy' {
    New-TestStandaloneTransform $Source $Changed $Mst
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('INSERT INTO `Sample` (`Code`, `Sequence`, `Label`) VALUES (''add'', -7, ''keep'')')
    }
    $Native = Join-Path $CaseDirectory 'duplicate-native.msi'
    [IO.File]::Copy($Source, $Native)
    { Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') } } | Should -Throw
    Invoke-TestTransformFailure '*already*primary key*'
  }

  It 'rejects incomplete compound input' {
    [IO.File]::WriteAllBytes($Mst, [Convert]::FromHexString('D0CF11E0A1B11AE1'))
    Invoke-TestTransformFailure '*CFB*'
  }

  It 'enforces the transform size bound before reading its compound structure' {
    $Store = [IO.File]::Create($Mst)
    try { $Store.SetLength(32MB + 1) }
    finally { $Store.Dispose() }
    Invoke-TestTransformFailure '*32 MiB write input limit*'
  }

  It 'does not accept a base database in place of a transform' {
    [IO.File]::Copy($Source, $Mst)
    Invoke-TestTransformFailure '*not a standalone MST*'
  }

  It 'rejects a patch compound root before examining rows' {
    New-TestStandaloneTransform $Source $Changed $Mst
    $Bytes = [IO.File]::ReadAllBytes($Mst)
    $DirectorySector = [BitConverter]::ToUInt32($Bytes, 48)
    $SectorSize = 1 -shl [BitConverter]::ToUInt16($Bytes, 30)
    $PatchClsid = [guid]'000c1086-0000-0000-c000-000000000046'
    $PatchClsid.ToByteArray().CopyTo($Bytes, ($DirectorySector + 1) * $SectorSize + 80)
    [IO.File]::WriteAllBytes($Mst, $Bytes)
    Invoke-TestTransformFailure '*not a standalone MST*'
  }

  It 'never overwrites an existing destination' {
    New-TestStandaloneTransform $Source $Changed $Mst
    [IO.File]::WriteAllText($Destination, 'keep')
    { [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyTransform($Source, $Destination, $Mst) } | Should -Throw '*already exists*'
    [IO.File]::ReadAllText($Destination) | Should -BeExactly 'keep'
  }

  It 'reports an existing destination through the facade without replacing it' -Tag Facade {
    New-TestStandaloneTransform $Source $Changed $Mst
    [IO.File]::WriteAllText($Destination, 'keep')
    { Copy-MsiWithTransform -Path $Source -DestinationPath $Destination -TransformPath $Mst -ErrorAction Stop } | Should -Throw '*already exists*'
    [IO.File]::ReadAllText($Destination) | Should -BeExactly 'keep'
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'resolves relative literal paths through the facade' -Tag Facade {
    New-TestStandaloneTransform $Source $Changed $Mst
    Push-Location -LiteralPath $CaseDirectory
    try {
      $Result = Copy-MsiWithTransform -Path './base[1].msi' -DestinationPath './destination[1].msi' -TransformPath './standalone[1].mst' -WarningAction SilentlyContinue -WarningVariable Notice
      $Result.DestinationPath | Should -BeExactly $Destination
      "$Notice" | Should -Match 'Treat the output MSI as unsigned'
      (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Changed)
    } finally { Pop-Location }
  }

  It 'honors WhatIf without producing an output or modifying either input' -Tag Facade {
    New-TestStandaloneTransform $Source $Changed $Mst
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $MstHash = (Get-FileHash -LiteralPath $Mst).Hash
    @(Copy-MsiWithTransform -Path $Source -DestinationPath $Destination -TransformPath $Mst -WhatIf) | Should -HaveCount 0
    $Destination | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (Get-FileHash -LiteralPath $Mst).Hash | Should -BeExactly $MstHash
  }

  It 'keeps the default MSI reader native and its sidecar inspection read-only' -Tag Facade {
    Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Installer.MSI.psd1') -ErrorAction Stop
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('UPDATE `Property` SET `Value` = ''Transformed fixture'' WHERE `Property` = ''ProductName''')
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $Family = New-MsiInProcessFamilyPlugin
    $Base = & $Family.Operations.Inspect $Source @{}
    $Base.DisplayName | Should -BeExactly 'Original fixture'
    $Overlay = & $Family.Operations.Inspect $Source @{ TransformPath = [WildcardPattern]::Escape($Mst) }
    $Overlay.DisplayName | Should -BeExactly 'Transformed fixture'
    $Destination | Should -Not -Exist
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
  }
}
