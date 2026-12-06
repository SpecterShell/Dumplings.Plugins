#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
  Initialize-TestCompoundStorage

  function New-CompatibilityFixture {
    param (
      [string]$Directory,
      [string]$Authored,
      [string]$Target,
      [object]$Value = 'hello',
      [string]$AuthoredKey = 'CHAR(12) NOT NULL',
      [string]$TargetKey = 'CHAR(12) NOT NULL',
      [int]$CodePage = 1252,
      [switch]$Duplicate,
      [switch]$Empty,
      [switch]$Suffix,
      [switch]$NullKey
    )
    $Files = [pscustomobject]@{
      Source      = (Join-Path $Directory source.msi)
      Changed     = (Join-Path $Directory changed.msi)
      Transform   = (Join-Path $Directory edit.mst)
      Native      = (Join-Path $Directory native.msi)
      Destination = (Join-Path $Directory managed.msi)
    }
    New-TestTransformDatabase $Files.Source -CodePage $CodePage
    [IO.File]::Copy($Files.Source, $Files.Changed)
    $Create = 'CREATE TABLE `Extra` (`Id` {0}, `Caption` {1}, `Count` SHORT PRIMARY KEY `Id`)'
    Edit-TestTransformDatabase $Files.Changed {
      param($Db)
      $Db.Execute(($Create -f $AuthoredKey, $Authored))
      if (!$Empty) {
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
        try {
          if (!$NullKey) { $Record[1] = 'item' }
          if ($null -ne $Value) { $Record[2] = [string]$Value }
          $Db.Execute('INSERT INTO `Extra` (`Id`, `Caption`, `Count`) VALUES (?, ?, 123)', $Record)
        } finally { $Record.Dispose() }
      }
    }
    $Policy = [Microsoft.Deployment.WindowsInstaller.TransformErrors]::AddExistingTable
    if ($Duplicate) { $Policy = $Policy -bor [Microsoft.Deployment.WindowsInstaller.TransformErrors]::AddExistingRow }
    New-TestStandaloneTransform $Files.Source $Files.Changed $Files.Transform -ErrorPolicy $Policy
    Edit-TestTransformDatabase $Files.Source {
      param($Db)
      $Db.Execute(($Create -f $TargetKey, $Target))
      if ($Suffix) { $Db.Execute('ALTER TABLE `Extra` ADD `Tail` CHAR(20)') }
      if ($Duplicate) {
        $Db.Execute('INSERT INTO `Extra` (`Id`, `Caption`, `Count`) VALUES (''item'', ''ok'', 99)')
        if ($Suffix) { $Db.Execute('UPDATE `Extra` SET `Tail` = ''retained'' WHERE `Id` = ''item''') }
      }
    }
    [IO.File]::Copy($Files.Source, $Files.Native)
    $Files | Add-Member -NotePropertyMembers @{
      Policy        = $Policy
      SourceHash    = (Get-FileHash -LiteralPath $Files.Source).Hash
      TransformHash = (Get-FileHash -LiteralPath $Files.Transform).Hash
    }
    $Files
  }

  function Read-CompatibilityState ($Path) {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      [ordered]@{
        Columns  = @($Database.ExecuteQuery('SELECT `Number`, `Name`, `Type` FROM `_Columns` WHERE `Table` = ''Extra'' ORDER BY `Number`'))
        Rows     = @($Database.ExecuteQuery('SELECT * FROM `Extra` ORDER BY `Id`'))
        Property = @($Database.ExecuteQuery('SELECT * FROM `Property` ORDER BY `Property`'))
      } | ConvertTo-Json -Depth 5 -Compress
    } finally { $Database.Dispose() }
  }

  function Read-CompatibilityCatalog ($Path) {
    $Stream = [IO.File]::OpenRead($Path)
    try { Get-MsiTableCatalog $Stream } finally { $Stream.Dispose() }
  }

  function Assert-CompatibilityInput ($Files) {
    (Get-FileHash -LiteralPath $Files.Source).Hash | Should -BeExactly $Files.SourceHash
    (Get-FileHash -LiteralPath $Files.Transform).Hash | Should -BeExactly $Files.TransformHash
  }
}

