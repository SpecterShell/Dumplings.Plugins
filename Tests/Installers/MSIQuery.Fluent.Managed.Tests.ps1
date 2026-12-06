#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table 'Sample'
  Initialize-TestMsiTableDataGuard
}

Describe 'Portable fluent MSI query plans' {
  It 'creates a public plan and uses the same bounds when Read receives only the stream' {
    $Plan = (New-MsiTableQuery -Table Sample).OrderBy('Seq').Select('Code').Skip(1).Take(1)
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Stream.Position = 13
      $Default = $Plan.Read($Stream)
      $Explicit = $Plan.Read($Stream, 0, $null, 8MB)
      $Default.Tables[0].GetValue(0, 'Code') | Should -BeExactly 'beta'
      (ConvertTo-Json -InputObject $Default -Depth 8 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $Explicit -Depth 8 -Compress)
      $Stream.Position | Should -Be 13
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'matches the existing evaluator on a guarded member with <Width>-byte string IDs' -ForEach @(
    @{ Width = 2 }, @{ Width = 3 }
  ) {
    $Member = New-TestMsiTableDataMember -Width $Width
    $Offset = 29
    $Wrapped = [byte[]]::new($Offset + $Member.Bytes.Length + 31)
    $Member.Bytes.CopyTo($Wrapped, $Offset)
    $Plan = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample').
    Where('Count', 'IsNotNull').Where('Score', 'Lt', [long]0).OrderBy('Seq', $true).Select('Seq', 'Code', 'Blob').Take(1)
    $LegacyStream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Wrapped, $Offset, $Offset + $Member.RegularStreamsOffset)
    $FluentStream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Wrapped, $Offset, $Offset + $Member.RegularStreamsOffset)
    try {
      $LegacyStream.Position = $FluentStream.Position = 7
      $Legacy = Find-MsiTableRow -Stream $LegacyStream -Offset $Offset -Length $Member.Bytes.Length -Table Sample -Column Seq, Code, Blob -Filter @(
        @{ Column = 'Count'; Operator = 'IsNotNull' }
        @{ Column = 'Score'; Operator = 'Lt'; Value = [long]0 }
      ) -OrderBy @{ Column = 'Seq'; Descending = $true } -Limit 1
      $Fluent = $Plan.Read($FluentStream, $Offset, $Member.Bytes.Length, 8MB)
      $Fluent.Status | Should -BeExactly 'Complete' -Because $Fluent.Diagnostic
      $Fluent.BytesRead | Should -Be $FluentStream.BytesRead
      $Fluent.BytesRead | Should -Be $LegacyStream.BytesRead
      (ConvertTo-Json -InputObject $Fluent -Depth 10 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $Legacy -Depth 10 -Compress)
      $FluentStream.Position | Should -Be 7
      $FluentStream.CanRead | Should -BeTrue
    } finally { $FluentStream.Dispose(); $LegacyStream.Dispose() }
  }

  It 'reuses independent branches, snapshots caller columns and does not reuse mutable result rows' {
    $Base = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample').Where('Count', 'IsNotNull')
    $Names = [string[]]@('Code', 'Count')
    $Left = $Base.Where('Code', 'Eq', 'alpha').Select($Names)
    $Right = $Base.Where('Code', 'Eq', 'gamma').Select('Code')
    $Names[0] = 'Missing'
    $Source = (New-TestMsiTableDataMember).Bytes
    $A = [IO.MemoryStream]::new($Source, $false)
    $B = [IO.MemoryStream]::new($Source, $false)
    try {
      $First = $Left.Read($A).Tables[0]
      $First.Columns.Name | Should -BeExactly @('Code', 'Count')
      $First.Rows[0][0] = 'mutated'
      $Right.Read($B).Tables[0].GetValue(0, 'Code') | Should -BeExactly 'gamma'
      $Left.Read($B).Tables[0].GetValue(0, 'Code') | Should -BeExactly 'alpha'
      $Base.Read($A).Tables[0].Rows.Count | Should -Be 2
    } finally { $B.Dispose(); $A.Dispose() }
  }

  It 'sorts nulls and secondary keys before paging and keeps unmatched ties in source order' {
    $Member = New-TestMsiTableDataMember
    Set-TestMsiTableDataUInt $Member.Bytes ($Member.SampleOffset + 3 * 10 + 4) 0 2
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      $Ordered = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample').OrderBy('Label').Select('Code')
      $Ordered.Skip(1).Take(1).Read($Stream).Tables[0].GetValue(0, 'Code') | Should -BeExactly 'gamma'
      $Multi = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample').OrderBy('Label').ThenBy('Code', $true).Select('Code')
      $Multi.Skip(1).Take(1).Read($Stream).Tables[0].GetValue(0, 'Code') | Should -BeExactly 'beta'
      $Multi.Skip([int]::MaxValue).Read($Stream).Tables[0].Rows.Count | Should -Be 0
      $Multi.Take(0).Read($Stream).Tables[0].Columns.Name | Should -BeExactly 'Code'
    } finally { $Stream.Dispose() }
  }

  It 'applies Skip only to matching rows in source order when no sorting is requested' {
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Plan = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample').Where('Count', 'IsNotNull').Select('Code')
      $Plan.Skip(1).Take(1).Read($Stream).Tables[0].GetValue(0, 'Code') | Should -BeExactly 'gamma'
      $Plan.Skip([int]::MaxValue).Read($Stream).Tables[0].Rows.Count | Should -Be 0
    } finally { $Stream.Dispose() }
  }

  It 'matches direct scalar comparison semantics for <Description>' -ForEach @(
    @{ Description = 'ordinal Eq'; Column = 'Code'; Operator = 'Eq'; Value = 'ALPHA'; ExpectedCount = 0 }
    @{ Description = 'null never satisfies Ne'; Column = 'Label'; Operator = 'Ne'; Value = 'last'; ExpectedCount = 1 }
    @{ Description = 'signed Lt'; Column = 'Seq'; Operator = 'Lt'; Value = [short]0; ExpectedCount = 1 }
    @{ Description = 'inclusive Le'; Column = 'Seq'; Operator = 'Le'; Value = [long]0; ExpectedCount = 2 }
    @{ Description = 'signed Gt'; Column = 'Seq'; Operator = 'Gt'; Value = [uint32]0; ExpectedCount = 1 }
    @{ Description = 'inclusive Ge'; Column = 'Seq'; Operator = 'Ge'; Value = [long]0; ExpectedCount = 2 }
    @{ Description = 'binary IsNull'; Column = 'Blob'; Operator = 'IsNull'; ExpectedCount = 2 }
    @{ Description = 'binary IsNotNull'; Column = 'Blob'; Operator = 'IsNotNull'; ExpectedCount = 1 }
  ) {
    $Plan = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample')
    $Filter = @{ Column = $Column; Operator = $Operator }
    if ($Operator -in 'IsNull', 'IsNotNull') {
      $Plan = $Plan.Where($Column, $Operator)
    } else {
      $Plan = $Plan.Where($Column, $Operator, $Value)
      $Filter.Value = $Value
    }
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Fluent = $Plan.Select('Code').Read($Stream)
      $Legacy = Find-MsiTableRow $Stream -Table Sample -Column Code -Filter $Filter
      $Fluent.Tables[0].Rows.Count | Should -Be $ExpectedCount
      (ConvertTo-Json -InputObject $Fluent -Depth 8 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $Legacy -Depth 8 -Compress)
    } finally { $Stream.Dispose() }
  }

  It 'rejects <Operation> rather than reordering the plan' -ForEach @(
    @{ Operation = 'Where after OrderBy'; Chain = { param($Q) $Q.OrderBy('Seq').Where('Code', 'Eq', 'alpha') } }
    @{ Operation = 'Where after Select'; Chain = { param($Q) $Q.Select('Code').Where('Code', 'Eq', 'alpha') } }
    @{ Operation = 'Where after Take'; Chain = { param($Q) $Q.Take(1).Where('Code', 'Eq', 'alpha') } }
    @{ Operation = 'OrderBy after Skip'; Chain = { param($Q) $Q.Skip(1).OrderBy('Code') } }
    @{ Operation = 'repeated OrderBy'; Chain = { param($Q) $Q.OrderBy('Code').OrderBy('Seq') } }
    @{ Operation = 'ThenBy without OrderBy'; Chain = { param($Q) $Q.ThenBy('Code') } }
    @{ Operation = 'ThenBy after Select'; Chain = { param($Q) $Q.OrderBy('Code').Select('Code').ThenBy('Seq') } }
    @{ Operation = 'repeated Select'; Chain = { param($Q) $Q.Select('Code').Select('Code') } }
    @{ Operation = 'repeated Skip'; Chain = { param($Q) $Q.Skip(1).Skip(1) } }
    @{ Operation = 'Skip after Take'; Chain = { param($Q) $Q.Take(1).Skip(1) } }
    @{ Operation = 'repeated Take'; Chain = { param($Q) $Q.Take(1).Take(1) } }
  ) {
    $Plan = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample')
    { & $Chain $Plan } | Should -Throw '*is not valid at this stage*'
  }

  It 'rejects invalid <Description> at construction without a stream' -ForEach @(
    @{ Description = 'operator case'; Chain = { param($Q) $Q.Where('Code', 'eq', 'alpha') }; Message = '*Unsupported MSI filter operator*' }
    @{ Description = 'omitted scalar'; Chain = { param($Q) $Q.Where('Code', 'Eq') }; Message = '*requires a Value*' }
    @{ Description = 'explicit null scalar'; Chain = { param($Q) $Q.Where('Code', 'Eq', $null) }; Message = '*requires a Value*' }
    @{ Description = 'explicit null for null check'; Chain = { param($Q) $Q.Where('Code', 'IsNull', $null) }; Message = '*takes no Value*' }
    @{ Description = 'mutable operand'; Chain = { param($Q) $Q.Where('Code', 'Eq', @{}) }; Message = '*integral value*' }
    @{ Description = 'duplicate column'; Chain = { param($Q) $Q.Select('Code', 'Code') }; Message = '*no duplicates*' }
    @{ Description = 'negative skip'; Chain = { param($Q) $Q.Skip(-1) }; Message = '*out of the range*' }
    @{ Description = 'excessive take'; Chain = { param($Q) $Q.Take(65537) }; Message = '*out of the range*' }
  ) {
    $Plan = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample')
    { & $Chain $Plan } | Should -Throw $Message
  }

  It 'bounds each set of criteria without altering the existing plan' {
    $Filters = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample')
    $Keys = $Filters.OrderBy('Code')
    for ($Index = 0; $Index -lt 64; $Index++) {
      $Filters = $Filters.Where('Code', 'IsNotNull')
      if ($Index -ne 0) { $Keys = $Keys.ThenBy('Code') }
    }
    { $Filters.Where('Code', 'IsNotNull') } | Should -Throw '*At most 64*'
    { $Keys.ThenBy('Code') } | Should -Throw '*At most 64*'
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Filters.Read($Stream).Tables[0].Rows.Count | Should -Be 3
      $Keys.Read($Stream).Tables[0].Rows.Count | Should -Be 3
    } finally { $Stream.Dispose() }
  }

  It 'restores position after typed binding errors and rejects wrong name case, types and binary sorts' {
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Stream.Position = 21
      $Base = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample')
      { $Base.Select('code').Read($Stream) } | Should -Throw '*Unknown MSI query column*'
      { $Base.Where('Seq', 'Eq', '0').Read($Stream) } | Should -Throw '*integral value*'
      { $Base.OrderBy('Blob').Read($Stream) } | Should -Throw '*does not support sorting*'
      $Stream.Position | Should -Be 21
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'returns structured incomplete evidence without rows for wrong-case table, budget and malformed data even with Take(0)' {
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember -BinaryMarker 2).Bytes, $false)
    try {
      $Stream.Position = 11
      $Missing = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('sample').Read($Stream)
      $Base = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample').Take(0)
      $Budget = $Base.Read($Stream, 0, $null, 512)
      $Malformed = $Base.Read($Stream)
      foreach ($Result in $Missing, $Budget, $Malformed) {
        $Result.Status | Should -BeExactly 'Incomplete'
        $Result.EvidenceOnly | Should -BeTrue
        $Result.Diagnostic | Should -Not -BeNullOrEmpty
        $Result.Tables | Should -BeNullOrEmpty
      }
      $Missing.Reason | Should -BeExactly 'MissingTable'
      $Budget.Reason | Should -BeExactly 'LimitExceeded'
      $Malformed.Reason | Should -BeExactly 'Malformed'
      $Stream.Position | Should -Be 11
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'matches a bounded native Windows Installer query without running the package' -Skip:(-not $IsWindows) {
    . (Join-Path $PSScriptRoot '../Support/MsiRowWriteFixture.ps1')
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $null = [Reflection.Assembly]::LoadFrom((Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
    }
    $Path = Join-Path $TestDrive 'oracle.msi'
    New-RowWriteDatabase $Path
    $Hash = (Get-FileHash -LiteralPath $Path).Hash
    $Expected = @(Read-NativeRows $Path 'SELECT `Label`, `Id`, `Small` FROM `Sample` WHERE `Id` >= 1 ORDER BY `Id`')
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Plan = [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From('Sample').Where('Id', 'Ge', 1).
      OrderBy('Id').Select('Label', 'Id', 'Small').Skip(1).Take(1)
      $Result = $Plan.Read($Stream)
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Expected.Count | Should -Be 2
      (ConvertTo-Json -InputObject $Result.Tables[0].Rows -Depth 8 -Compress) |
        Should -BeExactly (ConvertTo-Json -InputObject @(, $Expected[1]) -Depth 8 -Compress)
    } finally { $Stream.Dispose() }
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $Hash
  }
}
