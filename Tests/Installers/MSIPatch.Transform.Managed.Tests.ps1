#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  Initialize-TestCompoundStorage
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table File
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
}

Describe 'Explicit MSP transform editing' -Tag WindowsOnly, NativeOracle -Skip:(-not $IsWindows) {
  BeforeEach {
    $CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item $CaseDirectory -ItemType Directory
    $Source = Join-Path $CaseDirectory source.msi
    $Changed = Join-Path $CaseDirectory changed.msi
    $Mst = Join-Path $CaseDirectory selected.mst
    $Patch = Join-Path $CaseDirectory patch.msp
    $Destination = Join-Path $CaseDirectory result.msi
    $StorageName = '#Selected'
    New-TestTransformDatabase $Source
    [IO.File]::Copy($Source, $Changed)
    Edit-TestTransformDatabase $Changed {
      param($Db)
      $Db.Execute('UPDATE `Sample` SET `Label` = ''selected'' WHERE `Code` = ''edit''')
      Add-TestTransformBinaryRow $Db 'embedded'
    }
    New-TestStandaloneTransform $Source $Changed $Mst
    [Dumplings.Tests.CompoundStorage]::PackTransform($Mst, $Patch, $StorageName)
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Patch, 'UnselectedMedia', 33)
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Patch, $true)
    try {
      $Summary.CodePage = 1252
      $Summary.Template = '{9AC77279-50AA-4707-829B-81BDCE847294}'
      $Summary.RevisionNumber = '{2AD22B1A-E540-4473-A360-BFA84E0E11BB}'
      $Summary.LastSavedBy = ':' + $StorageName
      $Summary.Persist()
    } finally { $Summary.Dispose() }
  }

  It 'matches native application of the selected storage exported by native structured storage' {
    $Exported = Join-Path $CaseDirectory exported.mst
    [Dumplings.Tests.CompoundStorage]::ExtractTransform($Patch, $StorageName, $Exported)
    $Native = Join-Path $CaseDirectory native.msi
    [IO.File]::Copy($Source, $Native)
    Edit-TestTransformDatabase $Native { param($Db) $Db.ApplyTransform($Exported, 'None') }
    $PatchHash = (Get-FileHash -LiteralPath $Patch).Hash
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $Result = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Patch -StorageName '#selected' -WarningAction SilentlyContinue
    $Result.Target | Should -BeExactly 'Transform:#selected'
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Native)
    (Read-TestBinaryEvidence $Destination) | Should -BeExactly (Read-TestBinaryEvidence $Native)
    (Get-FileHash -LiteralPath $Patch).Hash | Should -BeExactly $PatchHash
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    $Stream = [IO.File]::OpenRead($Patch)
    try {
      $Metadata = Get-MsiPatchMetadata $Stream
      $Metadata.Status | Should -BeExactly Complete -Because $Metadata.Diagnostic
      $Metadata.PatchApplied | Should -BeFalse
      $Metadata.EmbeddedTransforms.StorageName | Should -BeExactly $StorageName
    } finally { $Stream.Dispose() }
  }

  It 'requires an explicit existing MSP selector and never falls back to the first storage' {
    { Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Patch } | Should -Throw '*Supply StorageName*'
    { Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Patch -StorageName Missing } | Should -Throw '*no matching direct MST storage*'
    { Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -StorageName $StorageName } | Should -Throw '*requires an MSP*'
    $Destination | Should -Not -Exist
    @(Get-ChildItem $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'honors WhatIf with literal relative paths and preserves existing destinations' {
    Push-Location -LiteralPath $CaseDirectory
    try {
      @(Copy-MsiWithTransform ./source.msi -DestinationPath ./result.msi -TransformPath ./patch.msp -StorageName $StorageName -WhatIf) | Should -HaveCount 0
      $Destination | Should -Not -Exist
      $null = Copy-MsiWithTransform ./source.msi -DestinationPath ./result.msi -TransformPath ./patch.msp -StorageName $StorageName -WarningAction SilentlyContinue
      { Copy-MsiWithTransform ./source.msi -DestinationPath ./result.msi -TransformPath ./patch.msp -StorageName $StorageName } | Should -Throw '*already exists*'
    } finally { Pop-Location }
  }
}
