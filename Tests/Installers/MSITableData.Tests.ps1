BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $MsiRoot = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $MsiRoot 'Libraries/Installers/MSIPartial.psm1')
  Initialize-TestMsiTableDataGuard

  function Get-NativeMsiTableData ([string]$Path, [string[]]$Names) {
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $null = [Reflection.Assembly]::LoadFrom((Join-Path $MsiRoot 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
    }
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $View = $Database.OpenView('SELECT `Table`, `Number`, `Name`, `Type` FROM `_Columns`')
      try {
        $View.Execute()
        $Schema = @(while ($Record = $View.Fetch()) {
            try {
              [pscustomobject]@{ Table = $Record.GetString(1); Ordinal = $Record.GetInteger(2); Name = $Record.GetString(3); RawType = $Record.GetInteger(4) }
            } finally { $Record.Dispose() }
          })
      } finally { $View.Dispose() }
      foreach ($Name in $Names) {
        $Columns = @($Schema | Where-Object Table -CEQ $Name | Sort-Object Ordinal)
        $Rows = [Collections.Generic.List[object[]]]::new()
        $View = $Database.OpenView(('SELECT * FROM `{0}`' -f $Name))
        try {
          $View.Execute()
          while ($Record = $View.Fetch()) {
            try {
              $Cells = [object[]]::new($Columns.Count)
              foreach ($Column in $Columns) {
                $Ordinal = $Column.Ordinal
                if ($Record.IsNull($Ordinal)) { continue }
                $Cells[$Ordinal - 1] = if ($Column.RawType -band 0x0800) { $Record.GetString($Ordinal) } else { $Record.GetInteger($Ordinal) }
              }
              $Rows.Add($Cells)
            } finally { $Record.Dispose() }
          }
        } finally { $View.Dispose() }
        [pscustomobject]@{ Name = $Name; Columns = $Columns; Rows = $Rows.ToArray() }
      }
    } finally { $Database.Dispose() }
  }
}

