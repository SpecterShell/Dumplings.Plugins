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

  It 'does not skip a first matching record with a zero or saturated count' -ForEach @(
    @{ RefCount = 0; Why = '*count is zero*' }
    @{ RefCount = 65535; Why = '*count is saturated*' }
  ) {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61), [byte[]]@(0x61)) @($RefCount, 1)
    { Invoke-PoolPlan $Fixture @('miss', 'a') } | Should -Throw -ExpectedMessage $Why
  }

  It 'rejects saturation of an appended reference count' {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61)) @(1)
    $Added = [string[]]::new(65536)
    [Array]::Fill[string]($Added, 'new')
    { Invoke-PoolPlan $Fixture $Added } | Should -Throw -ExpectedMessage '*count is saturated*'
  }

  It 'emits no pool patches for a net-zero count, including a saturated reference' {
    $Fixture = New-TestMsiStringPoolMember 1252 @([byte[]]@(0x61), [byte[]]@(0x62)) @(65535, 2) -SampleId 5 -OtherId 6
    $Plan = Invoke-PoolPlan -Fixture $Fixture -Added @('b', 'a') -Removed @(5, 6)
    $Plan.AddedIds | Should -Be @(6, 5)
    $Plan.Patches.Count | Should -Be 0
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
}
