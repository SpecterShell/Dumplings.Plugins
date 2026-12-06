BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $MsiModule = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1'
  Import-Module $MsiModule -ErrorAction Stop
  Initialize-TestMsiTableDataGuard
}

Describe 'Portable structured MSI queries' {
  It 'projects typed columns and filters and limits a bounded MSI member with <Width>-byte string IDs' -ForEach @(
    @{ Width = 2 }, @{ Width = 3 }
  ) {
    $Member = New-TestMsiTableDataMember -Width $Width
    $Offset = 29
    $Wrapped = [byte[]]::new($Offset + $Member.Bytes.Length + 31)
    $Member.Bytes.CopyTo($Wrapped, $Offset)
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Wrapped, $Offset, $Offset + $Member.RegularStreamsOffset)
    try {
      $Stream.Position = 7
      $Result = Find-MsiTableRow -Stream $Stream -Offset $Offset -Length $Member.Bytes.Length -Table Sample -Column Seq, Code, Blob -Filter @(
        @{ Column = 'Count'; Operator = 'IsNotNull' }
        @{ Column = 'Score'; Operator = 'Lt'; Value = [long]0 }
      ) -OrderBy @{ Column = 'Seq'; Descending = $true } -Limit 1
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.BytesRead | Should -Be $Stream.BytesRead
      $Stream.Position | Should -Be 7
      $Stream.CanRead | Should -BeTrue
      $Query = $Result.Tables[0]
      $Query.Columns.Name | Should -BeExactly @('Seq', 'Code', 'Blob')
      $Query.Columns.Ordinal | Should -Be @(2, 1, 3)
      $Query.Rows.Count | Should -Be 1
      $Query.GetValue(0, 'Seq') | Should -BeOfType ([int])
      $Query.GetValue(0, 'Seq') | Should -Be -7
      $Query.GetValue(0, 'Code') | Should -BeExactly 'alpha'
      $Query.GetValue(0, 'Blob').StreamName | Should -BeExactly 'Sample.alpha.-7'
    } finally { $Stream.Dispose() }
  }

  It 'sorts before limiting, with numeric order, explicit null ordering and source-order ties' {
    $Member = New-TestMsiTableDataMember
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      $Order = @(@{ Column = 'Score'; Descending = $true }, @{ Column = 'Code' })
      $Table = (Find-MsiTableRow $Stream -Table Sample -Column Code -OrderBy $Order -Limit 2).Tables[0]
      $Table.GetValue(0, 'Code') | Should -BeExactly 'beta'
      $Table.GetValue(1, 'Code') | Should -BeExactly 'alpha'
      $Table = (Find-MsiTableRow $Stream -Table Sample -Column Code -OrderBy @{ Column = 'Label' } -Limit 1).Tables[0]
      $Table.GetValue(0, 'Code') | Should -BeExactly 'beta'
      # Force two NULL labels to exercise secondary keys and the final source order tie-break.
      Set-TestMsiTableDataUInt $Member.Bytes ($Member.SampleOffset + 3 * 10 + 4) 0 2
      $Table = (Find-MsiTableRow $Stream -Table Sample -Column Code -OrderBy @{ Column = 'Label' }).Tables[0]
      $Table.GetValue(0, 'Code') | Should -BeExactly 'beta'
      $Table.GetValue(1, 'Code') | Should -BeExactly 'gamma'
      $Order = @(@{ Column = 'Label' }, @{ Column = 'Code'; Descending = $true })
      $Table = (Find-MsiTableRow $Stream -Table Sample -Column Code -OrderBy $Order).Tables[0]
      $Table.GetValue(0, 'Code') | Should -BeExactly 'gamma'
    } finally { $Stream.Dispose() }
  }

  It 'uses ordinal string matching, does not match nulls with Ne, and can return only schema' {
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Table = (Find-MsiTableRow $Stream -Table Sample -Filter @{ Column = 'Code'; Operator = 'Eq'; Value = 'ALPHA' }).Tables[0]
      $Table.Rows.Count | Should -Be 0
      $Table = (Find-MsiTableRow $Stream -Table Sample -Filter @{ Column = 'Label'; Operator = 'Ne'; Value = 'last' }).Tables[0]
      $Table.Rows.Count | Should -Be 1
      $Table.GetValue(0, 'Code') | Should -BeExactly 'alpha'
      $Table = (Find-MsiTableRow $Stream -Table Sample -Filter @{ Column = 'Blob'; Operator = 'IsNull' }).Tables[0]
      $Table.Rows.Count | Should -Be 2
      $Table.GetValue(0, 'Code') | Should -BeExactly 'beta'
      $Table = (Find-MsiTableRow $Stream -Table Sample -Column Code -Limit 0).Tables[0]
      $Table.Columns.Name | Should -BeExactly 'Code'
      $Table.Rows.Count | Should -Be 0
    } finally { $Stream.Dispose() }
  }

  It 'rejects invalid <Description> without PowerShell coercion or partial output' -ForEach @(
    @{ Description = 'numeric string'; Arguments = @{ Filter = @{ Column = 'Seq'; Operator = 'Eq'; Value = '0' } }; Message = '*integral value*' }
    @{ Description = 'NULL comparison'; Arguments = @{ Filter = @{ Column = 'Code'; Operator = 'Eq'; Value = $null } }; Message = '*requires a string*' }
    @{ Description = 'operator'; Arguments = @{ Filter = @{ Column = 'Code'; Operator = 'LIKE'; Value = '%' } }; Message = '*Unsupported MSI filter operator*' }
    @{ Description = 'criterion attribute'; Arguments = @{ Filter = @{ Column = 'Code'; Operator = 'IsNull'; Other = 1 } }; Message = '*Unknown or duplicate MSI query option*' }
    @{ Description = 'NULL operand'; Arguments = @{ Filter = @{ Column = 'Code'; Operator = 'IsNull'; Value = $null } }; Message = '*takes no Value*' }
    @{ Description = 'column case'; Arguments = @{ Column = 'code' }; Message = '*Unknown MSI query column*' }
    @{ Description = 'duplicate projection'; Arguments = @{ Column = @('Code', 'Code') }; Message = '*no duplicates*' }
    @{ Description = 'sort direction'; Arguments = @{ OrderBy = @{ Column = 'Code'; Descending = 'false' } }; Message = '*must be a Boolean*' }
    @{ Description = 'binary sorting'; Arguments = @{ OrderBy = @{ Column = 'Blob' } }; Message = '*does not support sorting*' }
  ) {
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Stream.Position = 37
      { Find-MsiTableRow $Stream -Table Sample @Arguments } | Should -Throw -ExpectedMessage $Message
      $Stream.Position | Should -Be 37
    } finally { $Stream.Dispose() }
  }

  It 'returns no rows for read failures and does not accept SQL' {
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Missing = Find-MsiTableRow $Stream -Table Missing
      $Missing.Status | Should -BeExactly 'Incomplete'
      $Missing.Reason | Should -BeExactly 'MissingTable'
      $Missing.Tables | Should -BeNullOrEmpty
      $Budget = Find-MsiTableRow $Stream -Table Sample -MaximumReadBytes 512
      $Budget.Reason | Should -BeExactly 'LimitExceeded'
      $Budget.Tables | Should -BeNullOrEmpty
      { Find-MsiTableRow $Stream -Table Sample -Sql 'SELECT * FROM Sample' } | Should -Throw
    } finally { $Stream.Dispose() }
  }

  It 'queries ProductName from the pinned ScreenToGif installer without Windows Installer' {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'ScreenToGif-2.43.2-x64.msi')
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Path"; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly '37AA0A58DAEAFBB068ED5039D93892399A25568610B63B7D1E6C3F007D10B8CC'
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Result = Find-MsiTableRow $Stream -Table Property -Column Value -Filter @{ Column = 'Property'; Operator = 'Eq'; Value = 'ProductName' }
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Tables[0].Rows.Count | Should -Be 1
      $Result.Tables[0].GetValue(0, 'Value') | Should -BeExactly 'ScreenToGif'
      $Result.BytesRead | Should -BeLessThan $Stream.Length
    } finally { $Stream.Dispose() }
  }
}