Describe 'Opt-in managed MSI table rows' {
  It 'returns only requested tables and decodes complete rows with <Width>-byte string references' -ForEach @(
    @{ Width = 2 }, @{ Width = 3 }
  ) {
    $Member = New-TestMsiTableDataMember -Width $Width
    $Offset = 29
    $Wrapped = [byte[]]::new($Offset + $Member.Bytes.Length + 31)
    $Member.Bytes.CopyTo($Wrapped, $Offset)
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Wrapped, $Offset, $Offset + $Member.RegularStreamsOffset)
    try {
      $Stream.Position = 7
      $Result = Get-MsiTableData -Stream $Stream -Table Good, Sample, Empty -Offset $Offset -Length $Member.Bytes.Length
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Reason | Should -BeNullOrEmpty
      $Result.Diagnostic | Should -BeNullOrEmpty
      $Result.EvidenceOnly | Should -BeTrue
      $Result.BytesRead | Should -Be $Stream.BytesRead
      $Result.BytesRead | Should -BeGreaterThan 0
      $Stream.Position | Should -Be 7
      $Stream.CanRead | Should -BeTrue
      $Result.Tables.Name | Should -BeExactly @('Good', 'Sample', 'Empty')

      $Good, $Sample, $Empty = $Result.Tables
      $Good.Columns.Name | Should -BeExactly 'Code'
      $Good.Rows.Count | Should -Be 1
      $Good.Rows[0][0] | Should -BeExactly 'okay'
      $Empty.Columns.Name | Should -BeExactly 'Code'
      ($Empty.Rows -is [object[][]]) | Should -BeTrue
      $Empty.Rows.Count | Should -Be 0

      $Sample.Columns.Name | Should -BeExactly @('Code', 'Seq', 'Blob', 'Score', 'Label', 'Count')
      $Sample.Columns.Ordinal | Should -Be @(1, 2, 3, 4, 5, 6)
      $Sample.Columns.RawType | Should -Be @(0x2D0C, 0x2502, 0x1900, 0x1104, 0x1F40, 0x1502)
      $Sample.Columns.StorageType | Should -BeExactly @('String', 'Int16', 'Binary', 'Int32', 'String', 'Int16')
      ($Sample.Rows -is [object[][]]) | Should -BeTrue
      $Sample.Rows.Count | Should -Be 3
      foreach ($Row in $Sample.Rows) { $Row.Count | Should -Be 6 }
      $Sample.Rows[0][2].GetType().Name | Should -BeExactly 'MsiBinaryReference'
      $Sample.Rows[0][2].StreamName | Should -BeExactly 'Sample.alpha.-7'
      $Sample.GetValue(2, 'Code') | Should -BeExactly 'gamma'
      $Sample.GetValue(0, 'Score') | Should -Be -2147483647
      ($null -eq $Sample.GetValue(1, 'Label')) | Should -BeTrue
      $Sample.GetValue(0, 'Blob').StreamName | Should -BeExactly 'Sample.alpha.-7'
      foreach ($Index in @(-1, $Sample.Rows.Count)) {
        $Thrown = { $Sample.GetValue($Index, 'Code') } | Should -Throw -PassThru
        $Exception = $Thrown.Exception.GetBaseException()
        $Exception | Should -BeOfType ([ArgumentOutOfRangeException])
        $Exception.ParamName | Should -BeExactly 'row'
      }
      foreach ($Column in 'code', 'Unknown') {
        $Thrown = { $Sample.GetValue(0, $Column) } | Should -Throw -PassThru
        $Exception = $Thrown.Exception.GetBaseException()
        $Exception | Should -BeOfType ([ArgumentException])
        $Exception.ParamName | Should -BeExactly 'column'
      }
      $Expected = @(
        @('alpha', -7, 'Sample.alpha.-7', -2147483647, ('Caf' + [char]233), -32767),
        @('beta', 0, $null, 2147483647, $null, $null),
        @('gamma', 11, $null, $null, 'last', 32767)
      )
      for ($r = 0; $r -lt $Expected.Count; $r++) {
        $Actual = [object[]]$Sample.Rows[$r].Clone()
        if ($null -ne $Actual[2]) { $Actual[2] = $Actual[2].StreamName }
        for ($c = 0; $c -lt $Actual.Count; $c++) {
          if ($null -eq $Expected[$r][$c]) { ($null -eq $Actual[$c]) | Should -BeTrue }
          else {
            $Actual[$c] | Should -BeOfType $Expected[$r][$c].GetType()
            $Actual[$c] | Should -BeExactly $Expected[$r][$c]
          }
        }
      }
    } finally { $Stream.Dispose() }
  }

  It 'reads actual rows for table name "<TableName>"' -ForEach @(
    @{ TableName = 'Odd-Name' }
    @{ TableName = ('Caf' + [char]233) }
    @{ TableName = 'two words' }
  ) {
    $Member = New-TestMsiTableDataMember -GoodTableName $TableName
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      $Result = Get-MsiTableData -Stream $Stream -Table $TableName
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Tables.Count | Should -Be 1
      $Result.Tables[0].Name | Should -BeExactly $TableName
      $Result.Tables[0].Rows.Count | Should -Be 1
      $Result.Tables[0].GetValue(0, 'Code') | Should -BeExactly 'okay'
    } finally { $Stream.Dispose() }
  }

  It 'returns no tables if a later requested table is not declared' {
    $Member = New-TestMsiTableDataMember
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      $Stream.Position = 73
      $Result = Get-MsiTableData -Stream $Stream -Table Good, Missing
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly 'MissingTable'
      $Result.Diagnostic | Should -Match 'Missing'
      $Result.EvidenceOnly | Should -BeTrue
      $Result.Tables | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 73
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'rejects <Problem> without returning the valid requested table' -ForEach @(
    @{ Problem = 'an incomplete column vector'; Width = 2; Mutation = 'PartialRow' }
    @{ Problem = 'an incomplete _Columns row with 24-bit references'; Width = 3; Mutation = 'PartialCatalog' }
    @{ Problem = 'a dangling row string reference'; Width = 2; Mutation = 'DanglingRef' }
    @{ Problem = 'a dangling 24-bit row string reference'; Width = 3; Mutation = 'DanglingRef' }
    @{ Problem = 'a NULL binary row key'; Width = 2; Mutation = 'NullKey' }
    @{ Problem = 'a noncanonical binary stream marker'; Width = 2; Marker = 2 }
  ) {
    $Member = New-TestMsiTableDataMember -Width $Width -BinaryMarker ($Marker ?? 1)
    switch ($Mutation) {
      PartialRow { Set-TestMsiTableDataUInt $Member.Bytes $Member.SampleSizeOffset ($Member.SampleLength - 1) 4 }
      PartialCatalog { Set-TestMsiTableDataUInt $Member.Bytes $Member.ColumnsSizeOffset ($Member.ColumnsLength - 1) 4 }
      DanglingRef { Set-TestMsiTableDataUInt $Member.Bytes $Member.SampleOffset ($Width -eq 3 ? 65537 : 999) $Width }
      NullKey { Set-TestMsiTableDataUInt $Member.Bytes $Member.SampleOffset 0 $Width }
    }
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      $Stream.Position = 71
      $Result = Get-MsiTableData -Stream $Stream -Table Good, Sample
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly 'Malformed'
      $Result.Diagnostic | Should -Not -BeNullOrEmpty
      if ($null -ne $Marker) { $Result.Diagnostic | Should -Match 'noncanonical stream marker' }
      $Result.Tables | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 71
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'enforces total bytes read and the explicit member length even when the suffix is readable' {
    $Member = New-TestMsiTableDataMember
    $MemberLength = 3072
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Member.Bytes, 0, $MemberLength)
    try {
      $Stream.Position = 17
      $Limited = Get-MsiTableData -Stream $Stream -Table Good, Sample -MaximumReadBytes 512
      $Limited.Status | Should -BeExactly 'Incomplete'
      $Limited.Reason | Should -BeExactly 'LimitExceeded'
      $Limited.BytesRead | Should -Be 512
      $Limited.Tables | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 17
      $Before = $Stream.BytesRead
      $Truncated = Get-MsiTableData -Stream $Stream -Table Good, Sample -Length $MemberLength
      $Truncated.Status | Should -BeExactly 'Incomplete'
      $Truncated.Reason | Should -BeExactly 'Truncated'
      $Truncated.BytesRead | Should -Be ($Stream.BytesRead - $Before)
      $Truncated.Tables | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 17
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'matches native DTF <Coverage> rows for <FileName>' -Skip:(-not $IsWindows) -ForEach @(
    @{
      FileName = 'ScreenToGif-2.43.2-x64.msi'; Hash = '37AA0A58DAEAFBB068ED5039D93892399A25568610B63B7D1E6C3F007D10B8CC'
      Coverage = 'standard table'; CustomTables = @()
    }
    @{
      FileName = 'Cisco.NetworkRecordingPlayer.x86.msi'; Hash = 'BBA842EA1B003EA134F5F113C9C74DBF729AA0CC0EC3617E9673380DA92B5175'
      Coverage = 'standard and custom table'; CustomTables = @('ISComponentExtended', 'ISCustomActionReference')
    }
  ) {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath $FileName)
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Path"; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly $Hash
    $Names = @('Directory', 'Component', 'Property') + $CustomTables
    $Native = @(Get-NativeMsiTableData -Path $Path -Names $Names)
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Stream.Position = 127
      $Managed = Get-MsiTableData -Stream $Stream -Table $Names
      $Managed.Status | Should -BeExactly 'Complete' -Because $Managed.Diagnostic
      $Managed.Tables.Name | Should -BeExactly $Names
      $Managed.BytesRead | Should -BeLessThan $Stream.Length
      $Stream.Position | Should -Be 127
      foreach ($Table in $Managed.Tables) {
        $Expected = $Native | Where-Object Name -CEQ $Table.Name
        $Table.Columns.Name | Should -BeExactly $Expected.Columns.Name
        $Table.Columns.Ordinal | Should -Be $Expected.Columns.Ordinal
        $Table.Columns.RawType | Should -Be $Expected.Columns.RawType
        $Expected.Rows.Count | Should -BeGreaterThan 0
        $Table.Rows.Count | Should -Be $Expected.Rows.Count
        $ExpectedRows = @(foreach ($Row in $Expected.Rows) { ConvertTo-Json -InputObject $Row -Compress })
        $ActualRows = @(foreach ($Row in $Table.Rows) { ConvertTo-Json -InputObject $Row -Compress })
        Compare-Object -ReferenceObject $ExpectedRows -DifferenceObject $ActualRows -CaseSensitive | Should -BeNullOrEmpty -Because $Table.Name
        if ($CustomTables -ccontains $Table.Name) {
          $ProjectedRows = @(for ($i = 0; $i -lt $Table.Rows.Count; $i++) {
              $Cells = [object[]]::new($Expected.Columns.Count)
              foreach ($Column in $Expected.Columns) { $Cells[$Column.Ordinal - 1] = $Table.GetValue($i, $Column.Name) }
              ConvertTo-Json -InputObject $Cells -Compress
            })
          Compare-Object -ReferenceObject $ExpectedRows -DifferenceObject $ProjectedRows -CaseSensitive | Should -BeNullOrEmpty -Because "$($Table.Name) named lookup"
        }
      }
    } finally { $Stream.Dispose() }
  }
}