Describe 'MST suppressed-create text schema compatibility' -Tag Unit, NativeOracle, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $CaseDirectory = (New-Item -Path $TestDrive -Name ([guid]::NewGuid().ToString('N')) -ItemType Directory).FullName
  }

  AfterEach {
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'matches native <Case>, preserving the target schema in code page <CodePage>' -ForEach @(
    foreach ($Page in 1252, 932) {
      foreach ($Spec in @(
          @{ Case = 'wider text'; Authored = 'CHAR(30)'; Target = 'CHAR(50)' }
          @{ Case = 'narrower fitting text'; Authored = 'CHAR(50)'; Target = 'CHAR(5)' }
          @{ Case = 'unbounded target'; Authored = 'CHAR(30)'; Target = 'CHAR(0)' }
          @{ Case = 'unbounded authored text'; Authored = 'CHAR(0)'; Target = 'CHAR(30)' }
          @{ Case = 'localizable target'; Authored = 'CHAR(30)'; Target = 'CHAR(30) LOCALIZABLE' }
          @{ Case = 'localizable authored text'; Authored = 'CHAR(30) LOCALIZABLE'; Target = 'CHAR(30)' }
          @{ Case = 'nullable target'; Authored = 'CHAR(30) NOT NULL'; Target = 'CHAR(30)' }
          @{ Case = 'required target'; Authored = 'CHAR(30)'; Target = 'CHAR(30) NOT NULL' }
          @{ Case = 'combined declaration changes'; Authored = 'CHAR(30) NOT NULL LOCALIZABLE'; Target = 'CHAR(50)' }
        )) { $Spec + @{ CodePage = $Page } }
    }
  ) {
    $Text = if ($CodePage -eq 932) { [string][char]0x65e5 + [char]0x672c } else { 'caf' + [char]0xe9 }
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored $Authored -Target $Target -CodePage $CodePage -Value $Text -Suffix
    $Catalog = Read-CompatibilityCatalog $Files.Source
    $Before = $Catalog.Tables | ConvertTo-Json -Depth 6 -Compress
    $Stream = [IO.File]::OpenRead($Files.Transform)
    try { $Decoded = Get-MsiTransformData $Stream -BaseSchema $Catalog.Tables } finally { $Stream.Dispose() }
    $Decoded.Status | Should -BeExactly Complete -Because $Decoded.Diagnostic
    ($Catalog.Tables | ConvertTo-Json -Depth 6 -Compress) | Should -BeExactly $Before
    $Change = $Decoded.SchemaChanges.Where({ $_.Table -ceq 'Extra' })[0]
    $Change.Suppressed | Should -BeTrue
    $Change.Columns | Should -HaveCount 3
    $Catalog.Tables.Where({ $_.Name -ceq 'Extra' })[0].Columns | Should -HaveCount 4

    $BeforeStreams = Read-TestPreservedStreams $Files.Source
    Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) }
    $null = Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform -WarningAction SilentlyContinue
    (Read-CompatibilityState $Files.Destination) | Should -BeExactly (Read-CompatibilityState $Files.Native)
    ((Read-CompatibilityCatalog $Files.Destination).Tables | ConvertTo-Json -Depth 6 -Compress) | Should -BeExactly $Before
    (Read-TestPreservedStreams $Files.Destination) | Should -BeExactly $BeforeStreams
    Assert-CompatibilityInput $Files
  }

  It 'matches native text key declaration differences: <Case>' -ForEach @(
    @{ Case = 'wider'; AuthoredKey = 'CHAR(12) NOT NULL'; TargetKey = 'CHAR(30) NOT NULL' }
    @{ Case = 'nullable target'; AuthoredKey = 'CHAR(12) NOT NULL'; TargetKey = 'CHAR(12)' }
    @{ Case = 'nullable authored key'; AuthoredKey = 'CHAR(12)'; TargetKey = 'CHAR(12) NOT NULL' }
    @{ Case = 'localizable target'; AuthoredKey = 'CHAR(12) NOT NULL'; TargetKey = 'CHAR(12) NOT NULL LOCALIZABLE' }
  ) {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30)' -Target 'CHAR(50)' -AuthoredKey $AuthoredKey -TargetKey $TargetKey
    Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) }
    $null = Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform -WarningAction SilentlyContinue
    (Read-CompatibilityState $Files.Destination) | Should -BeExactly (Read-CompatibilityState $Files.Native)
    Assert-CompatibilityInput $Files
  }

  It 'does not validate a skipped duplicate against a narrower or required target: <Case>' -ForEach @(
    @{ Case = 'over-width'; Target = 'CHAR(2)'; Value = 'hello' }
    @{ Case = 'null'; Target = 'CHAR(30) NOT NULL'; Value = $null }
  ) {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30)' -Target $Target -Value $Value -Duplicate -Suffix
    $Before = Read-CompatibilityState $Files.Source
    Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) }
    $null = Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform -WarningAction SilentlyContinue
    (Read-CompatibilityState $Files.Destination) | Should -BeExactly $Before
    (Read-CompatibilityState $Files.Destination) | Should -BeExactly (Read-CompatibilityState $Files.Native)
    Assert-CompatibilityInput $Files
  }

  It 'handles an explicit null string key against a <Case> target' -ForEach @(
    @{ Case = 'nullable'; TargetKey = 'CHAR(30)'; Reject = $false }
    @{ Case = 'nonnullable'; TargetKey = 'CHAR(30) NOT NULL'; Reject = $true }
  ) {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30)' -Target 'CHAR(50)' -AuthoredKey 'CHAR(12)' -TargetKey $TargetKey -NullKey
    if ($Reject) {
      { Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) } } | Should -Throw
      { Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform } | Should -Throw '*non-null value*'
      $Files.Destination | Should -Not -Exist
    } else {
      Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) }
      $null = Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform -WarningAction SilentlyContinue
      (Read-CompatibilityState $Files.Destination) | Should -BeExactly (Read-CompatibilityState $Files.Native)
    }
    Assert-CompatibilityInput $Files
  }

  It 'does not publish text exceeding the retained column, even though native MSI stores it' {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30)' -Target 'CHAR(2)' -Value 'hello'
    Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) }
    (Read-CompatibilityState $Files.Native) | Should -Match 'hello'
    { Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform } | Should -Throw '*column length limit*'
    $Files.Destination | Should -Not -Exist
    Assert-CompatibilityInput $Files
  }

  It 'rejects an applied null in a retained nonnullable column in both engines' {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30)' -Target 'CHAR(50) NOT NULL' -Value $null
    { Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) } } | Should -Throw
    { Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform } | Should -Throw '*non-null value*'
    $Files.Destination | Should -Not -Exist
    Assert-CompatibilityInput $Files
  }

  It 'retains an empty existing table with different string metadata as a byte-identical no-op' {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30) NOT NULL' -Target 'CHAR(50) LOCALIZABLE' -Empty
    Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) }
    $Result = Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform -WarningAction SilentlyContinue
    $Result.BytesWritten | Should -Be 0
    (Get-FileHash -LiteralPath $Files.Destination).Hash | Should -BeExactly $Files.SourceHash
    (Read-CompatibilityState $Files.Destination) | Should -BeExactly (Read-CompatibilityState $Files.Native)
    Assert-CompatibilityInput $Files
  }

  It 'matches native relaxed text compatibility for a directly selected MST in an MSP' {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30) NOT NULL LOCALIZABLE' -Target 'CHAR(50)' -Value ([string][char]0x65e5 + [char]0x672c) -CodePage 932 -Suffix
    $Patch = Join-Path $CaseDirectory selected.msp
    [Dumplings.Tests.CompoundStorage]::PackTransform($Files.Transform, $Patch, '#Compatible')
    $Hash = (Get-FileHash -LiteralPath $Patch).Hash
    Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) }
    $null = Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Patch -StorageName '#Compatible' -WarningAction SilentlyContinue
    (Read-CompatibilityState $Files.Destination) | Should -BeExactly (Read-CompatibilityState $Files.Native)
    (Get-FileHash -LiteralPath $Patch).Hash | Should -BeExactly $Hash
    Assert-CompatibilityInput $Files
  }

  It 'matches native ordered suppressed creation followed by an ordinary masked update' {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30)' -Target 'CHAR(50) NOT NULL LOCALIZABLE' -Suffix
    Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) }
    $SecondBase = Join-Path $CaseDirectory step-one.msi
    $SecondChanged = Join-Path $CaseDirectory step-two.msi
    $SecondTransform = Join-Path $CaseDirectory step-two.mst
    [IO.File]::Copy($Files.Native, $SecondBase)
    [IO.File]::Copy($Files.Native, $SecondChanged)
    Edit-TestTransformDatabase $SecondChanged {
      param($Db)
      $Db.Execute('UPDATE `Extra` SET `Caption` = ''regular update'', `Tail` = ''after create'' WHERE `Id` = ''item''')
    }
    New-TestStandaloneTransform $SecondBase $SecondChanged $SecondTransform
    $SecondHash = (Get-FileHash -LiteralPath $SecondTransform).Hash
    Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($SecondTransform, [Microsoft.Deployment.WindowsInstaller.TransformErrors]::None) }
    $null = Copy-MsiWithTransformChain $Files.Source -DestinationPath $Files.Destination -Transform @(@{ Path = $Files.Transform }, @{ Path = $SecondTransform }) -WarningAction SilentlyContinue
    (Read-CompatibilityState $Files.Destination) | Should -BeExactly (Read-CompatibilityState $Files.Native)
    (Get-FileHash -LiteralPath $SecondTransform).Hash | Should -BeExactly $SecondHash
    Assert-CompatibilityInput $Files
  }

  It 'keeps <Case> incompatible despite string compatibility' -ForEach @(
    @{ Case = 'text and integer'; TargetKey = 'SHORT NOT NULL'; Target = 'CHAR(50)' }
    @{ Case = 'text and binary'; TargetKey = 'CHAR(12) NOT NULL'; Target = 'OBJECT' }
  ) {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30)' -Target $Target -TargetKey $TargetKey
    { Edit-TestTransformDatabase $Files.Native { param($Db) $Db.ApplyTransform($Files.Transform, $Files.Policy) } } | Should -Throw
    { Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform } | Should -Throw '*authored column layout*'
    $Files.Destination | Should -Not -Exist
    Assert-CompatibilityInput $Files
  }

  It 'rejects different primary-key membership without changing the target schema' {
    $Files = New-CompatibilityFixture -Directory $CaseDirectory -Authored 'CHAR(30)' -Target 'CHAR(50)'
    Edit-TestTransformDatabase $Files.Source {
      param($Db)
      $Db.Execute('DROP TABLE `Extra`')
      $Db.Execute('CREATE TABLE `Extra` (`Id` CHAR(12) NOT NULL, `Caption` CHAR(50), `Count` SHORT PRIMARY KEY `Count`)')
    }
    $Files.SourceHash = (Get-FileHash -LiteralPath $Files.Source).Hash
    { Copy-MsiWithTransform $Files.Source -DestinationPath $Files.Destination -TransformPath $Files.Transform } | Should -Throw '*authored column layout*'
    $Files.Destination | Should -Not -Exist
    Assert-CompatibilityInput $Files
  }
}
