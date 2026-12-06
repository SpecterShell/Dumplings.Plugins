#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiNativeEvidence.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
  function Read-NativeTransformView ($BasePath, $TransformPath) {
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($BasePath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Db.ViewTransform($TransformPath)
      $View = $Db.OpenView('SELECT * FROM `_TransformView`')
      try {
        $View.Execute()
        $Rows = @(while ($Record = $View.Fetch()) {
            try {
              $Value = [ordered]@{}
              $c = 0
              foreach ($Name in 'Table', 'Column', 'Row', 'Data', 'Current') { $c++; $Value[$Name] = if ($Record.IsNull($c)) { $null } else { $Record.GetString($c) } }
              $Value | ConvertTo-Json -Compress
            } finally { $Record.Dispose() }
          })
        $Rows | Sort-Object -CaseSensitive
      } finally { $View.Dispose() }
    } finally { $Db.Dispose() }
  }
  function Assert-TransformView ($BasePath, $TransformPath) {
    $Result = Get-MsiTransformView -Path $BasePath -TransformPath $TransformPath
    $Result.TransformsApplied | Should -BeFalse
    $Actual = @($Result.Rows | ForEach-Object { $_ | Select-Object Table, Column, Row, Data, Current | ConvertTo-Json -Compress } | Sort-Object -CaseSensitive)
    $Expected = @(Read-NativeTransformView $BasePath $TransformPath)
    ($Actual -join "`n") | Should -BeExactly ($Expected -join "`n")
  }
  function Assert-GeneratedTransform {
    $Before = (Get-FileHash -LiteralPath $Source).Hash
    $ChangedBefore = (Get-FileHash -LiteralPath $Changed).Hash
    $Result = New-MsiTransform -BasePath $Source -UpdatedPath $Changed -DestinationPath $Mst
    $Result.HasChanges | Should -BeTrue
    Assert-TransformView $Source $Mst
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.IsTransformValid($Mst) | Should -BeTrue; $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Managed -TransformPath $Mst -WarningAction SilentlyContinue
    $Expected = Read-TestMsiDatabaseEvidence $Changed -OmitSummaryHash
    (Read-TestMsiDatabaseEvidence $Native -OmitSummaryHash) | Should -BeExactly $Expected
    (Read-TestMsiDatabaseEvidence $Managed -OmitSummaryHash) | Should -BeExactly $Expected
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
    (Get-FileHash -LiteralPath $Changed).Hash | Should -BeExactly $ChangedBefore
  }
}

