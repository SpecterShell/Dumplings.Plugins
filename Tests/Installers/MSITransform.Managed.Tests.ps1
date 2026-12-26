#Requires -Version 7.6
# SPDX-License-Identifier: MIT

Describe 'Managed MST row evidence and MSP metadata' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
    Initialize-TestMsiTableDataGuard
    $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
    $Module = Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -PassThru -ErrorAction Stop
    & $Module { Initialize-MsiManagedReader }
    if (!('Dumplings.WindowsInstaller.Partial.MsiTransformReader' -as [type])) {
      throw 'The MSI facade did not load the managed transform reader.'
    }

    function Get-TestTransformSchema ([byte[]]$Bytes) {
      $Stream = [IO.MemoryStream]::new($Bytes, $false)
      try {
        $Catalog = Get-MsiTableCatalog -Stream $Stream -MaximumReadBytes 1MB
        $Catalog.Status | Should -BeExactly 'Complete' -Because $Catalog.Diagnostic
        , $Catalog.Tables
      } finally { $Stream.Dispose() }
    }

    function New-TestTransformMember ([int]$Width = 2, [string]$Fault, [switch]$BinaryColumn, [switch]$Embedded) {
      $Columns = @(
        @('Sample', 1, 'Code', 0x2D0C), @('Sample', 2, 'Sequence', 0x2502), @('Sample', 3, 'Count', 0x1502)
        @('Sample', 4, 'Score', 0x1104), @('Sample', 5, 'Label', 0x1D40)
      )
      if ($BinaryColumn) { $Columns[4][3] = 0x1900 }
      $Label = 'Caf' + [char]233
      $Catalog = New-TestMsiTableDataCatalog -Names @('Sample') -ColumnRows $Columns -Width $Width -Strings @(
        'Sample', 'Code', 'Sequence', 'Count', 'Score', 'Label', 'edit', 'drop', 'add', $Label
      )
      $Root = @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      $Pool = @{ Name = '_StringPool'; Start = 0; Data = $Catalog.Pool }
      $Data = @{ Name = '_StringData'; Start = 1; Data = $Catalog.StringData }
      $Base = New-TestMsiTableDataCompoundMember -Entries @(
        $Root, $Pool, $Data
        @{ Name = '_Tables'; Start = 2; Data = $Catalog.Tables }
        @{ Name = '_Columns'; Start = 3; Data = $Catalog.Columns }
      )
      # Update score to -1, clear count, omit label, then delete and insert rows.
      $Fields = @(
        @(12, 2), @($Catalog.Ids['edit'], $Width), @(32761, 2), @(0, 2), @(2147483647, 4)
        @(0, 2), @($Catalog.Ids['drop'], $Width), @(32768, 2)
        @(0x0501, 2), @($Catalog.Ids['add'], $Width), @(32771, 2), @(65535, 2), @(1, 4), @($Catalog.Ids[$Label], $Width)
      )
      switch ($Fault) {
        'BadMask' { $Fields[0][0] = 0x1000 }
        'ShortFullRow' { $Fields[8][0] = 0x0401 }
        'NullKey' { $Fields[1][0] = 0 }
        'BadString' { $Fields[1][0] = 65535 }
      }
      $RowLength = 0
      foreach ($Field in $Fields) { $RowLength += $Field[1] }
      $Rows = [byte[]]::new($RowLength + ($Fault -eq 'TrailingByte' ? 1 : 0))
      $At = 0
      foreach ($Field in $Fields) {
        Set-TestMsiTableDataUInt $Rows $At $Field[0] $Field[1]
        $At += $Field[1]
      }
      if ($Fault -eq 'ShortField') { $Rows = [byte[]]$Rows[0..($Rows.Length - 2)] }
      if ($Fault -eq 'LongTableName') {
        $Names = New-TestMsiTableDataCatalog -Names @() -ColumnRows @() -Strings @('X' * 62) -Width $Width
        $Pool.Data = $Names.Pool
        $Data.Data = $Names.StringData
        $Rows = [byte[]]::new(2 + $Width)
        Set-TestMsiTableDataUInt $Rows 0 0x0101 2
        Set-TestMsiTableDataUInt $Rows 2 1 $Width
      }
      # MST table references start short. A long-ID pool permits the 0x0003
      # framing record to switch this table's subsequent records to three bytes.
      if ($Width -eq 3) { $Rows = [byte[]](@(3, 0) + $Rows) }
      if ($Fault -eq 'ShortPoolMarker' -or $Fault -eq 'RepeatedMarker') { $Rows = [byte[]](@(3, 0) + $Rows) }
      if ($Fault -eq 'DanglingMarker') { $Rows = [byte[]]@(3, 0) }
      $StreamName = switch ($Fault) {
        'MissingSchema' { 'Other' }
        'SchemaChange' { '_Columns' }
        'LongTableName' { '_Tables' }
        default { 'Sample' }
      }
      $Entries = @($Root, $Pool)
      if ($Fault -ne 'MissingPoolData') { $Entries += $Data }
      $Entries += @{ Name = $StreamName; Start = 7; Data = $Rows }
      if ($Embedded) {
        $Entries = @(
          $Root
          @{ Name = 'Selected'; Start = [uint32]4294967294; Size = 0; LiteralName = $true }
          $Entries[1..($Entries.Count - 1)]
          @{ Name = $StreamName; Start = 8; Data = [byte[]]@(255) }
        )
      }
      $Member = New-TestMsiTableDataCompoundMember -Entries $Entries
      $MstClsid = [guid]'000c1082-0000-0000-c000-000000000046'
      $MstClsid.ToByteArray().CopyTo($Member.Bytes, $Member.RootClsidOffset)
      if ($Embedded) {
        $Free = [uint32]::MaxValue
        $Storage = 1024 + 128
        $Member.Bytes[$Storage + 66] = 1
        $MstClsid.ToByteArray().CopyTo($Member.Bytes, $Storage + 80)
        $Decoy = $Entries.Count - 1
        Set-TestMsiTableDataUInt $Member.Bytes ($Storage + 72) $Decoy 4
        Set-TestMsiTableDataUInt $Member.Bytes ($Storage + 76) 2 4
        Set-TestMsiTableDataUInt $Member.Bytes (1024 + 128 * ($Decoy - 1) + 72) $Free 4
        ([guid]'000c1086-0000-0000-c000-000000000046').ToByteArray().CopyTo($Member.Bytes, $Member.RootClsidOffset)
      }
      @{ Schema = (Get-TestTransformSchema $Base.Bytes); Bytes = $Member.Bytes }
    }
  }

  It 'decodes scalar operations with <Width>-byte references and distinguishes null from omitted' -ForEach @(
    @{ Width = 2 }
    @{ Width = 3 }
  ) {
    $Fixture = New-TestTransformMember -Width $Width
    $Bytes = [byte[]]::new($Fixture.Bytes.Length + 82)
    $Fixture.Bytes.CopyTo($Bytes, 31)
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Bytes, 31, 31 + $Fixture.Bytes.Length)
    try {
      $Stream.Position = 12
      $Output = @(Get-MsiTransformData -Stream $Stream -Offset 31 -Length $Fixture.Bytes.Length -MaximumReadBytes 1MB -BaseSchema $Fixture.Schema)
      $Output.Count | Should -Be 1
      $Result = $Output[0]
      $Result.GetType().FullName | Should -BeExactly 'Dumplings.WindowsInstaller.Partial.MsiTransformReadInfo'
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Kind | Should -BeExactly 'MST'
      $Result.Summary | Should -BeNullOrEmpty
      $Result.EvidenceOnly | Should -BeTrue
      $Result.Applicability | Should -BeExactly 'NotEvaluated'
      $Result.TransformsApplied | Should -BeFalse
      $Result.PatchApplied | Should -BeFalse
      $Result.BytesRead | Should -Be $Stream.BytesRead
      $Stream.Position | Should -Be 12
      $Stream.CanRead | Should -BeTrue
      $Result.Tables.Count | Should -Be 1
      $Rows = $Result.Tables[0].Rows
      $Rows.Operation -join ',' | Should -BeExactly 'Update,Delete,FullRow'
      $Rows[0].PresentColumns | Should -Be 15
      $Rows[0].Values[0] | Should -BeExactly 'edit'
      $Rows[0].Values[1] | Should -Be -7
      $Rows[0].Values[2] | Should -BeNullOrEmpty
      $Rows[0].Values[3] | Should -BeOfType ([int])
      $Rows[0].Values[3] | Should -Be -1
      $Rows[0].Values[4] | Should -BeNullOrEmpty
      $Rows[1].RecordOffset | Should -Be (10 + $Width + ($Width -eq 3 ? 2 : 0))
      $Rows[1].PresentColumns | Should -Be 3
      $Rows[1].Values[0] | Should -BeExactly 'drop'
      $Rows[1].Values[1] | Should -Be 0
      $Rows[2].PresentColumns | Should -Be 31
      $Rows[2].Values[2] | Should -Be 32767
      $Rows[2].Values[3] | Should -Be -2147483647
      $Rows[2].Values[4] | Should -BeExactly ('Caf' + [char]233)
    } finally { $Stream.Dispose() }
  }

  It 'returns <Reason> for <Fault> without publishing partial row evidence' -ForEach @(
    @{ Fault = 'BadMask'; Reason = 'Malformed' }
    @{ Fault = 'ShortFullRow'; Reason = 'UnsupportedRowMask' }
    @{ Fault = 'NullKey'; Reason = 'Malformed' }
    @{ Fault = 'BadString'; Reason = 'Malformed' }
    @{ Fault = 'TrailingByte'; Reason = 'Malformed' }
    @{ Fault = 'ShortField'; Reason = 'Malformed' }
    @{ Fault = 'MissingSchema'; Reason = 'MissingTableSchema' }
    @{ Fault = 'SchemaChange'; Reason = 'UnsupportedRowMask' }
    @{ Fault = 'LongTableName'; Reason = 'Malformed' }
    @{ Fault = 'MissingPoolData'; Reason = 'MissingStringTable' }
    @{ Fault = 'Binary'; Reason = 'Malformed' }
    @{ Fault = 'Quota'; Reason = 'LimitExceeded' }
    @{ Fault = 'ShortPoolMarker'; Reason = 'UnsupportedRowMask' }
    @{ Fault = 'RepeatedMarker'; Reason = 'UnsupportedRowMask'; Width = 3 }
    @{ Fault = 'DanglingMarker'; Reason = 'UnsupportedRowMask'; Width = 3 }
  ) {
    $Fixture = New-TestTransformMember -Fault $Fault -Width ($Width ?? 2) -BinaryColumn:($Fault -eq 'Binary')
    $Stream = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    try {
      $Stream.Position = 17
      $Budget = $Fault -eq 'Quota' ? 512 : 1048576
      $Output = @(Get-MsiTransformData -Stream $Stream -MaximumReadBytes $Budget -BaseSchema $Fixture.Schema)
      $Output.Count | Should -Be 1
      $Result = $Output[0]
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly $Reason -Because $Result.Diagnostic
      $Result.Tables | Should -BeNullOrEmpty
      $Result.Summary | Should -BeNullOrEmpty
      $Result.SchemaChanges | Should -BeNullOrEmpty
      $Result.BytesRead | Should -BeLessOrEqual $Budget
      $Stream.Position | Should -Be 17
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'decodes only the named direct MSP transform, ignoring a same-name root stream' {
    $Fixture = New-TestTransformMember -Embedded
    $Stream = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    try {
      $Result = Get-MsiTransformData -Stream $Stream -BaseSchema $Fixture.Schema -StorageName 'selected'
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.StorageName | Should -BeExactly 'Selected'
      $Result.Tables[0].Rows.Count | Should -Be 3
      $Result.PatchApplied | Should -BeFalse
      $RootOnly = Get-MsiTransformData -Stream $Stream -BaseSchema $Fixture.Schema
      $RootOnly.Reason | Should -BeExactly 'NotMst'
      $NoSummary = Get-MsiPatchMetadata -Stream $Stream
      $NoSummary.Reason | Should -BeExactly 'MissingSummaryInformation'
    } finally { $Stream.Dispose() }
  }

  It 'returns only a diagnostic when the MSP source-read budget is exhausted' {
    $Fixture = New-TestTransformMember -Embedded
    $Bytes = [byte[]]::new($Fixture.Bytes.Length + 82)
    $Fixture.Bytes.CopyTo($Bytes, 31)
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Bytes, 31, 31 + $Fixture.Bytes.Length)
    try {
      $Stream.Position = 12
      $Output = @(Get-MsiPatchMetadata -Stream $Stream -Offset 31 -Length $Fixture.Bytes.Length -MaximumReadBytes 512)
      $Output.Count | Should -Be 1
      $Result = $Output[0]
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly 'LimitExceeded'
      $Result.Tables | Should -BeNullOrEmpty
      $Result.Summary | Should -BeNullOrEmpty
      $Result.EmbeddedTransforms | Should -BeNullOrEmpty
      $Result.BytesRead | Should -Be $Stream.BytesRead
      $Result.BytesRead | Should -BeLessOrEqual 512
      $Stream.Position | Should -Be 12
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'matches a Windows Installer generated transform and read-only application' -Tag NativeOracle -Skip:(-not $IsWindows) {
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      Add-Type -Path (Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll') -ErrorAction Stop
    }
    $BasePath = Join-Path $TestDrive 'base.msi'
    $NewPath = Join-Path $TestDrive 'updated.msi'
    $TransformPath = Join-Path $TestDrive 'changes.mst'
    $Base = [Microsoft.Deployment.WindowsInstaller.Database]::new($BasePath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Create)
    try {
      $Base.Execute('CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) LOCALIZABLE PRIMARY KEY `Property`)')
      $Base.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''ProductCode'', ''{9AC77279-50AA-4707-829B-81BDCE847294}'')')
      $Base.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''UpgradeCode'', ''{B6D9EA91-2DE9-45E9-A6EE-30C16556971E}'')')
      $Base.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''ProductVersion'', ''1.0.0'')')
      $Base.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''ProductLanguage'', ''1033'')')
      $Base.Execute('CREATE TABLE `Sample` (`Code` CHAR(12) NOT NULL, `Sequence` SHORT NOT NULL, `Count` SHORT, `Score` LONG, `Label` CHAR(64) PRIMARY KEY `Code`, `Sequence`)')
      $Base.Execute('INSERT INTO `Sample` (`Code`, `Sequence`, `Count`, `Score`, `Label`) VALUES (''edit'', 7, 3, 140000, ''old'')')
      $Base.Execute('INSERT INTO `Sample` (`Code`, `Sequence`) VALUES (''drop'', 0)')
      $Base.Commit()
    } finally { $Base.Dispose() }
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($BasePath, $true)
    try {
      $Summary.CodePage = 1252
      $Summary.Template = 'Intel;1033'
      $Summary.RevisionNumber = '{EAB19913-5048-4B9E-AACE-490DBA1ECC79}'
      $Summary.PageCount = 200
      $Summary.Persist()
    } finally { $Summary.Dispose() }

    [IO.File]::Copy($BasePath, $NewPath)
    $New = [Microsoft.Deployment.WindowsInstaller.Database]::new($NewPath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Transact)
    $Base = [Microsoft.Deployment.WindowsInstaller.Database]::new($BasePath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $New.Execute('UPDATE `Sample` SET `Count` = NULL, `Score` = -70000 WHERE `Code` = ''edit''')
      $New.Execute('DELETE FROM `Sample` WHERE `Code` = ''drop''')
      $New.Execute('INSERT INTO `Sample` (`Code`, `Sequence`, `Count`, `Score`, `Label`) VALUES (''add'', -7, 32767, 90000, ''new'')')
      $New.Commit()
      $New.GenerateTransform($Base, $TransformPath) | Should -BeTrue
      $Validation = [Microsoft.Deployment.WindowsInstaller.TransformValidations]'Product, UpdateVersion'
      $New.CreateTransformSummaryInfo($Base, $TransformPath, 'DelMissingRow', $Validation)
      $Schema = Get-TestTransformSchema ([IO.File]::ReadAllBytes($BasePath))
      $Reader = [IO.File]::OpenRead($TransformPath)
      try { $Result = Get-MsiTransformData -Stream $Reader -BaseSchema $Schema }
      finally { $Reader.Dispose() }
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Summary.Template | Should -BeExactly 'Intel;1033'
      $Result.Summary.ValidationFlags | Should -Be ([int]$Validation)
      $Result.Summary.ErrorFlags | Should -Be 2
      $Result.Summary.RevisionNumber | Should -Match '9AC77279-50AA-4707-829B-81BDCE847294'
      $Rows = $Result.Tables[0].Rows
      $Rows.Count | Should -Be 3
      $Update = $Rows.Where({ $_.Operation -eq 'Update' })[0]
      $Update.Values[0] | Should -BeExactly 'edit'
      $Update.Values[1] | Should -Be 7
      $Update.PresentColumns | Should -Be 15
      $Update.Values[2] | Should -BeNullOrEmpty
      $Update.Values[3] | Should -Be -70000
      $Deleted = $Rows.Where({ $_.Operation -eq 'Delete' })[0]
      $Deleted.Values[0] | Should -BeExactly 'drop'
      $Added = $Rows.Where({ $_.Operation -eq 'FullRow' })[0]
      $Added.Values -join '|' | Should -BeExactly 'add|-7|32767|90000|new'

      $Hash = (Get-FileHash -LiteralPath $BasePath).Hash
      $Base.IsTransformValid($TransformPath) | Should -BeTrue
      $Base.ApplyTransform($TransformPath)
      $Query = 'SELECT `Code`, `Sequence`, `Count`, `Score`, `Label` FROM `Sample` ORDER BY `Code`'
      $Actual = $Base.ExecuteQuery($Query)
      $Expected = $New.ExecuteQuery($Query)
      ConvertTo-Json -InputObject $Actual -Compress | Should -BeExactly (ConvertTo-Json -InputObject $Expected -Compress)
      (Get-FileHash -LiteralPath $BasePath).Hash | Should -BeExactly $Hash
    } finally { $Base.Dispose(); $New.Dispose() }
  }

  It 'reads the listed Macrobond MSP transform summaries without reading the cabinet' -Tag RealFixture {
    $Path = Resolve-DumplingsTestFixturePath 'Installers/MSI/Macrobond.Macrobond/1.33.107.0/Patch-1.33.107.0-release.x64.msp'
    if (!(Test-Path -LiteralPath $Path)) { Set-ItResult -Skipped -Because 'Offline Macrobond MSP fixture unavailable.'; return }
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly '09D196DE9C663EB72080D4A8AD266065CEF84729C2F9937A059B680CF5345DEE'
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Stream.Position = 51
      $Output = @(Get-MsiPatchMetadata -Stream $Stream -MaximumReadBytes 64KB)
      $Output.Count | Should -Be 1
      $Result = $Output[0]
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Kind | Should -BeExactly 'MSP'
      $Result.Summary.LastSavedBy | Should -BeExactly ':RTM.1;:#RTM.1'
      $Result.EmbeddedTransforms.StorageName -join ',' | Should -BeExactly 'RTM.1,#RTM.1'
      $Result.EmbeddedTransforms[0].Summary.RevisionNumber | Should -Match '1\.23\.0\.3853;.*1\.33\.107\.0;'
      $Result.EmbeddedTransforms[1].Summary.ValidationFlags | Should -Be 2594
      $Result.EmbeddedTransforms[1].Summary.ErrorFlags | Should -Be 31
      $Result.BytesRead | Should -BeLessThan 65536
      $Result.Tables | Should -BeNullOrEmpty
      $Result.EvidenceOnly | Should -BeTrue
      $Result.PatchApplied | Should -BeFalse
      $Stream.Position | Should -Be 51
      $Fixture = New-TestTransformMember
      $Unsupported = Get-MsiTransformData -Stream $Stream -BaseSchema $Fixture.Schema -StorageName 'RTM.1'
      $Unsupported.Status | Should -BeExactly 'Incomplete'
      $Unsupported.Reason | Should -BeExactly 'MissingTableSchema'
      $Unsupported.Summary | Should -BeNullOrEmpty
      $Missing = Get-MsiTransformData -Stream $Stream -BaseSchema $Fixture.Schema -StorageName 'missing'
      $Missing.Reason | Should -BeExactly 'MissingTransformStorage'
      $Stream.Position | Should -Be 51
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'allows 62-character logical binary stream names and rejects 63-character names in MST rows' {
    function New-BinaryKeyTransform ([string]$KeyValue) {
      # Table 'Blob' (4 chars) + '.' (1) + KeyValue -> 5 + KeyValue.Length total logical chars.
      $Columns = @(@('Blob', 1, 'Name', 0x2D40), @('Blob', 2, 'Data', 0x1900))
      $Catalog = New-TestMsiTableDataCatalog -Names @('Blob') -ColumnRows $Columns -Width 2 -Strings @('Blob', 'Name', 'Data', $KeyValue)
      $Base = New-TestMsiTableDataCompoundMember -Entries @(
        @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
        @{ Name = '_StringPool'; Start = 0; Data = $Catalog.Pool }
        @{ Name = '_StringData'; Start = 1; Data = $Catalog.StringData }
        @{ Name = '_Tables'; Start = 4; Data = $Catalog.Tables }
        @{ Name = '_Columns'; Start = 5; Data = $Catalog.Columns }
      )
      $Rows = [byte[]]::new(6)
      Set-TestMsiTableDataUInt $Rows 0 0x0201 2
      Set-TestMsiTableDataUInt $Rows 2 $Catalog.Ids[$KeyValue] 2
      Set-TestMsiTableDataUInt $Rows 4 1 2
      $Mst = New-TestMsiTableDataCompoundMember -Entries @(
        @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
        @{ Name = '_StringPool'; Start = 0; Data = $Catalog.Pool }
        @{ Name = '_StringData'; Start = 1; Data = $Catalog.StringData }
        @{ Name = 'Blob'; Start = 4; Data = $Rows }
      )
      $MstClsid = [guid]'000c1082-0000-0000-c000-000000000046'
      [Array]::Copy($MstClsid.ToByteArray(), 0, $Mst.Bytes, $Mst.RootClsidOffset, 16)
      @{ Schema = (Get-TestTransformSchema $Base.Bytes); Mst = $Mst.Bytes }
    }

    # Exact 62 chars ('Blob.' = 5 + 57 = 62) succeeds.
    $Ok = New-BinaryKeyTransform ('K' * 57)
    $OkStream = [IO.MemoryStream]::new($Ok.Mst, $false)
    try {
      $OkRes = Get-MsiTransformData -Stream $OkStream -BaseSchema $Ok.Schema
      $OkRes.Status | Should -BeExactly 'Complete' -Because $OkRes.Diagnostic
      $OkRes.Tables[0].Rows[0].Values[1].StreamName | Should -BeExactly ('Blob.' + ('K' * 57))
    } finally { $OkStream.Dispose() }

    # 63 chars ('Blob.' = 5 + 58 = 63) is rejected as Malformed before retaining an oversized stream name.
    $TooLong = New-BinaryKeyTransform ('K' * 58)
    $BadStream = [IO.MemoryStream]::new($TooLong.Mst, $false)
    try {
      $BadRes = Get-MsiTransformData -Stream $BadStream -BaseSchema $TooLong.Schema
      $BadRes.Status | Should -BeExactly 'Incomplete'
      $BadRes.Reason | Should -BeExactly 'Malformed'
      $BadRes.Diagnostic | Should -BeLike '*62-character logical limit*'
    } finally { $BadStream.Dispose() }
  }
}
