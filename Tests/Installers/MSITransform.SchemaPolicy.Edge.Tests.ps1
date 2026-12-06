#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }

  function Get-PolicyEdgeCatalog ($Path) {
    $Stream = [IO.File]::OpenRead($Path)
    try { Get-MsiTableCatalog $Stream } finally { $Stream.Dispose() }
  }

  function Add-PolicyBinaryRow ($Database, $Sequence, [byte[]]$Bytes, [string]$Caption) {
    $Payload = [IO.MemoryStream]::new($Bytes, $false)
    $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(4)
    try {
      $Record[1] = 'item'
      if ($null -ne $Sequence) { $Record[2] = [int]$Sequence }
      $Record.SetStream(3, $Payload)
      $Record[4] = $Caption
      $Database.Execute('INSERT INTO `Extra` (`Name`, `Seq`, `Data`, `Caption`) VALUES (?, ?, ?, ?)', $Record)
    } finally { $Record.Dispose(); $Payload.Dispose() }
  }

  function Read-PolicyBinaryRow ($Path) {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $View = $Database.OpenView('SELECT `Name`, `Seq`, `Data`, `Caption`, `Tail` FROM `Extra`')
      try {
        $View.Execute()
        while ($Record = $View.Fetch()) {
          try {
            $Payload = $Record.GetStream(3)
            try {
              [pscustomobject]@{
                Name     = $Record.GetString(1)
                Sequence = if (!$Record.IsNull(2)) { $Record.GetInteger(2) }
                Hash     = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload))
                Caption  = $Record.GetString(4)
                Tail     = if (!$Record.IsNull(5)) { $Record.GetString(5) }
              }
            } finally { $Payload.Dispose() }
          } finally { $Record.Dispose() }
        }
      } finally { $View.Dispose() }
    } finally { $Database.Dispose() }
  }
}

