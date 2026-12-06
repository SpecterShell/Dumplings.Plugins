# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  if (-not (Get-Command -Name 'Import-InstallerManagedSource' -ErrorAction Ignore)) {
    Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1') -ErrorAction Stop
  }
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
}

Describe 'Managed MSI _Validation and foreign-key advisory validator (synthetic CFB)' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
    & (Get-Module MSIPartial) { Initialize-MsiManagedReader }

    function New-SyntheticValidatedMsi {
      param (
        [Parameter(Mandatory)][string]$DestinationPath,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$ValidationRows,
        [AllowEmptyCollection()][object[]]$ComponentRows = @(),
        [AllowEmptyCollection()][object[]]$FileRows = @(),
        [AllowEmptyCollection()][object[]]$RegistryRows = @(),
        [AllowEmptyCollection()][object[]]$ItemRows = @(),
        [switch]$OmitValidationTable,
        [switch]$OmitRegistryTable
      )
      $Strings = [Collections.Generic.List[string]]::new()
      $StringSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      function Add-Str([string]$s) {
        if ($null -ne $s -and $s.Length -gt 0 -and $StringSet.Add($s)) { $Strings.Add($s) }
      }

      $TableNames = [Collections.Generic.List[string]]::new()
      $ColumnRows = [Collections.Generic.List[object]]::new()

      if (-not $OmitValidationTable) {
        $TableNames.Add('_Validation')
        $ColumnRows.Add(@('_Validation', 1, 'Table', 0x2D20))
        $ColumnRows.Add(@('_Validation', 2, 'Column', 0x2D20))
        $ColumnRows.Add(@('_Validation', 3, 'Nullable', 0x0D04))
        $ColumnRows.Add(@('_Validation', 4, 'MinValue', 0x1104))
        $ColumnRows.Add(@('_Validation', 5, 'MaxValue', 0x1104))
        $ColumnRows.Add(@('_Validation', 6, 'KeyTable', 0x1DFF))
        $ColumnRows.Add(@('_Validation', 7, 'KeyColumn', 0x1502))
        $ColumnRows.Add(@('_Validation', 8, 'Category', 0x1D20))
        $ColumnRows.Add(@('_Validation', 9, 'Set', 0x1DFF))
      }

      $TableNames.Add('Component')
      $ColumnRows.Add(@('Component', 1, 'Component', 0x2D48))
      $ColumnRows.Add(@('Component', 2, 'KeyPath', 0x1D48))
      $ColumnRows.Add(@('Component', 3, 'Attributes', 0x0502))

      $TableNames.Add('File')
      $ColumnRows.Add(@('File', 1, 'File', 0x2D48))
      $ColumnRows.Add(@('File', 2, 'Component_', 0x1D48))
      $ColumnRows.Add(@('File', 3, 'FileSize', 0x1104))
      $ColumnRows.Add(@('File', 4, 'Version', 0x1D48))

      if (-not $OmitRegistryTable) {
        $TableNames.Add('Registry')
        $ColumnRows.Add(@('Registry', 1, 'Registry', 0x2D48))
        $ColumnRows.Add(@('Registry', 2, 'Root', 0x0502))
        $ColumnRows.Add(@('Registry', 3, 'Component_', 0x0D48))
      }

      $TableNames.Add('Item')
      $ColumnRows.Add(@('Item', 1, 'Id', 0x2502))
      $ColumnRows.Add(@('Item', 2, 'Code', 0x1502))
      $ColumnRows.Add(@('Item', 3, 'State', 0x1D20))
      $ColumnRows.Add(@('Item', 4, 'RefCode', 0x1502))

      foreach ($n in $TableNames) { Add-Str $n }
      foreach ($c in $ColumnRows) { Add-Str $c[0]; Add-Str $c[2] }
      foreach ($r in $ValidationRows) {
        foreach ($idx in 0, 1, 2, 5, 7, 8) { if ($idx -lt $r.Length) { Add-Str $r[$idx] } }
      }
      foreach ($r in $ComponentRows) { Add-Str $r[0]; Add-Str $r[1] }
      foreach ($r in $FileRows) { Add-Str $r[0]; Add-Str $r[1]; Add-Str $r[3] }
      foreach ($r in $RegistryRows) { Add-Str $r[0]; Add-Str $r[2] }
      foreach ($r in $ItemRows) { Add-Str $r[2] }

      $Catalog = New-TestMsiTableDataCatalog -Names $TableNames.ToArray() -ColumnRows $ColumnRows.ToArray() -Strings $Strings.ToArray()
      $Ids = $Catalog.Ids
      $RefCounts = @{}
      function Add-Ref([string]$s) {
        if ($null -ne $s -and $Ids.ContainsKey($s)) {
          $id = $Ids[$s]
          $RefCounts[$id] = ($RefCounts[$id] ?? 0) + 1
        }
      }
      foreach ($n in $TableNames) { Add-Ref $n }
      foreach ($c in $ColumnRows) { Add-Ref $c[0]; Add-Ref $c[2] }

      function Encode-TableStream([object[]]$Rows, [string[]]$Types) {
        $Count = $Rows.Length
        if ($Count -eq 0) { return , [byte[]]@() }
        $RowWidth = 0
        $Widths = foreach ($t in $Types) { $w = ($t -ceq 'Int32') ? 4 : 2; $RowWidth += $w; $w }
        $Buf = [byte[]]::new($Count * $RowWidth)
        $Start = 0
        for ($c = 0; $c -lt $Types.Length; $c++) {
          $t = $Types[$c]
          $w = $Widths[$c]
          for ($r = 0; $r -lt $Count; $r++) {
            $v = $Rows[$r][$c]
            if ($null -eq $v) { continue }
            $at = $Start + $r * $w
            if ($t -ceq 'String') {
              Set-TestMsiTableDataUInt $Buf $at $Ids[$v] 2
              Add-Ref $v
            } elseif ($t -ceq 'Int16') {
              Set-TestMsiTableDataUInt $Buf $at ([int]$v + 0x8000) 2
            } else {
              $Encoded32 = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$v), 0) -bxor 2147483648u
              Set-TestMsiTableDataUInt $Buf $at $Encoded32 4
            }
          }
          $Start += $Count * $w
        }
        return , $Buf
      }

      $RawMap = [ordered]@{
        '_StringPool' = $Catalog.Pool
        '_StringData' = $Catalog.StringData
        '_Tables'     = $Catalog.Tables
        '_Columns'    = $Catalog.Columns
      }
      if (-not $OmitValidationTable) {
        $RawMap['_Validation'] = Encode-TableStream $ValidationRows @('String', 'String', 'String', 'Int32', 'Int32', 'String', 'Int16', 'String', 'String')
      }
      $RawMap['Component'] = Encode-TableStream $ComponentRows @('String', 'String', 'Int16')
      $RawMap['File'] = Encode-TableStream $FileRows @('String', 'String', 'Int32', 'String')
      if (-not $OmitRegistryTable) {
        $RawMap['Registry'] = Encode-TableStream $RegistryRows @('String', 'Int16', 'String')
      }
      $RawMap['Item'] = Encode-TableStream $ItemRows @('Int16', 'Int16', 'String', 'Int16')
      foreach ($Pair in $RefCounts.GetEnumerator()) {
        Set-TestMsiTableDataUInt $Catalog.Pool (4 * [int]$Pair.Key + 2) ([int]$Pair.Value) 2
      }

      $Asm = [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader].Assembly
      $WriterType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundWriter', $true)
      $EntryType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundWriter+Entry', $true)
      $ListType = [Collections.Generic.List`1].MakeGenericType($EntryType)
      $Entries = [Activator]::CreateInstance($ListType)
      $PoolType = $Asm.GetType('Dumplings.WindowsInstaller.Partial.MsiStringPool', $true)
      $TableNameMethod = $PoolType.GetMethod('TableName', [Reflection.BindingFlags]'Static,NonPublic')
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
        $null = $WriterType.GetMethod('WriteNew', [Reflection.BindingFlags]'Static,NonPublic').Invoke($null, @($DestinationPath, $MsiClsid, $Entries, 512, $null, $null, (1L -shl 30)))
      } finally {
        foreach ($S in $StreamsToDispose) { $S.Dispose() }
      }
    }

    $Script:StandardRules = @(
      , @('Component', 'Component', 'N', $null, $null, $null, $null, 'Identifier', $null)
      , @('Component', 'KeyPath', 'Y', $null, $null, 'File;Registry;ODBCDataSource', 1, 'Identifier', $null)
      , @('Component', 'Attributes', 'N', 0, 255, $null, $null, $null, $null)
      , @('File', 'File', 'N', $null, $null, $null, $null, 'Identifier', $null)
      , @('File', 'Component_', 'N', $null, $null, 'Component', 1, 'Identifier', $null)
      , @('File', 'FileSize', 'N', 0, 2147483647, $null, $null, $null, $null)
      , @('File', 'Version', 'Y', $null, $null, 'File', 1, 'Version', $null)
      , @('Registry', 'Registry', 'N', $null, $null, $null, $null, 'Identifier', $null)
      , @('Registry', 'Root', 'N', -1, 3, $null, $null, $null, '-1;0;1;2;3')
      , @('Registry', 'Component_', 'N', $null, $null, 'Component', 1, 'Identifier', $null)
      , @('Item', 'Id', 'N', 1, 100, $null, $null, $null, $null)
      , @('Item', 'Code', '@', 10, 20, $null, $null, $null, $null)
      , @('Item', 'State', 'Y', $null, $null, $null, $null, 'Text', 'Open;Closed')
      , @('Item', 'RefCode', 'Y', $null, $null, 'Item', 2, $null, $null)
      , @('OptionalAbsentTable', 'Col', 'N', $null, $null, $null, $null, 'Identifier', $null)
    )
  }

  It 'passes a clean database covering nullability, ranges, Set enums, multi-table FKs, non-key FKs, and Version companion FKs' {
    $Path = Join-Path $TestDrive 'valid-synthetic.msi'
    New-SyntheticValidatedMsi -DestinationPath $Path -ValidationRows $Script:StandardRules `
      -ComponentRows @(
        , @('CompFile', 'FileMain', 0)
        , @('CompReg', 'RegMain', 4)
        , @('CompNull', $null, 255)
      ) `
      -FileRows @(
        , @('FileMain', 'CompFile', 1024, '2.43.2.0')
        , @('FileCompanion', 'CompFile', 0, 'FileMain')
        , @('FileUnversioned', 'CompFile', 2147483647, $null)
      ) `
      -RegistryRows @(
        , @('RegMain', -1, 'CompReg')
        , @('RegHklm', 2, 'CompReg')
      ) `
      -ItemRows @(
        , @(1, 10, 'Open', 10)
        , @(100, $null, 'Closed', 10)
      )

    $Result = Test-MsiDatabaseValidation -Path $Path
    $Result.Status | Should -BeExactly 'Complete'
    $Result.EvidenceOnly | Should -BeTrue
    $Result.Advisory | Should -BeTrue
    $Result.HasValidationTable | Should -BeTrue
    $Result.IsValid | Should -BeTrue
    $Result.TablesChecked | Should -Be 4
    $Result.RulesEvaluated | Should -Be 14
    $Result.RowsChecked | Should -Be 10
    $Result.ErrorCount | Should -Be 0
    $Result.WarningCount | Should -Be 0
    $Result.Truncated | Should -BeFalse
    $Result.Diagnostics.Count | Should -Be 0
  }

  It 'reports structured diagnostics for nullability, MinValue, MaxValue, Set, and ForeignKey violations' {
    $Path = Join-Path $TestDrive 'violations-synthetic.msi'
    New-SyntheticValidatedMsi -DestinationPath $Path -ValidationRows $Script:StandardRules `
      -ComponentRows @(
        , @('CompBadFk', 'MissingKeyPath', 300)
      ) `
      -FileRows @(
        , @('FileBad', $null, -5, 'NotAFileOrVersion')
      ) `
      -RegistryRows @(
        , @('RegBad', 9, 'MissingComp')
      ) `
      -ItemRows @(
        , @(1, 5, 'InvalidState', 99)
      )

    $Result = Test-MsiDatabaseValidation -Path $Path
    $Result.Status | Should -BeExactly 'Complete'
    $Result.HasValidationTable | Should -BeTrue
    $Result.IsValid | Should -BeFalse
    $Result.WarningCount | Should -Be 0

    $RulesFound = @($Result.Diagnostics | ForEach-Object { "$($_.Table).$($_.Column):$($_.Rule)" })
    $RulesFound | Should -Contain 'Component.KeyPath:ForeignKey'
    $RulesFound | Should -Contain 'Component.Attributes:MaxValue'
    $RulesFound | Should -Contain 'File.Component_:NotNullable'
    $RulesFound | Should -Contain 'File.FileSize:MinValue'
    $RulesFound | Should -Contain 'File.Version:ForeignKey'
    $RulesFound | Should -Contain 'Registry.Root:MaxValue'
    $RulesFound | Should -Contain 'Registry.Root:AllowedSet'
    $RulesFound | Should -Contain 'Registry.Component_:ForeignKey'
    $RulesFound | Should -Contain 'Item.Code:MinValue'
    $RulesFound | Should -Contain 'Item.State:AllowedSet'
    $RulesFound | Should -Contain 'Item.RefCode:ForeignKey'
    $Result.ErrorCount | Should -Be 11

    $FkDiag = $Result.Diagnostics | Where-Object { $_.Table -ceq 'Component' -and $_.Column -ceq 'KeyPath' } | Select-Object -First 1
    $FkDiag.RowIndex | Should -Be 0
    $FkDiag.RowKey | Should -BeExactly 'Component=CompBadFk'
    $FkDiag.Value | Should -BeExactly 'MissingKeyPath'
    $FkDiag.Expected | Should -BeExactly 'File;Registry;ODBCDataSource[1]'
    $FkDiag.Severity | Should -Be ([Dumplings.WindowsInstaller.Partial.MsiValidationSeverity]::Error)
  }

  It 'supports -Table scoping while loading referenced FK target tables and rejects unknown tables' {
    $Path = Join-Path $TestDrive 'scoped-synthetic.msi'
    New-SyntheticValidatedMsi -DestinationPath $Path -ValidationRows $Script:StandardRules `
      -ComponentRows @(, @('Comp1', 'File1', 0)) `
      -FileRows @(, @('File1', 'Comp1', 10, '1.0')) `
      -RegistryRows @(, @('RegBad', 9, 'MissingComp')) `
      -ItemRows @(, @(1, 10, 'Open', $null))

    $Scoped = Test-MsiDatabaseValidation -Path $Path -Table File
    $Scoped.Status | Should -BeExactly 'Complete'
    $Scoped.IsValid | Should -BeTrue
    $Scoped.TablesChecked | Should -Be 1
    $Scoped.ErrorCount | Should -Be 0

    $Missing = Test-MsiDatabaseValidation -Path $Path -Table DoesNotExist
    $Missing.Status | Should -BeExactly 'Incomplete'
    $Missing.Reason | Should -BeExactly 'MissingTable'
    $Missing.IsValid | Should -BeFalse
  }

  It 'validates a borrowed stream at a non-zero offset and restores its position without closing it' {
    $Path = Join-Path $TestDrive 'stream-embedded.msi'
    New-SyntheticValidatedMsi -DestinationPath $Path -ValidationRows $Script:StandardRules `
      -ComponentRows @(, @('Comp1', 'File1', 0)) `
      -FileRows @(, @('File1', 'Comp1', 10, '1.0')) `
      -RegistryRows @() `
      -ItemRows @()

    $RawBytes = [IO.File]::ReadAllBytes($Path)
    $Prefix = [byte[]]@(1, 2, 3, 4, 5, 6, 7)
    $Suffix = [byte[]]@(9, 8, 7)
    $Combined = [byte[]]::new($Prefix.Length + $RawBytes.Length + $Suffix.Length)
    [Array]::Copy($Prefix, 0, $Combined, 0, $Prefix.Length)
    [Array]::Copy($RawBytes, 0, $Combined, $Prefix.Length, $RawBytes.Length)
    [Array]::Copy($Suffix, 0, $Combined, $Prefix.Length + $RawBytes.Length, $Suffix.Length)

    $Ms = [IO.MemoryStream]::new($Combined, $false)
    try {
      $Ms.Position = 3
      $Result = Test-MsiDatabaseValidation -Stream $Ms -Offset $Prefix.Length -Length $RawBytes.Length
      $Result.Status | Should -BeExactly 'Complete'
      $Result.IsValid | Should -BeTrue
      $Ms.CanRead | Should -BeTrue
      $Ms.Position | Should -Be 3
    } finally { $Ms.Dispose() }
  }

  It 'reports MissingValidationTable warning when _Validation is absent' {
    $Path = Join-Path $TestDrive 'no-validation.msi'
    $null = New-MsiDatabase -DestinationPath $Path -CodePage 1252 -SchemaChange @(
      @{
        Table     = 'Property'
        Operation = 'Create'
        Columns   = @(
          @{ Name = 'Property'; StorageType = 'String'; Width = 72; Nullable = $false; PrimaryKey = $true }
          @{ Name = 'Value'; StorageType = 'String'; Width = 0; Nullable = $false }
        )
      }
    ) -Change @(
      @{ Table = 'Property'; Operation = 'Insert'; Values = @{ Property = 'ProductName'; Value = 'Bare' } }
    )

    $Result = Test-MsiDatabaseValidation -Path $Path
    $Result.Status | Should -BeExactly 'Complete'
    $Result.HasValidationTable | Should -BeFalse
    $Result.IsValid | Should -BeFalse
    $Result.WarningCount | Should -Be 1
    $Result.ErrorCount | Should -Be 0
    $Result.Diagnostics[0].Rule | Should -BeExactly 'MissingValidationTable'
    $Result.Diagnostics[0].Severity | Should -Be ([Dumplings.WindowsInstaller.Partial.MsiValidationSeverity]::Warning)
  }

  It 'reports advisory warnings for malformed _Validation rules and enforces MaximumDiagnostics truncation and read budget' {
    $BadRules = @(
      , @('Item', 'NoSuchCol', 'N', $null, $null, $null, $null, $null, $null)
      , @('Item', 'State', 'Z', 1, 2, $null, $null, $null, $null)
      , @('Item', 'Id', 'N', 50, 10, $null, $null, $null, $null)
      , @('Item', 'Code', 'Y', $null, $null, 'Component', $null, $null, $null)
      , @('Item', 'RefCode', 'Y', $null, $null, 'Component', 9, $null, $null)
    )
    $Path = Join-Path $TestDrive 'advisory-rules.msi'
    New-SyntheticValidatedMsi -DestinationPath $Path -ValidationRows $BadRules `
      -ComponentRows @(, @('Comp1', $null, 0)) `
      -FileRows @() -RegistryRows @() `
      -ItemRows @(, @(1, 10, 'Open', 10))

    $Result = Test-MsiDatabaseValidation -Path $Path
    $Result.Status | Should -BeExactly 'Complete'
    $Result.IsValid | Should -BeTrue
    $Result.ErrorCount | Should -Be 0
    $Result.WarningCount | Should -Be 6
    @($Result.Diagnostics.Rule) | Should -Contain 'MissingColumn'
    @($Result.Diagnostics.Rule) | Should -Contain 'InvalidRule'

    $Truncated = Test-MsiDatabaseValidation -Path $Path -MaximumDiagnostics 2
    $Truncated.Status | Should -BeExactly 'Complete'
    $Truncated.Truncated | Should -BeTrue
    $Truncated.IsValid | Should -BeFalse
    $Truncated.Diagnostics.Count | Should -Be 2

    $OverBudget = Test-MsiDatabaseValidation -Path $Path -MaximumReadBytes 512
    $OverBudget.Status | Should -BeExactly 'Incomplete'
    $OverBudget.IsValid | Should -BeFalse
    $OverBudget.Diagnostics.Count | Should -Be 0
  }

  It 'does not block managed writers from authoring rows that violate _Validation, then detects those violations cleanly' {
    $Source = Join-Path $TestDrive 'writer-default-source.msi'
    $Edited = Join-Path $TestDrive 'writer-default-edited.msi'
    New-SyntheticValidatedMsi -DestinationPath $Source -ValidationRows $Script:StandardRules `
      -ComponentRows @(, @('Comp1', 'File1', 0)) `
      -FileRows @(, @('File1', 'Comp1', 10, '1.0')) `
      -RegistryRows @() `
      -ItemRows @(, @(1, 10, 'Open', 10))

    (Test-MsiDatabaseValidation -Path $Source).IsValid | Should -BeTrue
    $null = Copy-MsiWithTableChanges -Path $Source -DestinationPath $Edited -Change @(
      @{ Table = 'File'; Operation = 'Update'; Key = @{ File = 'File1' }; Values = @{ Component_ = 'DanglingComponent'; FileSize = -1 } }
      @{ Table = 'Item'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ State = 'Unknown' } }
    ) -WarningAction SilentlyContinue

    $Check = Test-MsiDatabaseValidation -Path $Edited
    $Check.Status | Should -BeExactly 'Complete'
    $Check.IsValid | Should -BeFalse
    $Check.ErrorCount | Should -Be 3
    @($Check.Diagnostics | ForEach-Object { "$($_.Table).$($_.Column):$($_.Rule)" }) | Should -Be @(
      'File.Component_:ForeignKey'
      'File.FileSize:MinValue'
      'Item.State:AllowedSet'
    )
  }
}