Describe 'Managed MST generation' -Tag Unit, NativeOracle, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $Folder = (New-Item -Path $TestDrive -Name ([guid]::NewGuid().ToString('N')) -ItemType Directory).FullName
    $Source = Join-Path $Folder 'base[1].msi'
    $Changed = Join-Path $Folder updated.msi
    $Mst = Join-Path $Folder generated.mst
    $Native = Join-Path $Folder native.msi
    $Managed = Join-Path $Folder managed.msi
    New-TestTransformDatabase $Source
    [IO.File]::Copy($Source, $Changed)
  }

  AfterEach {
    @(Get-ChildItem -LiteralPath $Folder -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'generates native-applicable scalar inserts, deletes, updates and nulls' {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('UPDATE `Sample` SET `Count` = -4, `Score` = 2147483647, `Label` = NULL WHERE `Code` = ''edit'' AND `Sequence` = 7')
      $Db.Execute('DELETE FROM `Sample` WHERE `Code` = ''drop''')
      $Db.Execute('INSERT INTO `Sample` (`Code`, `Sequence`, `Label`) VALUES (''add'', -2, ''new'')')
      $Db.Execute('UPDATE `Property` SET `Value` = ''1.0.1'' WHERE `Property` = ''ProductVersion''')
    }
    Assert-GeneratedTransform
  }

  It 'generates table creation, removal and appended columns' {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('DROP TABLE `Zulu`')
      $Db.Execute('ALTER TABLE `Sample` ADD `Extra` CHAR(64)')
      $Db.Execute('UPDATE `Sample` SET `Extra` = ''added'' WHERE `Code` = ''edit''')
      $Db.Execute('CREATE TABLE `NewTable` (`Id` LONG NOT NULL, `Text` CHAR(64) PRIMARY KEY `Id`)')
      $Db.Execute('INSERT INTO `NewTable` (`Id`, `Text`) VALUES (123456, ''new row'')')
    }
    Assert-GeneratedTransform
  }

  It 'generates binary replacement, insertion and deletion' {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('DELETE FROM `Binary` WHERE `Name` = ''existing''')
      Add-TestTransformBinaryRow $Db 'new' ([byte[]]@(91, 92, 93))
    }
    Assert-GeneratedTransform
  }

  It 'generates a changed binary with an unchanged key' {
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('DELETE FROM `Binary` WHERE `Name` = ''existing''')
      Add-TestTransformBinaryRow $Db 'existing' ([byte[]]@(31, 32, 33))
    }
    Assert-GeneratedTransform
  }

  It 'preserves nullable composite keys' {
    Add-TestNullableTransformTable $Source
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Nullable` SET `Label` = ''changed'' WHERE `Group` IS NULL AND `Id` = 1 AND `Kind` IS NULL') }
    Assert-GeneratedTransform
  }

  It 'expresses a change beyond the masked-column range as a row replacement' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Fields = (1..17 | ForEach-Object { '`C' + $_ + '` SHORT' }) -join ', '
      $Db.Execute(('CREATE TABLE `Wide` (`Id` SHORT NOT NULL, {0} PRIMARY KEY `Id`)' -f $Fields))
      $Db.Execute('INSERT INTO `Wide` (`Id`, `C17`) VALUES (1, 17)')
    }
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Wide` SET `C17` = 18 WHERE `Id` = 1') }
    Assert-GeneratedTransform
  }

  It 'does not create an MST for identical data or summary-only changes' {
    (New-MsiTransform -BasePath $Source -UpdatedPath $Changed -DestinationPath $Mst).HasChanges | Should -BeFalse
    $Mst | Should -Not -Exist
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Changed, $true)
    try { $Summary.Title = 'Summary is outside the MST'; $Summary.Persist() } finally { $Summary.Dispose() }
    (New-MsiTransform -BasePath $Source -UpdatedPath $Changed -DestinationPath $Mst).HasChanges | Should -BeFalse
    $Mst | Should -Not -Exist
  }

  It 'creates a transform without inventing an absent UpgradeCode' {
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute('DELETE FROM `Property` WHERE `Property` = ''UpgradeCode''') }
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Zulu` SET `Caption` = ''changed'' WHERE `Id` = 1') }
    Assert-GeneratedTransform
  }

  It 'generates native-applicable text in code page <Page>' -ForEach @(@{Page = 932; Text = -join ([char[]]@(0x65e5, 0x672c, 0x8a9e)) }, @{Page = 65001; Text = -join ([char[]]@(0x65e5, 0x672c, 0x8a9e)) }) {
    [IO.File]::Delete($Source)
    New-TestTransformDatabase $Source -CodePage $Page
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute(('UPDATE `Zulu` SET `Caption` = ''{0}'' WHERE `Id` = 1' -f $Text)) }
    Assert-GeneratedTransform
  }

  It 'generates extended-length transform strings' {
    $Text = 'e' * 70000
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
      try { $Record[1] = $Text; $Db.Execute('UPDATE `Property` SET `Value` = ? WHERE `Property` = ''ProductName''', $Record) }
      finally { $Record.Dispose() }
    }
    Assert-GeneratedTransform
  }

  It 'creates binary tables and payloads in one transform' {
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute('DROP TABLE `Binary`') }
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('CREATE TABLE `Blob` (`Name` CHAR(72) NOT NULL, `Data` OBJECT PRIMARY KEY `Name`)')
      $Payload = [IO.MemoryStream]::new([byte[]]@(1, 3, 5), $false)
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
      try { $Record[1] = 'added'; $Record.SetStream(2, $Payload); $Db.Execute('INSERT INTO `Blob` (`Name`, `Data`) VALUES (?, ?)', $Record) }
      finally { $Record.Dispose(); $Payload.Dispose() }
    }
    Assert-GeneratedTransform
  }

  It 'rejects changed code pages and fails applicability against the wrong product' {
    $Converted = Join-Path $Folder converted.msi
    $null = Copy-MsiWithCodePage $Changed -DestinationPath $Converted -CodePage 65001 -WarningAction SilentlyContinue
    { New-MsiTransform -BasePath $Source -UpdatedPath $Converted -DestinationPath $Mst } | Should -Throw '*code pages*'
    $Mst | Should -Not -Exist
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Zulu` SET `Caption` = ''changed'' WHERE `Id` = 1') }
    $null = New-MsiTransform -BasePath $Source -UpdatedPath $Changed -DestinationPath $Mst
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute('UPDATE `Property` SET `Value` = ''{78EFC5AD-8697-45CA-86ED-0EF944F3818B}'' WHERE `Property` = ''ProductCode''') }
    { Copy-MsiWithTransform $Source -DestinationPath $Managed -TransformPath $Mst -WarningAction SilentlyContinue } | Should -Throw '*Inapplicable*'
    $Managed | Should -Not -Exist
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Transact)
    # The low-level ApplyTransform API does not enforce summary applicability.
    # DTF's explicit summary check is the oracle for that separate condition.
    try { $Db.IsTransformValid($Mst) | Should -BeFalse }
    finally { $Db.Dispose() }
  }

  It 'rejects an opaque payload change rather than generating an incomplete transform' {
    $Payload = Join-Path $Folder changed.bin
    [IO.File]::WriteAllBytes($Payload, [byte[]]@(7, 8, 9))
    $Replacement = Join-Path $Folder replacement.msi
    $null = Copy-MsiWithStreamReplacement $Changed -DestinationPath $Replacement -Name Payload -ReplacementPath $Payload -WarningAction SilentlyContinue
    { New-MsiTransform -BasePath $Source -UpdatedPath $Replacement -DestinationPath $Mst } | Should -Throw '*opaque*'
    $Mst | Should -Not -Exist
  }

  It 'rejects existing column changes, as the native generator does' {
    $Replacement = Join-Path $Folder replacement.msi
    $null = Copy-MsiWithSchemaChanges $Changed -DestinationPath $Replacement -SchemaChange @{
      Table = 'Zulu'; Operation = 'Alter'; Columns = @(
        @{Name = 'Id'; StorageType = 'Int32'; Nullable = $false; PrimaryKey = $true }, @{Name = 'Caption'; StorageType = 'String'; Width = 64 }
      )
    } -WarningAction SilentlyContinue
    { New-MsiTransform -BasePath $Source -UpdatedPath $Replacement -DestinationPath $Mst } | Should -Throw '*existing column*'
    $Base = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    $Target = [Microsoft.Deployment.WindowsInstaller.Database]::new($Replacement, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { { $Target.GenerateTransform($Base, (Join-Path $Folder native.mst)) } | Should -Throw }
    finally { $Target.Dispose(); $Base.Dispose() }
    $Mst | Should -Not -Exist
  }

  It 'honors WhatIf and refuses overwrite' {
    New-MsiTransform -BasePath $Source -UpdatedPath $Changed -DestinationPath $Mst -WhatIf
    $Mst | Should -Not -Exist
    [IO.File]::WriteAllText($Mst, 'keep')
    { New-MsiTransform -BasePath $Source -UpdatedPath $Changed -DestinationPath $Mst } | Should -Throw '*exists*'
    [IO.File]::ReadAllText($Mst) | Should -BeExactly keep
  }

  It 'resolves relative literal paths independently of the CLR working directory' {
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Zulu` SET `Caption` = ''relative'' WHERE `Id` = 1') }
    Push-Location -LiteralPath $Folder
    try {
      $Result = New-MsiTransform -BasePath './base[1].msi' -UpdatedPath ./updated.msi -DestinationPath ./relative.mst
      $Result.HasChanges | Should -BeTrue
      (Get-MsiTransformView -Path './base[1].msi' -TransformPath ./relative.mst).Rows[0].Data | Should -BeExactly relative
    } finally { Pop-Location }
  }

  It 'rejects paths from non-filesystem providers before reading or writing' {
    { New-MsiTransform -BasePath Env:/PATH -UpdatedPath $Changed -DestinationPath $Mst -WhatIf } | Should -Throw '*FileSystem*'
    { Get-MsiTransformView -Path $Source -TransformPath Env:/PATH } | Should -Throw '*FileSystem*'
    { Get-MsiPatchSequence -Path $Source -PatchPath Env:/PATH } | Should -Throw '*FileSystem*'
    $Mst | Should -Not -Exist
  }

  It 'views native-generated schema, binary and nullable-key transforms without writes' {
    Add-TestNullableTransformTable $Source
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('UPDATE `Nullable` SET `Label` = ''changed'' WHERE `Group` IS NULL AND `Id` = 1 AND `Kind` IS NULL')
      $Db.Execute('ALTER TABLE `Zulu` ADD `Extra` LONG')
      $Db.Execute('UPDATE `Zulu` SET `Extra` = 123456 WHERE `Id` = 1')
      $Db.Execute('DELETE FROM `Binary` WHERE `Name` = ''existing''')
      Add-TestTransformBinaryRow $Db existing ([byte[]]@(5, 6, 7))
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    $Before = (Get-FileHash -LiteralPath $Source).Hash
    Assert-TransformView $Source $Mst
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
  }

  It 'generates a native-applicable three-byte transform string pool' {
    $Rows = [Dumplings.WindowsInstaller.Partial.MsiTableChange[]]::new(33000)
    for ($i = 0; $i -lt $Rows.Length; $i++) {
      $Rows[$i] = [Dumplings.WindowsInstaller.Partial.MsiTableChange]@{Table = 'Many'; Operation = 'Insert'; Values = @{Id = "k$i" } }
    }
    $Schema = [Dumplings.WindowsInstaller.Partial.MsiSchemaChange]@{Table = 'Many'; Operation = 'Create'; Columns = @(
        [Dumplings.WindowsInstaller.Partial.MsiColumnDefinition]@{Name = 'Id'; StorageType = 'String'; PrimaryKey = $true; Nullable = $false },
        [Dumplings.WindowsInstaller.Partial.MsiColumnDefinition]@{Name = 'Text'; StorageType = 'String' }
      )
    }
    $Large = Join-Path $Folder many.msi
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplySchemaChanges($Source, $Large, @($Schema), $Rows)
    for ($i = 0; $i -lt $Rows.Length; $i++) {
      $Rows[$i] = [Dumplings.WindowsInstaller.Partial.MsiTableChange]@{Table = 'Many'; Operation = 'Update'; Key = @{Id = "k$i" }; Values = @{Text = "v$i" } }
    }
    [IO.File]::Delete($Changed)
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyChanges($Large, $Changed, $Rows)
    $Result = New-MsiTransform -BasePath $Large -UpdatedPath $Changed -DestinationPath $Mst
    $Result.HasChanges | Should -BeTrue
    $Oracle = Join-Path $Folder native.mst
    New-TestStandaloneTransform $Large $Changed $Oracle
    $BaseStream = [IO.File]::OpenRead($Large)
    $Transform = [IO.File]::OpenRead($Oracle)
    try {
      $Catalog = Get-MsiTableCatalog $BaseStream
      $Read = Get-MsiTransformData $Transform -BaseSchema $Catalog.Tables -MaximumReadBytes 32MB
      $Read.Status | Should -BeExactly Complete -Because $Read.Diagnostic
      $Read.Tables[0].Rows.Count | Should -Be 33000
      $Read.Tables[0].Rows[32999].Values[1] | Should -BeExactly v32999
    } finally { $BaseStream.Dispose(); $Transform.Dispose() }
    Initialize-TestCompoundStorage
    # MSI table-name encoding packs pairs from the format's 64-character alphabet.
    $EncodedPool = ConvertTo-TestMsiTableDataStreamName '_StringPool' $true
    $Bytes = [Dumplings.Tests.CompoundStorage]::ReadRootBytes($Mst, $EncodedPool)
    ([BitConverter]::ToUInt32($Bytes, 0) -band 0x80000000u) | Should -Not -Be 0
    [IO.File]::Copy($Large, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.IsTransformValid($Mst) | Should -BeTrue; $Db.ApplyTransform($Mst, 'None') }
    $null = Copy-MsiWithTransform $Large -DestinationPath $Managed -TransformPath $Oracle -WarningAction SilentlyContinue
    $ManagedStream = [IO.File]::OpenRead($Managed)
    try {
      $Read = Get-MsiTableData $ManagedStream -Table Many -MaximumReadBytes 32MB
      $Read.Status | Should -BeExactly Complete -Because $Read.Diagnostic
      $Valid = $Read.Tables[0].Rows.Length -eq 33000
      foreach ($Row in $Read.Tables[0].Rows) { if ($Row[1] -cne ('v' + $Row[0].Substring(1))) { $Valid = $false; break } }
      $Valid | Should -BeTrue
    } finally { $ManagedStream.Dispose() }
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Native, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Values = @($Db.ExecuteQuery('SELECT `Id`, `Text` FROM `Many`'))
      $Values.Count | Should -Be 66000
      $Valid = $true
      for ($i = 0; $i -lt $Values.Count; $i += 2) { if ($Values[$i + 1] -cne ('v' + $Values[$i].Substring(1))) { $Valid = $false; break } }
      $Valid | Should -BeTrue
    } finally { $Db.Dispose() }
  }

  It 'compares unchanged opaque storages without unbounded qualified-path allocation' -ForEach @(@{Depth = 1 }, @{Depth = 160 }) {
    Initialize-TestCompoundStorage
    [Dumplings.Tests.CompoundStorage]::AddStorageChain($Source, $Depth)
    [IO.File]::Copy($Source, $Changed, $true)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Zulu` SET `Caption` = ''changed'' WHERE `Id` = 1') }
    if ($Depth -eq 1) { Assert-GeneratedTransform }
    else {
      $Before = (Get-FileHash -LiteralPath $Source).Hash
      { New-MsiTransform -BasePath $Source -UpdatedPath $Changed -DestinationPath $Mst } | Should -Throw '*storage paths exceed*'
      $Mst | Should -Not -Exist
      (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
    }
  }
}
