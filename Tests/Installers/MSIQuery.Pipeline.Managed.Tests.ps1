#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $ModulePath = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1'
  Import-Module $ModulePath -ErrorAction Stop -WarningAction Stop
}

Describe 'MSI query plan pipeline commands' {
  It 'exposes help and parameter metadata before any plan is needed' {
    foreach ($Name in 'Where-MsiRow', 'Sort-MsiRow', 'Select-MsiColumn') {
      (Get-Command $Name -ErrorAction Stop).Parameters.Keys | Should -Contain 'Query'
      (Get-Help $Name).Synopsis | Should -Match 'plan'
    }
    (Get-Alias Where).Definition | Should -BeExactly 'Where-Object'
    (Get-Alias Sort).Definition | Should -BeExactly 'Sort-Object'
    (Get-Alias Select).Definition | Should -BeExactly 'Select-Object'
  }

  It 'emits no plans for an empty pipeline' {
    @(@() | Where-MsiRow Code IsNotNull | Sort-MsiRow Code | Select-MsiColumn Code) | Should -HaveCount 0
  }

  It 'emits exactly one new plan per stage and leaves the input branches unchanged' {
    $Base = New-MsiTableQuery -Table Sample
    $Filtered = @($Base | Where-MsiRow Code Eq alpha)
    $Sorted = @($Filtered[0] | Sort-MsiRow Code, Seq)
    $Projected = @($Sorted[0] | Select-MsiColumn Seq, Code)
    foreach ($StageOutput in @(, $Filtered; , $Sorted; , $Projected)) {
      $StageOutput | Should -HaveCount 1
      $StageOutput[0] | Should -BeOfType ([Dumplings.WindowsInstaller.Partial.MsiFluentQuery])
      [object]::ReferenceEquals($Base, $StageOutput[0]) | Should -BeFalse
    }

    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      (Select-MsiColumn -Query $Base -Column Code).Read($Stream).Tables[0].Rows.Count | Should -Be 3
      $Filtered[0].Read($Stream).Tables[0].Columns.Name | Should -Be @( 'Code', 'Seq', 'Blob', 'Score', 'Label', 'Count' )
      $Projected[0].Read($Stream).Tables[0].Columns.Ordinal | Should -Be @(2, 1)
      $Projected[0].Read($Stream).Tables[0].GetValue(0, 'Code') | Should -BeExactly 'alpha'
    } finally { $Stream.Dispose() }
  }

  It 'preserves plan count and order across filtering, multi-key sort and projection' {
    $Plans = @('Sample', 'Good', 'Missing' | ForEach-Object { New-MsiTableQuery -Table $_ })
    $Outputs = @($Plans | Where-MsiRow Code IsNotNull | Sort-MsiRow Code, Code | Select-MsiColumn Code)
    $Outputs | Should -HaveCount 3
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Stream.Position = 7
      $Outputs[0].Read($Stream).Tables[0].Name | Should -BeExactly 'Sample'
      $Outputs[1].Read($Stream).Tables[0].Name | Should -BeExactly 'Good'
      $Missing = $Outputs[2].Read($Stream)
      $Missing.Status | Should -BeExactly 'Incomplete'
      $Missing.Reason | Should -BeExactly 'MissingTable'
      $Missing.Tables | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 7
    } finally { $Stream.Dispose() }
  }

  It 'uses ascending and descending keys in priority order and applies paging only at Read' {
    $Member = New-TestMsiTableDataMember
    Set-TestMsiTableDataUInt $Member.Bytes ($Member.SampleOffset + 3 * 10 + 4) 0 2
    $Plan = New-MsiTableQuery -Table Sample | Sort-MsiRow Label | Sort-MsiRow Code -Descending -ThenBy | Select-MsiColumn Code
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      $Result = $Plan.Skip(1).Take(1).Read($Stream)
      $Result.Tables[0].GetValue(0, 'Code') | Should -BeExactly 'beta'
    } finally { $Stream.Dispose() }
  }

  It 'rejects <Scenario> instead of changing the plan order' -ForEach @(
    @{ Scenario = 'filtering after a sort'; Build = { New-MsiTableQuery Sample | Sort-MsiRow Seq | Where-MsiRow Code IsNotNull } },
    @{ Scenario = 'restarting a sort'; Build = { New-MsiTableQuery Sample | Sort-MsiRow Seq | Sort-MsiRow Code } },
    @{ Scenario = 'appending the first sort key'; Build = { New-MsiTableQuery Sample | Sort-MsiRow Code -ThenBy } },
    @{ Scenario = 'projecting after paging'; Build = { (New-MsiTableQuery Sample).Take(1) | Select-MsiColumn Code } }
  ) {
    { & $Build } | Should -Throw -ExpectedMessage '*is not valid at this stage*'
  }

  It 'distinguishes omitted from explicit null filter values without accepting callbacks' {
    $Base = New-MsiTableQuery Sample
    $Filtered = $Base | Where-MsiRow Label IsNull
    { $Base | Where-MsiRow Label IsNull -Value $null } | Should -Throw -ExpectedMessage '*takes no Value*'
    { $Base | Where-MsiRow Label Eq } | Should -Throw -ExpectedMessage '*requires a Value*'
    { $Base | Where-MsiRow Label eq 'last' } | Should -Throw -ExpectedMessage '*Unsupported MSI filter operator*'
    { $Base | Where-MsiRow Label Eq { throw 'Must not execute' } } | Should -Throw -ExpectedMessage '*integral value*'
    { [pscustomobject]@{ Label = 'last' } | Select-MsiColumn Label } | Should -Throw -ExpectedMessage '*not materialized rows*'
    $Stream = [IO.MemoryStream]::new((New-TestMsiTableDataMember).Bytes, $false)
    try {
      $Filtered.Read($Stream).Tables[0].GetValue(0, 'Code') | Should -BeExactly 'beta'
      $WrongType = $Base | Where-MsiRow Seq Eq '0'
      { $WrongType.Read($Stream) } | Should -Throw -ExpectedMessage '*integral value*'
    } finally { $Stream.Dispose() }
  }

  It 'matches a paged native Windows Installer query with typed nullable cells' -Skip:(-not $IsWindows) {
    . (Join-Path $PSScriptRoot '../Support/MsiRowWriteFixture.ps1')
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $null = [Reflection.Assembly]::LoadFrom((Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
    }
    $Path = Join-Path $TestDrive 'pipeline-native-oracle.msi'
    New-RowWriteDatabase $Path
    $Hash = (Get-FileHash -LiteralPath $Path).Hash
    $Native = @(Read-NativeRows $Path 'SELECT `Label`, `Id`, `Small` FROM `Sample` WHERE `Id` >= 1 ORDER BY `Id`')
    $Native | Should -HaveCount 2
    $Plan = New-MsiTableQuery -Table Sample | Where-MsiRow Id Ge 1 | Sort-MsiRow Id | Select-MsiColumn Label, Id, Small
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Managed = $Plan.Skip(1).Take(1).Read($Stream)
      $Managed.Status | Should -BeExactly 'Complete' -Because $Managed.Diagnostic
      (ConvertTo-Json -InputObject $Managed.Tables[0].Rows -Depth 8 -Compress) |
        Should -BeExactly (ConvertTo-Json -InputObject @(, $Native[1]) -Depth 8 -Compress)
    } finally { $Stream.Dispose() }
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $Hash
  }

  It 'allows 62-character and rejects 63-character logical binary stream names in MsiQueryReader projection' {
    function New-BinaryQueryMsi ([string]$KeyValue) {
      # Table 'Blob' (4) + '.' (1) + KeyValue + '.' (1) + NULL nullable key part -> 6 + KeyValue.Length chars.
      $Columns = @(
        @('Blob', 1, 'KeyA', 0x2D40),
        @('Blob', 2, 'KeyB', 0x3D40), # nullable string primary key (0x1000 | 0x2000)
        @('Blob', 3, 'Data', 0x1900)
      )
      $Catalog = New-TestMsiTableDataCatalog -Names @('Blob') -ColumnRows $Columns -Width 2 -Strings @('Blob', 'KeyA', 'KeyB', 'Data', $KeyValue)
      # Column-major table data for 1 row: KeyA (2B), KeyB=NULL (0, 2B), Data=1 (2B)
      $TableData = [byte[]]::new(6)
      Set-TestMsiTableDataUInt $TableData 0 $Catalog.Ids[$KeyValue] 2
      Set-TestMsiTableDataUInt $TableData 2 0 2
      Set-TestMsiTableDataUInt $TableData 4 1 2
      (New-TestMsiTableDataCompoundMember -Entries @(
        @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
        @{ Name = '_StringPool'; Start = 0; Data = $Catalog.Pool }
        @{ Name = '_StringData'; Start = 1; Data = $Catalog.StringData }
        @{ Name = '_Tables'; Start = 4; Data = $Catalog.Tables }
        @{ Name = '_Columns'; Start = 5; Data = $Catalog.Columns }
        @{ Name = 'Blob'; Start = 6; Data = $TableData }
      )).Bytes
    }

    # Exact 62 chars: 'Blob.' (5) + 56 + '.' (1) + '' (0) = 62 -> passes and preserves trailing empty nullable segment.
    $OkBytes = New-BinaryQueryMsi ('Q' * 56)
    $OkStream = [IO.MemoryStream]::new($OkBytes, $false)
    try {
      $Res = (New-MsiTableQuery -Table Blob | Select-MsiColumn Data).Read($OkStream)
      $Res.Status | Should -BeExactly 'Complete' -Because $Res.Diagnostic
      $Res.Tables[0].GetValue(0, 'Data').StreamName | Should -BeExactly ('Blob.' + ('Q' * 56) + '.')
    } finally { $OkStream.Dispose() }

    # 63 chars: 'Blob.' (5) + 57 + '.' (1) = 63 -> rejected as Malformed.
    $BadBytes = New-BinaryQueryMsi ('Q' * 57)
    $BadStream = [IO.MemoryStream]::new($BadBytes, $false)
    try {
      $BadRes = (New-MsiTableQuery -Table Blob | Select-MsiColumn Data).Read($BadStream)
      $BadRes.Status | Should -BeExactly 'Incomplete'
      $BadRes.Reason | Should -BeExactly 'Malformed'
      $BadRes.Diagnostic | Should -BeLike '*62-character logical limit*'
    } finally { $BadStream.Dispose() }
  }
}