Describe 'Managed MSI _Validation against native Windows Installer fixtures' -Skip:(-not $IsWindows) {
  BeforeAll {
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $Assembly = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'
      $null = [Reflection.Assembly]::LoadFrom($Assembly)
    }
  }

  It 'validates a native DTF-authored MSI with _Validation and catches post-edit FK and range violations' {
    $Source = Join-Path $TestDrive 'native-val-source.msi'
    $Broken = Join-Path $TestDrive 'native-val-broken.msi'
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::CreateDirect)
    try {
      $Db.Execute('CREATE TABLE `_Validation` (`Table` CHAR(32) NOT NULL, `Column` CHAR(32) NOT NULL, `Nullable` CHAR(4) NOT NULL, `MinValue` LONG, `MaxValue` LONG, `KeyTable` CHAR(255), `KeyColumn` SHORT, `Category` CHAR(32), `Set` CHAR(255), `Description` CHAR(255) PRIMARY KEY `Table`, `Column`)')
      $Db.Execute('CREATE TABLE `Directory` (`Directory` CHAR(72) NOT NULL, `Directory_Parent` CHAR(72), `DefaultDir` CHAR(255) NOT NULL PRIMARY KEY `Directory`)')
      $Db.Execute('CREATE TABLE `Component` (`Component` CHAR(72) NOT NULL, `Directory_` CHAR(72) NOT NULL, `Attributes` SHORT NOT NULL PRIMARY KEY `Component`)')
      $Db.Execute("INSERT INTO ``_Validation`` (``Table``, ``Column``, ``Nullable``, ``KeyTable``, ``KeyColumn``, ``Category``) VALUES ('Directory', 'Directory', 'N', NULL, NULL, 'Identifier')")
      $Db.Execute("INSERT INTO ``_Validation`` (``Table``, ``Column``, ``Nullable``, ``KeyTable``, ``KeyColumn``, ``Category``) VALUES ('Directory', 'Directory_Parent', 'Y', 'Directory', 1, 'Identifier')")
      $Db.Execute("INSERT INTO ``_Validation`` (``Table``, ``Column``, ``Nullable``, ``KeyTable``, ``KeyColumn``, ``Category``) VALUES ('Component', 'Component', 'N', NULL, NULL, 'Identifier')")
      $Db.Execute("INSERT INTO ``_Validation`` (``Table``, ``Column``, ``Nullable``, ``KeyTable``, ``KeyColumn``, ``Category``) VALUES ('Component', 'Directory_', 'N', 'Directory', 1, 'Identifier')")
      $Db.Execute("INSERT INTO ``_Validation`` (``Table``, ``Column``, ``Nullable``, ``MinValue``, ``MaxValue``, ``Set``) VALUES ('Component', 'Attributes', 'N', 0, 255, '0;4;16;256')")
      $Db.Execute("INSERT INTO ``Directory`` (``Directory``, ``Directory_Parent``, ``DefaultDir``) VALUES ('TARGETDIR', NULL, 'SourceDir')")
      $Db.Execute("INSERT INTO ``Directory`` (``Directory``, ``Directory_Parent``, ``DefaultDir``) VALUES ('INSTALLDIR', 'TARGETDIR', 'App')")
      $Db.Execute("INSERT INTO ``Component`` (``Component``, ``Directory_``, ``Attributes``) VALUES ('MainComp', 'INSTALLDIR', 0)")
      $Db.Commit()
    } finally { $Db.Dispose() }

    $Clean = Test-MsiDatabaseValidation -Path $Source
    $Clean.Status | Should -BeExactly 'Complete'
    $Clean.IsValid | Should -BeTrue
    $Clean.ErrorCount | Should -Be 0

    $null = Copy-MsiWithTableChanges -Path $Source -DestinationPath $Broken -Change @(
      @{ Table = 'Component'; Operation = 'Update'; Key = @{ Component = 'MainComp' }; Values = @{ Directory_ = 'ORPHANDIR'; Attributes = 300 } }
    ) -WarningAction SilentlyContinue

    $Check = Test-MsiDatabaseValidation -Path $Broken
    $Check.Status | Should -BeExactly 'Complete'
    $Check.IsValid | Should -BeFalse
    $Check.ErrorCount | Should -Be 3
    @($Check.Diagnostics | ForEach-Object { "$($_.Table).$($_.Column):$($_.Rule)" }) | Should -Be @(
      'Component.Directory_:ForeignKey'
      'Component.Attributes:MaxValue'
      'Component.Attributes:AllowedSet'
    )
  }

  It 'validates the pinned ScreenToGif MSI fixture cleanly and detects an injected FK violation on a copy' {
    $Source = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'ScreenToGif-2.43.2-x64.msi')
    if (!(Test-Path -LiteralPath $Source -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Source"; return }
    $Clean = Test-MsiDatabaseValidation -Path $Source
    $Clean.Status | Should -BeExactly 'Complete'
    $Clean.HasValidationTable | Should -BeTrue
    $Clean.IsValid | Should -BeTrue
    $Clean.ErrorCount | Should -Be 0
    $Clean.WarningCount | Should -Be 0

    $Broken = Join-Path $TestDrive 'screentogif-broken-fk.msi'
    $Fs = [IO.File]::OpenRead($Source)
    try {
      $CompTable = (Get-MsiTableData -Stream $Fs -Table Component).Tables[0]
      $FirstComp = [string]$CompTable.GetValue(0, 'Component')
    } finally { $Fs.Dispose() }
    $null = Copy-MsiWithStringCellEdit -Path $Source -DestinationPath $Broken -Table Component -Key @{ Component = $FirstComp } -Column Directory_ -Value 'MissingDir' -WarningAction SilentlyContinue

    $After = Test-MsiDatabaseValidation -Path $Broken
    $After.Status | Should -BeExactly 'Complete'
    $After.IsValid | Should -BeFalse
    $After.ErrorCount | Should -Be 1
    $After.Diagnostics[0].Rule | Should -BeExactly 'ForeignKey'
    $After.Diagnostics[0].Table | Should -BeExactly 'Component'
    $After.Diagnostics[0].Column | Should -BeExactly 'Directory_'
    $After.Diagnostics[0].Value | Should -BeExactly 'MissingDir'
  }
}
