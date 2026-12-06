# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiStringPoolWriteFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiWideStringFixture.ps1')
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  & (Get-Module MSIPartial) { Initialize-MsiManagedReader }

  function Invoke-PoolPlan ($Fixture, [string[]]$Added, [int[]]$Removed = @()) {
    $Stream = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    try { Invoke-TestMsiStringPoolPlan $Stream $Added $Removed }
    finally { $Stream.Dispose() }
  }

  function Read-PoolRecord ([byte[]]$Pool, [int]$Id) {
    [BitConverter]::ToUInt16($Pool, $Id * 4), [BitConverter]::ToUInt16($Pool, $Id * 4 + 2)
  }
}

Describe 'Shared MSI write-pool lookup' {
  It 'keeps the first existing ID, holes, case-sensitive matches, and appended ID order' {
    $Fixture = New-TestMsiStringPoolMember 1252 @(
      [byte[]]@(0x61), [byte[]]@(), [byte[]]@(0x61), [byte[]]@(0x41)
    ) @(2, 0, 7, 1)
    $Plan = Invoke-PoolPlan $Fixture @('first new', 'A', 'a', 'first new', 'second new', 'a', $null)
    $Plan.AddedIds | Should -Be @(9, 8, 5, 9, 10, 5, 0)
    $Pool, $Data = foreach ($Patch in $Plan.Patches) { , $Patch.Bytes }
    (Read-PoolRecord $Pool 5) | Should -Be @(1, 4)
    (Read-PoolRecord $Pool 6) | Should -Be @(0, 0)
    (Read-PoolRecord $Pool 7) | Should -Be @(1, 7)
    (Read-PoolRecord $Pool 8) | Should -Be @(1, 2)
    (Read-PoolRecord $Pool 9) | Should -Be @(9, 2)
    (Read-PoolRecord $Pool 10) | Should -Be @(10, 1)
    [Text.Encoding]::ASCII.GetString($Data) | Should -BeExactly 'SampleOtherIdLabelaaAfirst newsecond new'
  }

  It 'reuses a multibyte alias before its canonical bytes even after a miss scans the entire pool' {
    # ISO-2022-JP accepts an explicit ASCII designation before A; its encoder omits it.
    $Fixture = New-TestMsiStringPoolMember 50220 @(
      [Convert]::FromHexString('1B284241'), [byte[]]@(0x41), [byte[]]@(0x61)
    ) @(1, 1, 2)
    $Plan = Invoke-PoolPlan $Fixture @('miss', 'A', 'a', 'A')
    $Plan.AddedIds | Should -Be @(8, 5, 7, 5)
    $Pool, $Data = foreach ($Patch in $Plan.Patches) { , $Patch.Bytes }
    (Read-PoolRecord $Pool 5) | Should -Be @(4, 3)
    (Read-PoolRecord $Pool 6) | Should -Be @(1, 1)
    (Read-PoolRecord $Pool 7) | Should -Be @(1, 3)
    [Convert]::ToHexString($Data, 18, 6) | Should -BeExactly '1B2842414161'
  }

  It 'does not inspect malformed CP932 records until a search reaches them' -ForEach @(
    @{ Bytes = [byte[]]@(0x82); Why = '*translate bytes*' }
    @{ Bytes = [byte[]]@(0); Why = '*contains a NUL*' }
  ) {
    $Fixture = New-TestMsiStringPoolMember 932 @([byte[]]@(0x61), $Bytes, [byte[]]@(0x62)) @(1, 1, 1)
    (Invoke-PoolPlan $Fixture @('a', 'Id', 'a')).AddedIds | Should -Be @(5, 3, 5)
    { Invoke-PoolPlan $Fixture @('a', 'b') } | Should -Throw -ExpectedMessage $Why
  }

  It 'uses raw byte equality for neutral and UTF-8 pools even if an unrelated record is undecodable' -ForEach @(
    @{ CodePage = 0; Added = 'a'; Rejected = 0x00E9; Encoded = '61' }
    @{ CodePage = 65001; Added = [string][char]0x00E9; Rejected = 0xD800; Encoded = 'C3A9' }
  ) {
    $Fixture = New-TestMsiStringPoolMember $CodePage @([byte[]]@(0xFF), [Convert]::FromHexString($Encoded)) @(1, 1)
    (Invoke-PoolPlan $Fixture @('new', $Added, $Added)).AddedIds | Should -Be @(7, 6, 6)
    { Invoke-PoolPlan $Fixture @('new', [string][char]$Rejected) } | Should -Throw -ExpectedMessage '*cannot be encoded*'
  }

  It 'rejects text that encodes but does not round-trip in ISO-2022-JP' {
    $Fixture = New-TestMsiStringPoolMember 50220 @([byte[]]@(0x61)) @(1)
    { Invoke-PoolPlan $Fixture @('new', [string][char]0xFF76) } | Should -Throw -ExpectedMessage '*cannot round-trip*'
  }

  It 'removes last-use bytes only after checking independent persistent tables' {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61), [byte[]]@(0x62), [byte[]]@(0x63)) @(1, 1, 1) -SampleId 5 -OtherId 6
    $Plan = Invoke-PoolPlan -Fixture $Fixture -Added @('d', 'c') -Removed @(5)
    $Plan.AddedIds | Should -Be @(8, 7)
    $Pool, $Data = foreach ($Patch in $Plan.Patches) { , $Patch.Bytes }
    (Read-PoolRecord $Pool 5) | Should -Be @(0, 0)
    (Read-PoolRecord $Pool 6) | Should -Be @(1, 1)
    (Read-PoolRecord $Pool 7) | Should -Be @(1, 2)
    [Text.Encoding]::ASCII.GetString($Data) | Should -BeExactly 'SampleOtherIdLabelbcd'

    $Broken = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61)) @(1) -SampleId 5 -OtherId 5
    { Invoke-PoolPlan -Fixture $Broken -Added @('d', 'd') -Removed @(5) } | Should -Throw -ExpectedMessage '*understates its use by persistent tables*'
  }

  It 'does not skip a first matching record with a zero or saturated count and recomputes its exact census' -ForEach @(
    @{ RefCount = 0 }
    @{ RefCount = 65535 }
  ) {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61), [byte[]]@(0x61)) @($RefCount, 1)
    $Plan = Invoke-PoolPlan $Fixture @('miss', 'a')
    $Plan.AddedIds | Should -Be @(7, 5)
    $Pool, $Data = foreach ($Patch in $Plan.Patches) { , $Patch.Bytes }
    (Read-PoolRecord $Pool 5) | Should -Be @(1, 1)
    (Read-PoolRecord $Pool 6) | Should -Be @(1, 1)
    (Read-PoolRecord $Pool 7) | Should -Be @(4, 1)
    [Text.Encoding]::ASCII.GetString($Data) | Should -BeExactly 'SampleOtherIdLabelaamiss'
  }

  It 'saturates an appended reference count at 0xFFFF without overflowing uint16' {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61)) @(1)
    $Added = [string[]]::new(65536)
    [Array]::Fill[string]($Added, 'new')
    $Plan = Invoke-PoolPlan $Fixture $Added
    $Plan.AddedIds[0] | Should -Be 6
    $Plan.AddedIds[65535] | Should -Be 6
    $Pool, $Data = foreach ($Patch in $Plan.Patches) { , $Patch.Bytes }
    (Read-PoolRecord $Pool 6) | Should -Be @(3, 65535)
    [Text.Encoding]::ASCII.GetString($Data) | Should -BeExactly 'SampleOtherIdLabelanew'
  }

  It 'emits no pool patches for a net-zero count, including a saturated reference' {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61), [byte[]]@(0x62)) @(65535, 2) -SampleId 5 -OtherId 6
    $Plan = Invoke-PoolPlan -Fixture $Fixture -Added @('b', 'a') -Removed @(5, 6)
    $Plan.AddedIds | Should -Be @(6, 5)
    $Plan.Patches.Count | Should -Be 0
  }

  It 'recomputes saturated and zero-ref entries across persistent tables including removal and repair' -ForEach @(
    @{ Case = 'saturated decremented to exact remaining count'; RefCount = 65535; SampleId = 5; OtherId = 5; Added = @('b'); Removed = @(5); ExpectedRecord = @(1, 1); ExpectedData = 'SampleOtherIdLabelab' }
    @{ Case = 'saturated decremented to zero removes bytes and leaves a hole'; RefCount = 65535; SampleId = 5; OtherId = 0; Added = @('b'); Removed = @(5); ExpectedRecord = @(0, 0); ExpectedData = 'SampleOtherIdLabelb' }
    @{ Case = 'saturated incremented with low actual refs repairs exact count'; RefCount = 65535; SampleId = 5; OtherId = 5; Added = @('a'); Removed = @(); ExpectedRecord = @(1, 3); ExpectedData = 'SampleOtherIdLabela' }
    @{ Case = 'zero-ref incoming computes exact count from source tables'; RefCount = 0; SampleId = 5; OtherId = 5; Added = @('a'); Removed = @(); ExpectedRecord = @(1, 3); ExpectedData = 'SampleOtherIdLabela' }
    @{ Case = 'zero-ref outgoing with remaining ref repairs exact count'; RefCount = 0; SampleId = 5; OtherId = 5; Added = @('b'); Removed = @(5); ExpectedRecord = @(1, 1); ExpectedData = 'SampleOtherIdLabelab' }
    @{ Case = 'zero-ref outgoing last use removes bytes and leaves a hole'; RefCount = 0; SampleId = 5; OtherId = 0; Added = @('b'); Removed = @(5); ExpectedRecord = @(0, 0); ExpectedData = 'SampleOtherIdLabelb' }
    @{ Case = 'zero-ref net-zero edit repairs exact count'; RefCount = 0; SampleId = 5; OtherId = 5; Added = @('a'); Removed = @(5); ExpectedRecord = @(1, 2); ExpectedData = 'SampleOtherIdLabela' }
  ) {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61)) @($RefCount) -SampleId $SampleId -OtherId $OtherId
    $Plan = Invoke-PoolPlan -Fixture $Fixture -Added $Added -Removed $Removed
    $Pool = $Plan.Patches[0].Bytes
    (Read-PoolRecord $Pool 5) | Should -Be $ExpectedRecord
    if ($Plan.Patches.Count -gt 1) {
      [Text.Encoding]::ASCII.GetString($Plan.Patches[1].Bytes) | Should -BeExactly $ExpectedData
    }
  }

  It 'rejects a removal exceeding actual persistent-table references during full census' -ForEach @(
    @{ RefCount = 0 }
    @{ RefCount = 65535 }
  ) {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61)) @($RefCount) -SampleId 5 -OtherId 0
    { Invoke-PoolPlan -Fixture $Fixture -Added @() -Removed @(5, 5) } | Should -Throw -ExpectedMessage '*understates its use*'
  }

  It 'allows an ordered batch to restore its original saturated ID without changing the file' {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61)) @(65535) -SampleId 5
    $Source = Join-Path $TestDrive 'restored-source.msi'
    $Destination = Join-Path $TestDrive 'restored-result.msi'
    [IO.File]::WriteAllBytes($Source, $Fixture.Bytes)
    $Changes = [Dumplings.WindowsInstaller.Partial.MsiTableChange[]]@(
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'new' } }
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'a' } }
    )
    $Write = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyChanges($Source, $Destination, $Changes)
    $Write.BytesWritten | Should -Be 0
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly (Get-FileHash -LiteralPath $Source).Hash
  }

  It 'handles saturated 65,536-reference pools across tables, re-saturating at 0xFFFF and de-saturating below 65,535' {
    $Columns = @(
      @('T1', 1, 'Id', 0x2104), @('T1', 2, 'Label', 0x1D00)
      @('T2', 1, 'Id', 0x2104), @('T2', 2, 'Label', 0x1D00)
    )
    $Names = @('T1', 'T2')
    $Catalog = New-TestMsiTableDataCatalog -Names $Names -ColumnRows $Columns -Strings ($Names + @('Id', 'Label', 'shared'))
    $SharedId = $Catalog.Ids['shared']
    Set-TestMsiTableDataUInt $Catalog.Pool (4 * $SharedId + 2) 65535 2

    $RowsPerTable = 32768
    function New-TableBytes([int]$Count, [int]$LabelId) {
      $Buf = [byte[]]::new($Count * 6)
      for ($r = 0; $r -lt $Count; $r++) {
        $IdVal = [uint32]($r + 1) -bxor 2147483648u
        Set-TestMsiTableDataUInt $Buf ($r * 4) $IdVal 4
        Set-TestMsiTableDataUInt $Buf ($Count * 4 + $r * 2) $LabelId 2
      }
      return , $Buf
    }
    $T1Bytes = New-TableBytes $RowsPerTable $SharedId
    $T2Bytes = New-TableBytes $RowsPerTable $SharedId

    $Source = Join-Path $TestDrive 'sat-65536-source.msi'
    $OutResatDec = Join-Path $TestDrive 'sat-65535.msi'
    $OutDesat = Join-Path $TestDrive 'sat-65534.msi'
    $OutResatInc = Join-Path $TestDrive 'sat-65537.msi'

    $BaseSeed = Join-Path $TestDrive 'sat-seed.msi'
    $null = New-MsiDatabase -DestinationPath $BaseSeed -CodePage 1252 -SchemaChange @(
      @{ Table = 'T1'; Operation = 'Create'; Columns = @(
          @{ Name = 'Id'; StorageType = 'Int32'; Nullable = $false; PrimaryKey = $true }
          @{ Name = 'Label'; StorageType = 'String'; Width = 0; Nullable = $true }
        ) }
      @{ Table = 'T2'; Operation = 'Create'; Columns = @(
          @{ Name = 'Id'; StorageType = 'Int32'; Nullable = $false; PrimaryKey = $true }
          @{ Name = 'Label'; StorageType = 'String'; Width = 0; Nullable = $true }
        ) }
    )
    # Build a clean valid CFB containing 32,768 rows per table (= 65,536 refs to 'shared') with pool refs=0xFFFF.
    $Asm = [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader].Assembly
    $WriterType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundWriter', $true)
    $EntryType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundWriter+Entry', $true)
    $ListType = [Collections.Generic.List`1].MakeGenericType($EntryType)
    $Entries = [Activator]::CreateInstance($ListType)
    $PoolType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiStringPool', $true)
    $TableNameMethod = $PoolType.GetMethod('TableName', [Reflection.BindingFlags]'Static,NonPublic')
    $RawMap = [ordered]@{
      '_StringPool' = $Catalog.Pool
      '_StringData' = $Catalog.StringData
      '_Tables'     = $Catalog.Tables
      '_Columns'    = $Catalog.Columns
      'T1'          = $T1Bytes
      'T2'          = $T2Bytes
    }
    $StreamsToDispose = [Collections.Generic.List[IO.Stream]]::new()
    try {
      foreach ($Pair in $RawMap.GetEnumerator()) {
        $Entry = [Activator]::CreateInstance($EntryType)
        $EntryType.GetField('Name', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($Entry, $TableNameMethod.Invoke($null, @($Pair.Key)))
        $Ms = [IO.MemoryStream]::new($Pair.Value, $false)
        $StreamsToDispose.Add($Ms)
        $EntryType.GetField('Payload', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($Entry, $Ms)
        $Entries.Add($Entry)
      }
      $MsiClsid = [guid]'000c1084-0000-0000-c000-000000000046'
      $null = $WriterType.GetMethod('WriteNew', [Reflection.BindingFlags]'Static,NonPublic').Invoke($null, [object[]]@([string]$Source, $MsiClsid, $Entries, 512, $null, $null, (1L -shl 30)))
    } finally {
      foreach ($S in $StreamsToDispose) { $S.Dispose() }
    }

    function Read-FilePoolRefs([string]$MsiPath, [int]$TargetId) {
      $Fs = [IO.File]::OpenRead($MsiPath)
      try {
        $Mt = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundMember', $true)
        $M = $Mt.GetConstructors([Reflection.BindingFlags]'Instance,NonPublic')[0].Invoke(@($Fs, 0L, $Fs.Length, 32MB))
        $null = $Mt.GetMethod('Open', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($M, @($true))
        $Sp = $TableNameMethod.Invoke($null, @('_StringPool'))
        $Streams = $Mt.GetMethod('FindStreams', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($M, @(, [string[]]@($Sp)))
        $PoolBytes = $Streams[$Sp].GetType().GetMethod('ReadAll', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($Streams[$Sp], @(2MB))
        return [BitConverter]::ToUInt16($PoolBytes, $TargetId * 4 + 2)
      } finally { $Fs.Dispose() }
    }

    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    (Read-FilePoolRefs $Source $SharedId) | Should -Be 65535

    # 65,536 - 1 = 65,535 -> stays saturated at 0xFFFF
    $null = Copy-MsiWithStringCellEdit -Path $Source -DestinationPath $OutResatDec -Table T1 -Key @{ Id = 1 } -Column Label -Value 'changed1' -WarningAction SilentlyContinue
    (Read-FilePoolRefs $OutResatDec $SharedId) | Should -Be 65535

    # 65,536 - 2 = 65,534 -> drops below saturation to exact 65,534
    $null = Copy-MsiWithTableChanges -Path $Source -DestinationPath $OutDesat -Change @(
      @{ Table = 'T1'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'changed1' } }
      @{ Table = 'T2'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'changed2' } }
    ) -WarningAction SilentlyContinue
    (Read-FilePoolRefs $OutDesat $SharedId) | Should -Be 65534

    # 65,536 + 1 = 65,537 -> stays re-saturated at 0xFFFF
    $null = Copy-MsiWithInsertedRow -Path $Source -DestinationPath $OutResatInc -Table T1 -Row @{ Id = 32769; Label = 'shared' } -WarningAction SilentlyContinue
    (Read-FilePoolRefs $OutResatInc $SharedId) | Should -Be 65535

    # Subsequent edit on OutDesat (exact 65,534 -> 65,535 -> 65,536) re-saturates cleanly
    $OutReSat = Join-Path $TestDrive 'sat-resat-again.msi'
    $null = Copy-MsiWithTableChanges -Path $OutDesat -DestinationPath $OutReSat -Change @(
      @{ Table = 'T1'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'shared' } }
      @{ Table = 'T2'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'shared' } }
    ) -WarningAction SilentlyContinue
    (Read-FilePoolRefs $OutReSat $SharedId) | Should -Be 65535

    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash

    if ($IsWindows) {
      if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
        $Assembly = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'
        $null = [Reflection.Assembly]::LoadFrom($Assembly)
      }
      foreach ($Check in @(
          @{ Path = $OutResatDec; T1First = 'changed1'; T2First = 'shared'; T1Count = 32768 }
          @{ Path = $OutDesat; T1First = 'changed1'; T2First = 'changed2'; T1Count = 32768 }
          @{ Path = $OutResatInc; T1First = 'shared'; T2First = 'shared'; T1Count = 32769 }
        )) {
        $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Check.Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
        try {
          $Db.ExecuteStringQuery('SELECT `Label` FROM `T1` WHERE `Id` = 1', [object[]]@()) | Should -BeExactly $Check.T1First
          $Db.ExecuteStringQuery('SELECT `Label` FROM `T2` WHERE `Id` = 1', [object[]]@()) | Should -BeExactly $Check.T2First
          $Db.ExecuteStringQuery('SELECT `Label` FROM `T1` WHERE `Id` = 32768', [object[]]@()) | Should -BeExactly 'shared'
          $Db.CountRows('T1') | Should -Be $Check.T1Count
        } finally { $Db.Dispose() }
      }
    }
  }

  It 'fails atomically during full census when persistent tables exceed the cell bound or contain corrupt streams' {
    $Asm = [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader].Assembly
    $WriterType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundWriter', $true)
    $EntryType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundWriter+Entry', $true)
    $ListType = [Collections.Generic.List`1].MakeGenericType($EntryType)
    $PoolType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiStringPool', $true)
    $TableNameMethod = $PoolType.GetMethod('TableName', [Reflection.BindingFlags]'Static,NonPublic')

    function Write-RawMsi([string]$TargetPath, [Collections.Specialized.OrderedDictionary]$RawMap) {
      $Entries = [Activator]::CreateInstance($ListType)
      $StreamsToDispose = [Collections.Generic.List[IO.Stream]]::new()
      try {
        foreach ($Pair in $RawMap.GetEnumerator()) {
          $Entry = [Activator]::CreateInstance($EntryType)
          $EntryType.GetField('Name', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($Entry, $TableNameMethod.Invoke($null, @($Pair.Key)))
          $Ms = [IO.MemoryStream]::new($Pair.Value, $false)
          $StreamsToDispose.Add($Ms)
          $EntryType.GetField('Payload', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($Entry, $Ms)
          $Entries.Add($Entry)
        }
        $MsiClsid = [guid]'000c1084-0000-0000-c000-000000000046'
        $null = $WriterType.GetMethod('WriteNew', [Reflection.BindingFlags]'Static,NonPublic').Invoke($null, @($TargetPath, $MsiClsid, $Entries, 512, $null, $null, (1L -shl 30)))
      } finally {
        foreach ($S in $StreamsToDispose) { $S.Dispose() }
      }
    }

    # Case 1: Over-limit cell budget (> 1,048,576 cells across two 32-col Int16 tables of 20,000 rows each = 1,280,000 cells)
    $OverCase = Join-Path $TestDrive 'census-overlimit'
    $null = New-Item -ItemType Directory -Path $OverCase
    $OverSource = Join-Path $OverCase 'source.msi'
    $OverDest = Join-Path $OverCase 'dest.msi'
    $Cols = [Collections.Generic.List[object]]::new()
    $Cols.Add(@('Sample', 1, 'Id', 0x2502))
    $Cols.Add(@('Sample', 2, 'Label', 0x1D00))
    $StrNames = [Collections.Generic.List[string]]@('Sample', 'WideA', 'WideB', 'Id', 'Label', 'sat')
    foreach ($Tbl in 'WideA', 'WideB') {
      for ($c = 1; $c -le 32; $c++) {
        $Cn = "C$c"
        if (-not $StrNames.Contains($Cn)) { $StrNames.Add($Cn) }
        $Cols.Add(@($Tbl, $c, $Cn, ($c -eq 1 ? 0x2502 : 0x1502)))
      }
    }
    $OverCat = New-TestMsiTableDataCatalog -Names @('Sample', 'WideA', 'WideB') -ColumnRows $Cols.ToArray() -Strings $StrNames.ToArray()
    $SatId = $OverCat.Ids['sat']
    Set-TestMsiTableDataUInt $OverCat.Pool (4 * $SatId + 2) 65535 2
    $SampleBytes = [byte[]]::new(4)
    Set-TestMsiTableDataUInt $SampleBytes 0 0x8001 2
    Set-TestMsiTableDataUInt $SampleBytes 2 $SatId 2
    # 20,000 rows * 32 Int16 columns = 1,280,000 bytes (<= 2 MiB) and 640,000 cells per table -> 1,280,000 > 1,048,576
    $WideBytes = [byte[]]::new(20000 * 64)
    Write-RawMsi $OverSource ([ordered]@{
        '_StringPool' = $OverCat.Pool
        '_StringData' = $OverCat.StringData
        '_Tables'     = $OverCat.Tables
        '_Columns'    = $OverCat.Columns
        'Sample'      = $SampleBytes
        'WideA'       = $WideBytes
        'WideB'       = $WideBytes
      })
    $OverHash = (Get-FileHash -LiteralPath $OverSource).Hash
    { Copy-MsiWithStringCellEdit -Path $OverSource -DestinationPath $OverDest -Table Sample -Key @{ Id = 1 } -Column Label -Value 'new' } |
      Should -Throw -ExpectedMessage '*cell limit*'
    Test-Path -LiteralPath $OverDest | Should -BeFalse
    @(Get-ChildItem -LiteralPath $OverCase -Force -Filter '.dumplings-msi-*.tmp').Count | Should -Be 0
    (Get-FileHash -LiteralPath $OverSource).Hash | Should -BeExactly $OverHash

    # Case 2: Corrupt untouched persistent table stream width during full census
    $CorruptCase = Join-Path $TestDrive 'census-corrupt'
    $null = New-Item -ItemType Directory -Path $CorruptCase
    $CorruptSource = Join-Path $CorruptCase 'source.msi'
    $CorruptDest = Join-Path $CorruptCase 'dest.msi'
    $CorruptCat = New-TestMsiTableDataCatalog -Names @('Sample', 'Broken') -ColumnRows @(
      @('Sample', 1, 'Id', 0x2502), @('Sample', 2, 'Label', 0x1D00)
      @('Broken', 1, 'Id', 0x2502), @('Broken', 2, 'Label', 0x1D00)
    ) -Strings @('Sample', 'Broken', 'Id', 'Label', 'sat')
    $CorruptSatId = $CorruptCat.Ids['sat']
    Set-TestMsiTableDataUInt $CorruptCat.Pool (4 * $CorruptSatId + 2) 65535 2
    $Sample2 = [byte[]]::new(4)
    Set-TestMsiTableDataUInt $Sample2 0 0x8001 2
    Set-TestMsiTableDataUInt $Sample2 2 $CorruptSatId 2
    Write-RawMsi $CorruptSource ([ordered]@{
        '_StringPool' = $CorruptCat.Pool
        '_StringData' = $CorruptCat.StringData
        '_Tables'     = $CorruptCat.Tables
        '_Columns'    = $CorruptCat.Columns
        'Sample'      = $Sample2
        'Broken'      = [byte[]]@(1, 2, 3)
      })
    $CorruptHash = (Get-FileHash -LiteralPath $CorruptSource).Hash
    { Copy-MsiWithStringCellEdit -Path $CorruptSource -DestinationPath $CorruptDest -Table Sample -Key @{ Id = 1 } -Column Label -Value 'new' } |
      Should -Throw -ExpectedMessage '*invalid row width*'
    Test-Path -LiteralPath $CorruptDest | Should -BeFalse
    @(Get-ChildItem -LiteralPath $CorruptCase -Force -Filter '.dumplings-msi-*.tmp').Count | Should -Be 0
    (Get-FileHash -LiteralPath $CorruptSource).Hash | Should -BeExactly $CorruptHash

    # Case 3: Undefined string reference in an untouched persistent table during full census
    $BadRefSource = Join-Path $CorruptCase 'badref.msi'
    $BadRefDest = Join-Path $CorruptCase 'badref-dest.msi'
    $BrokenRefBytes = [byte[]]::new(4)
    Set-TestMsiTableDataUInt $BrokenRefBytes 0 0x8001 2
    Set-TestMsiTableDataUInt $BrokenRefBytes 2 999 2
    Write-RawMsi $BadRefSource ([ordered]@{
        '_StringPool' = $CorruptCat.Pool
        '_StringData' = $CorruptCat.StringData
        '_Tables'     = $CorruptCat.Tables
        '_Columns'    = $CorruptCat.Columns
        'Sample'      = $Sample2
        'Broken'      = $BrokenRefBytes
      })
    $BadRefHash = (Get-FileHash -LiteralPath $BadRefSource).Hash
    { Copy-MsiWithStringCellEdit -Path $BadRefSource -DestinationPath $BadRefDest -Table Sample -Key @{ Id = 1 } -Column Label -Value 'new' } |
      Should -Throw -ExpectedMessage '*missing string*'
    Test-Path -LiteralPath $BadRefDest | Should -BeFalse
    @(Get-ChildItem -LiteralPath $CorruptCase -Force -Filter '.dumplings-msi-*.tmp').Count | Should -Be 0
    (Get-FileHash -LiteralPath $BadRefSource).Hash | Should -BeExactly $BadRefHash
  }
}

Describe 'Shared pool editing on a native-generated database' -Skip:(-not $IsWindows) {
  BeforeAll {
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $Assembly = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'
      $null = [Reflection.Assembly]::LoadFrom($Assembly)
    }
  }

  It 'reuses 24-bit IDs read from independent native tables and leaves the source intact' {
    $Path = Join-Path $TestDrive 'wide-pool.msi'
    $null = New-TestMsiWideStringDatabase -Path $Path
    $Before = (Get-FileHash -LiteralPath $Path).Hash
    $Raw = Get-TestMsiWideStringReferences $Path
    $Labels = 'A1', 'Wide unique probe', 'new', 'A1', 'new'
    $Stream = [IO.File]::OpenRead($Path)
    try { $Plan = Invoke-TestMsiStringPoolPlan $Stream $Labels }
    finally { $Stream.Dispose() }
    $NewId = $Raw.PoolSlots + 1
    $Plan.AddedIds | Should -Be @($Raw.ProbeLabels[2].Id, $Raw.ProbeLabels[0].Id, $NewId, $Raw.ProbeLabels[2].Id, $NewId)
    $NewId | Should -BeGreaterThan 65535
    $Pool, $Data = foreach ($Patch in $Plan.Patches) { , $Patch.Bytes }
    (Read-PoolRecord $Pool $NewId) | Should -Be @(3, 2)
    [Text.Encoding]::ASCII.GetString($Data, $Data.Length - 3, 3) | Should -BeExactly 'new'

    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Database.ExecuteStringQuery('SELECT `A` FROM `AStringSeed` WHERE `Id` = 1', [object[]]@()) | Should -BeExactly $Labels[0]
      $Database.ExecuteStringQuery('SELECT `Label` FROM `ZStringProbe` WHERE `Id` = 1', [object[]]@()) | Should -BeExactly $Labels[1]
    } finally { $Database.Dispose() }
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $Before
  }

  It 'preserves unrelated extended strings and removes an extended last-use record without shifting later IDs' {
    $Source = Join-Path $TestDrive 'extended-pool.msi'
    $Destination = Join-Path $TestDrive 'extended-result.msi'
    $Rejected = Join-Path $TestDrive 'extended-rejected.msi'
    $Text = 'e' * 65536
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::CreateDirect)
    try {
      $Database.Execute('CREATE TABLE `Sample` (`Id` SHORT NOT NULL, `Label` CHAR(0) PRIMARY KEY `Id`)')
      $Database.Execute('CREATE TABLE `Other` (`Id` SHORT NOT NULL, `Label` CHAR(0) PRIMARY KEY `Id`)')
      $Database.Execute('INSERT INTO `Sample` (`Id`, `Label`) VALUES (1, ''short'')')
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
      try {
        $Record.SetString(1, $Text)
        $Database.Execute('INSERT INTO `Other` (`Id`, `Label`) VALUES (1, ?)', $Record)
      } finally { $Record.Dispose() }
      $Database.Commit()
    } finally { $Database.Dispose() }

    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Change = [Dumplings.WindowsInstaller.Partial.MsiTableChange]@{
      Table = 'Sample'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'new' }
    }
    $Insert = [Dumplings.WindowsInstaller.Partial.MsiTableChange]@{
      Table = 'Sample'; Operation = 'Insert'; Values = @{ Id = 2; Label = 'other' }
    }
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyChanges($Source, $Destination, @($Change, $Insert))
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Destination, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Actual = $Database.ExecuteStringQuery('SELECT `Label` FROM `Other`', [object[]]@())
      [string]::Equals($Actual[0], $Text, [StringComparison]::Ordinal) | Should -BeTrue
    } finally { $Database.Dispose() }
    $Change.Table = 'Other'
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyChanges($Source, $Rejected, @($Change))
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Rejected, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Database.ExecuteStringQuery('SELECT `Label` FROM `Other`') | Should -BeExactly 'new'
      $Database.ExecuteStringQuery('SELECT `Label` FROM `Sample`') | Should -BeExactly 'short'
    } finally { $Database.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'recomputes saturated extended strings and applies transforms touching saturated/zero-ref pool entries' {
    $Prefix = Join-Path $TestDrive 'sat-native'
    $Source = "$Prefix-source.msi"
    $PatchedBase = "$Prefix-patched-base.msi"
    $DecToOne = "$Prefix-dec1.msi"
    $DecToZero = "$Prefix-dec0.msi"
    $Updated = "$Prefix-updated.msi"
    $Mst = "$Prefix-delta.mst"
    $Applied = "$Prefix-applied.msi"
    $LongText = 'x' * 65536
    $ProductCode = '{11111111-2222-3333-4444-555555555555}'

    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::CreateDirect)
    try {
      $Db.Execute('CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) NOT NULL PRIMARY KEY `Property`)')
      $Db.Execute('CREATE TABLE `Sample` (`Id` SHORT NOT NULL, `Label` CHAR(0) PRIMARY KEY `Id`)')
      $Db.Execute("INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('ProductCode', '$ProductCode')")
      $Db.Execute("INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('ProductLanguage', '1033')")
      $Db.Execute("INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('ProductVersion', '1.0.0')")
      $Db.Execute("INSERT INTO ``Property`` (``Property``, ``Value``) VALUES ('ProductName', 'SaturatedTest')")
      $Rec = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
      try {
        $Rec.SetString(1, $LongText)
        $Db.Execute('INSERT INTO `Sample` (`Id`, `Label`) VALUES (1, ?)', $Rec)
        $Db.Execute('INSERT INTO `Sample` (`Id`, `Label`) VALUES (2, ?)', $Rec)
      } finally { $Rec.Dispose() }
      $Db.Execute("INSERT INTO ``Sample`` (``Id``, ``Label``) VALUES (3, 'after-ext')")
      $Db.Execute("INSERT INTO ``Sample`` (``Id``, ``Label``) VALUES (4, 'zero-ref-val')")
      $Summary = $Db.SummaryInfo
      try {
        $Summary.Template = ';1033'
        $Summary.RevisionNumber = '{AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE}'
        $Summary.Persist()
      } finally { $Summary.Dispose() }
      $Db.Commit()
    } finally { $Db.Dispose() }

    # Rewrite _StringPool on a copy so LongText has refs=0xFFFF and zero-ref-val has refs=0.
    $Asm = [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader].Assembly
    $Mt = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundMember', $true)
    $Pt = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiStringPool', $true)
    $TableNameMethod = $Pt.GetMethod('TableName', [Reflection.BindingFlags]'Static,NonPublic')
    $SpName = $TableNameMethod.Invoke($null, @('_StringPool'))
    $SdName = $TableNameMethod.Invoke($null, @('_StringData'))

    $Fs = [IO.File]::OpenRead($Source)
    try {
      $M = $Mt.GetConstructors([Reflection.BindingFlags]'Instance,NonPublic')[0].Invoke(@($Fs, 0L, $Fs.Length, 32MB))
      $null = $Mt.GetMethod('Open', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($M, @($true))
      $Streams = $Mt.GetMethod('FindStreams', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($M, @(, [string[]]@($SpName, $SdName)))
      $PoolBytes = $Streams[$SpName].GetType().GetMethod('ReadAll', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($Streams[$SpName], @(2MB))
      $DataBytes = $Streams[$SdName].GetType().GetMethod('ReadAll', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($Streams[$SdName], @(2MB))
    } finally { $Fs.Dispose() }

    $LongPoolOffset = -1
    $ZeroPoolOffset = -1
    $At = 4; $Pos = 0
    while ($At -lt $PoolBytes.Length) {
      $Len = [BitConverter]::ToUInt16($PoolBytes, $At)
      $Refs = [BitConverter]::ToUInt16($PoolBytes, $At + 2)
      $Ext = ($Len -eq 0 -and $Refs -ne 0)
      if ($Ext) { $Len = [int][BitConverter]::ToUInt32($PoolBytes, $At + 4) }
      if ($Len -eq 65536) { $LongPoolOffset = $At }
      elseif ($Len -gt 0 -and [Text.Encoding]::ASCII.GetString($DataBytes, $Pos, $Len) -ceq 'zero-ref-val') { $ZeroPoolOffset = $At }
      $At += $Ext ? 8 : 4
      $Pos += $Len
    }
    $LongPoolOffset | Should -BeGreaterThan 0
    $ZeroPoolOffset | Should -BeGreaterThan 0
    Set-TestMsiTableDataUInt $PoolBytes ($LongPoolOffset + 2) 65535 2
    Set-TestMsiTableDataUInt $PoolBytes ($ZeroPoolOffset + 2) 0 2

    # Compact Source into PatchedBase so _StringPool is contiguous, then patch those two refcounts in PatchedBase.
    $null = Copy-MsiWithCompaction -Path $Source -DestinationPath $PatchedBase -WarningAction SilentlyContinue
    $AllBytes = [IO.File]::ReadAllBytes($PatchedBase)
    $Fs2 = [IO.File]::OpenRead($PatchedBase)
    try {
      $M2 = $Mt.GetConstructors([Reflection.BindingFlags]'Instance,NonPublic')[0].Invoke(@($Fs2, 0L, $Fs2.Length, 32MB))
      $null = $Mt.GetMethod('Open', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($M2, @($true))
      $Streams2 = $Mt.GetMethod('FindStreams', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($M2, @(, [string[]]@($SpName)))
      $OrigPool = $Streams2[$SpName].GetType().GetMethod('ReadAll', [Reflection.BindingFlags]'Instance,NonPublic').Invoke($Streams2[$SpName], @(2MB))
    } finally { $Fs2.Dispose() }
    # Locate exact OrigPool byte sequence in PatchedBase (single mini-stream chunk)
    $FoundAt = -1
    for ($i = 0; $i -le $AllBytes.Length - $OrigPool.Length; $i++) {
      $Match = $true
      for ($j = 0; $j -lt $OrigPool.Length; $j++) {
        if ($AllBytes[$i + $j] -ne $OrigPool[$j]) { $Match = $false; break }
      }
      if ($Match) { $FoundAt = $i; break }
    }
    $FoundAt | Should -BeGreaterThan 0
    [Array]::Copy($PoolBytes, 0, $AllBytes, $FoundAt, $PoolBytes.Length)
    [IO.File]::WriteAllBytes($PatchedBase, $AllBytes)

    $BaseHash = (Get-FileHash -LiteralPath $PatchedBase).Hash

    # 1. Decrement saturated extended string from 2 -> 1 (retains 8-byte extended record, exact count = 1)
    $null = Copy-MsiWithStringCellEdit -Path $PatchedBase -DestinationPath $DecToOne -Table Sample -Key @{ Id = 1 } -Column Label -Value 'replaced1' -WarningAction SilentlyContinue
    # 2. Decrement saturated extended string from 2 -> 0 (collapses 8-byte record to 4-byte hole, preserves later IDs)
    $null = Copy-MsiWithTableChanges -Path $PatchedBase -DestinationPath $DecToZero -Change @(
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'replaced1' } }
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Id = 2 }; Values = @{ Label = 'replaced2' } }
    ) -WarningAction SilentlyContinue

    # 3. Generate an MST that updates both the saturated extended string and the zero-ref string, then apply it to PatchedBase!
    $null = Copy-MsiWithTableChanges -Path $Source -DestinationPath $Updated -Change @(
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Label = 'from-mst-1' } }
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Id = 4 }; Values = @{ Label = 'from-mst-4' } }
      @{ Table = 'Sample'; Operation = 'Insert'; Values = @{ Id = 5; Label = 'zero-ref-val' } }
    ) -WarningAction SilentlyContinue
    $Gen = New-MsiTransform -BasePath $Source -UpdatedPath $Updated -DestinationPath $Mst
    $Gen.HasChanges | Should -BeTrue
    $null = Copy-MsiWithTransform -Path $PatchedBase -DestinationPath $Applied -TransformPath $Mst -WarningAction SilentlyContinue

    foreach ($Check in @(
        @{ Path = $DecToOne; Row1 = 'replaced1'; Row2 = $LongText; Row3 = 'after-ext'; Row4 = 'zero-ref-val' }
        @{ Path = $DecToZero; Row1 = 'replaced1'; Row2 = 'replaced2'; Row3 = 'after-ext'; Row4 = 'zero-ref-val' }
        @{ Path = $Applied; Row1 = 'from-mst-1'; Row2 = $LongText; Row3 = 'after-ext'; Row4 = 'from-mst-4'; Row5 = 'zero-ref-val' }
      )) {
      $ReadDb = [Microsoft.Deployment.WindowsInstaller.Database]::new($Check.Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        $ReadDb.ExecuteStringQuery('SELECT `Label` FROM `Sample` WHERE `Id` = 1', [object[]]@()) | Should -BeExactly $Check.Row1
        [string]::Equals($ReadDb.ExecuteStringQuery('SELECT `Label` FROM `Sample` WHERE `Id` = 2', [object[]]@())[0], $Check.Row2, [StringComparison]::Ordinal) | Should -BeTrue
        $ReadDb.ExecuteStringQuery('SELECT `Label` FROM `Sample` WHERE `Id` = 3', [object[]]@()) | Should -BeExactly $Check.Row3
        $ReadDb.ExecuteStringQuery('SELECT `Label` FROM `Sample` WHERE `Id` = 4', [object[]]@()) | Should -BeExactly $Check.Row4
        if ($Check.ContainsKey('Row5')) {
          $ReadDb.ExecuteStringQuery('SELECT `Label` FROM `Sample` WHERE `Id` = 5', [object[]]@()) | Should -BeExactly $Check.Row5
        }
      } finally { $ReadDb.Dispose() }
    }
    (Get-FileHash -LiteralPath $PatchedBase).Hash | Should -BeExactly $BaseHash
  }
}
