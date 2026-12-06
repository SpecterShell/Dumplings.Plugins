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
}

Describe 'Ordered managed transform transactions' -Tag Unit, WindowsOnly, NativeOracle -Skip:(-not $IsWindows) {
  BeforeEach {
    $CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item $CaseDirectory -ItemType Directory
    $Source = Join-Path $CaseDirectory source.msi
    $Destination = Join-Path $CaseDirectory result.msi
    New-TestTransformDatabase $Source
    $Previous = $Source
    $Transforms = @(for ($Step = 1; $Step -le 3; $Step++) {
        $Next = Join-Path $CaseDirectory "step-$Step.msi"
        $Mst = Join-Path $CaseDirectory "step-$Step.mst"
        [IO.File]::Copy($Previous, $Next)
        Edit-TestTransformDatabase $Next {
          param($Db)
          $Db.Execute(('UPDATE `Property` SET `Value` = ''1.{0}.0'' WHERE `Property` = ''ProductVersion''' -f $Step))
          $Db.Execute(('UPDATE `Zulu` SET `Caption` = ''step {0}'' WHERE `Id` = 1' -f $Step))
          Add-TestTransformBinaryRow $Db "step$Step" ([byte[]]@(0, $Step, 255))
          if ($Step -eq 1) { $Db.Execute('CREATE TABLE `Extra` (`Id` SHORT NOT NULL, `Text` CHAR(30) PRIMARY KEY `Id`)') }
          if ($Step -eq 2) { $Db.Execute('INSERT INTO `Extra` (`Id`, `Text`) VALUES (1, ''created earlier'')') }
          if ($Step -eq 3) { $Db.Execute('UPDATE `Extra` SET `Text` = ''final'' WHERE `Id` = 1') }
        }
        New-TestStandaloneTransform $Previous $Next $Mst
        $Previous = $Next
        @{ Path = $Mst }
      })
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $TransformHashes = @($Transforms | ForEach-Object { (Get-FileHash -LiteralPath $_.Path).Hash })
  }

  AfterEach {
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (@($Transforms | ForEach-Object { (Get-FileHash -LiteralPath $_.Path).Hash }) -join ',') | Should -BeExactly ($TransformHashes -join ',')
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'matches native sequential application with schema and binary changes, MSP selection: <Embedded>' -ForEach @(@{ Embedded = $false }, @{ Embedded = $true }) {
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    foreach ($Selection in $Transforms) {
      $Mst = $Selection.Path
      Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Mst, 'None') }
    }
    if ($Embedded) {
      $Patch = Join-Path $CaseDirectory bundle.msp
      [Dumplings.Tests.CompoundStorage]::PackTransform($Transforms[1].Path, $Patch, '#Chosen')
      $Selections = @($Transforms[0], @{ Path = $Patch; StorageName = '#Chosen' }, $Transforms[2])
    } else { $Selections = $Transforms }
    $Warnings = @()
    $Result = @(Copy-MsiWithTransformChain $Source -DestinationPath $Destination -Transform $Selections -WarningVariable Warnings -WarningAction SilentlyContinue)
    $Result | Should -HaveCount 1
    $Result[0].Target | Should -BeExactly 'TransformChain'
    $Warnings | Should -HaveCount 1
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Native)
    (Read-TestBinaryEvidence $Destination) | Should -BeExactly (Read-TestBinaryEvidence $Native)
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Destination, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { $Db.ExecuteStringQuery('SELECT `Text` FROM `Extra`')[0] | Should -BeExactly 'final' } finally { $Db.Dispose() }
  }

  It 'does not publish a partially transformed MSI after a later schema conflict' {
    { Copy-MsiWithTransformChain $Source -DestinationPath $Destination -Transform @($Transforms[0], $Transforms[0]) -WarningAction SilentlyContinue } | Should -Throw '*Creating an existing table*'
    $Destination | Should -Not -Exist
  }

  It 'rejects a missing later transform without publishing or leaving staged copies' {
    { Copy-MsiWithTransformChain $Source -DestinationPath $Destination -Transform @($Transforms[0], @{ Path = (Join-Path $CaseDirectory missing.mst) }) } | Should -Throw '*does not exist*'
    $Destination | Should -Not -Exist
  }

  It 'cleans alternating stage paths when the third transform fails' {
    { Copy-MsiWithTransformChain $Source -DestinationPath $Destination -Transform @($Transforms[0], $Transforms[1], $Transforms[0]) -WarningAction SilentlyContinue } | Should -Throw '*Creating an existing table*'
    $Destination | Should -Not -Exist
  }

  It 'preserves an existing destination' {
    [IO.File]::WriteAllText($Destination, 'owned by caller')
    { Copy-MsiWithTransformChain $Source -DestinationPath $Destination -Transform $Transforms } | Should -Throw '*already exists*'
    [IO.File]::ReadAllText($Destination) | Should -BeExactly 'owned by caller'
  }

  It 'supports WhatIf without creating output' {
    @(Copy-MsiWithTransformChain $Source -DestinationPath $Destination -Transform $Transforms -WhatIf) | Should -HaveCount 0
    $Destination | Should -Not -Exist
  }

  It 'rejects invalid selection fields: <Case>' -ForEach @(
    @{ Case = 'MissingPath'; Selection = @{} }
    @{ Case = 'Unknown'; Selection = @{ Path = 'file.mst'; Extra = $true } }
    @{ Case = 'EmptyStorage'; Selection = @{ Path = 'file.msp'; StorageName = '' } }
    @{ Case = 'NonstringPath'; Selection = @{ Path = 12 } }
  ) {
    { Copy-MsiWithTransformChain $Source -DestinationPath $Destination -Transform @($Selection) } | Should -Throw
    $Destination | Should -Not -Exist
  }

  It 'rejects more than 32 transforms before writing' {
    { Copy-MsiWithTransformChain $Source -DestinationPath $Destination -Transform (@($Transforms[0]) * 33) } | Should -Throw '*32*'
    $Destination | Should -Not -Exist
  }
}