Describe 'MST schema-conflict edge cases' -Tag Unit, NativeOracle, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $CaseDirectory = (New-Item -Path $TestDrive -Name ([guid]::NewGuid().ToString('N')) -ItemType Directory).FullName
    $Source = Join-Path $CaseDirectory source.msi
    $Changed = Join-Path $CaseDirectory changed.msi
    $Mst = Join-Path $CaseDirectory edge.mst
    $Native = Join-Path $CaseDirectory native.msi
    $Destination = Join-Path $CaseDirectory managed.msi
    New-TestTransformDatabase $Source
  }

  AfterEach {
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'publishes a byte-identical copy after native suppression of an otherwise empty create' {
    $Policy = [Microsoft.Deployment.WindowsInstaller.TransformErrors]::AddExistingTable
    $Create = 'CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Caption` CHAR(30) PRIMARY KEY `Id`)'
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute($Create) }
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy $Policy
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute($Create) }
    [IO.File]::Copy($Source, $Native)
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Schema = (Get-PolicyEdgeCatalog $Source).Tables | ConvertTo-Json -Depth 6 -Compress
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, $Policy) }
    $Result = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    $Result.BytesWritten | Should -Be 0
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly $Hash
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
    ((Get-PolicyEdgeCatalog $Native).Tables | ConvertTo-Json -Depth 6 -Compress) | Should -BeExactly $Schema
  }

  It 'publishes a byte-identical copy for a missing drop authored against a populated binary table' {
    $Policy = [Microsoft.Deployment.WindowsInstaller.TransformErrors]::DelMissingTable
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('DROP TABLE `Binary`') }
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy $Policy
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute('DROP TABLE `Binary`') }
    [IO.File]::Copy($Source, $Native)
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Schema = (Get-PolicyEdgeCatalog $Source).Tables | ConvertTo-Json -Depth 6 -Compress
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, $Policy) }
    $Result = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    $Result.BytesWritten | Should -Be 0
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly $Hash
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
    ((Get-PolicyEdgeCatalog $Native).Tables | ConvertTo-Json -Depth 6 -Compress) | Should -BeExactly $Schema
  }

  It 'matches native binary rows for nullable keys and a retained suffix, duplicate <Duplicate>' -ForEach @(@{ Duplicate = $false }, @{ Duplicate = $true }) {
    $Policy = [Microsoft.Deployment.WindowsInstaller.TransformErrors]::AddExistingTable
    if ($Duplicate) { $Policy = $Policy -bor [Microsoft.Deployment.WindowsInstaller.TransformErrors]::AddExistingRow }
    $Create = 'CREATE TABLE `Extra` (`Name` CHAR(12) NOT NULL, `Seq` SHORT, `Data` OBJECT, `Caption` CHAR(30) PRIMARY KEY `Name`, `Seq`)'
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute($Create)
      Add-PolicyBinaryRow -Database $Db -Sequence $null -Bytes @(2, 3, 4) -Caption 'authored null key'
      Add-PolicyBinaryRow -Database $Db -Sequence 0 -Bytes @(5, 6, 7) -Caption 'authored zero key'
    }
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy $Policy
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute($Create)
      $Db.Execute('ALTER TABLE `Extra` ADD `Tail` CHAR(20)')
      if ($Duplicate) {
        Add-PolicyBinaryRow -Database $Db -Sequence $null -Bytes @(97, 96, 95) -Caption 'target null key'
        $Db.Execute('UPDATE `Extra` SET `Tail` = ''keep'' WHERE `Name` = ''item'' AND `Seq` IS NULL')
      }
    }
    [IO.File]::Copy($Source, $Native)
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $TransformHash = (Get-FileHash -LiteralPath $Mst).Hash
    $Catalog = Get-PolicyEdgeCatalog $Source
    $Before = $Catalog.Tables | ConvertTo-Json -Depth 6 -Compress
    $Stream = [IO.File]::OpenRead($Mst)
    try { $Transform = Get-MsiTransformData $Stream -BaseSchema $Catalog.Tables } finally { $Stream.Dispose() }
    $Transform.Status | Should -BeExactly Complete -Because $Transform.Diagnostic
    $Creation = $Transform.SchemaChanges.Where({ $_.Table -ceq 'Extra' })[0]
    $Creation.Suppressed | Should -BeTrue
    $Creation.Columns.Name -join ',' | Should -BeExactly 'Name,Seq,Data,Caption'
    ($Catalog.Tables | ConvertTo-Json -Depth 6 -Compress) | Should -BeExactly $Before

    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, $Policy) }
    $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
    $Expected = @(Read-PolicyBinaryRow $Native | Sort-Object Sequence)
    $Actual = @(Read-PolicyBinaryRow $Destination | Sort-Object Sequence)
    $Actual | Should -HaveCount 2
    $Actual[0].Sequence | Should -BeNullOrEmpty
    $Actual[1].Sequence | Should -Be 0
    ($Actual | ConvertTo-Json -Compress) | Should -BeExactly ($Expected | ConvertTo-Json -Compress)
    if ($Duplicate) { $Actual[0].Tail | Should -BeExactly 'keep' }
    ((Get-PolicyEdgeCatalog $Destination).Tables | ConvertTo-Json -Depth 6 -Compress) | Should -BeExactly $Before
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (Get-FileHash -LiteralPath $Mst).Hash | Should -BeExactly $TransformHash
  }

  It 'rejects a different key storage width in both native and managed application' {
    $Policy = [Microsoft.Deployment.WindowsInstaller.TransformErrors]::AddExistingTable
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Caption` CHAR(30) PRIMARY KEY `Id`)')
      $Db.Execute('INSERT INTO `Extra` (`Id`, `Caption`) VALUES (1, ''authored'')')
    }
    New-TestStandaloneTransform $Source $Changed $Mst -ErrorPolicy $Policy
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `Extra` (`Id` LONG NOT NULL, `Caption` CHAR(30) PRIMARY KEY `Id`)')
    }
    [IO.File]::Copy($Source, $Native)
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    { Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, $Policy) } } | Should -Throw
    { Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst } | Should -Throw '*authored column layout*'
    $Destination | Should -Not -Exist
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }
}
