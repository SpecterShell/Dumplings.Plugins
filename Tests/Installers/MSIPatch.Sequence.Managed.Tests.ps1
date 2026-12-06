#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiPatchFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/TestFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
  Initialize-TestCompoundStorage
  function Assert-PatchSequence ([string[]]$Paths, [switch]$AllowEqualSequenceOrder, [switch]$AllowIndependentOrder) {
    $Before = @($Source) + $Paths | Get-FileHash | Select-Object -ExpandProperty Hash
    $Result = Get-MsiPatchSequence -Path $Source -PatchPath $Paths
    $Result.Status | Should -BeExactly Complete
    $Result.PatchApplied | Should -BeFalse
    $Result.TransformsApplied | Should -BeFalse
    $NativeRejected = [Collections.Generic.List[string]]::new()
    $Handler = [Microsoft.Deployment.WindowsInstaller.InapplicablePatchHandler] { param($Path, $NativeError) $NativeRejected.Add($Path) }
    $Native = [Microsoft.Deployment.WindowsInstaller.Installer]::DetermineApplicablePatches($Source, $Paths, $Handler)
    if ($AllowEqualSequenceOrder -or $AllowIndependentOrder) {
      # Equal sequence values impose no relative order in the format. The native
      # API may choose a different valid permutation than our stable input order.
      (($Result.OrderedPaths | Sort-Object -CaseSensitive) -join ',') | Should -BeExactly (($Native | Sort-Object -CaseSensitive) -join ',')
      if ($AllowEqualSequenceOrder) { ($Result.OrderedPaths -join ',') | Should -BeExactly ($Paths -join ',') }
    } else { ($Result.OrderedPaths -join ',') | Should -BeExactly ($Native -join ',') }
    (@($Source) + $Paths | Get-FileHash | Select-Object -ExpandProperty Hash) -join ',' | Should -BeExactly ($Before -join ',')
    return $Result
  }
}

Describe 'Managed offline MSP sequencing' -Tag Unit, NativeOracle, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $Folder = (New-Item -Path $TestDrive -Name ([guid]::NewGuid().ToString('N')) -ItemType Directory).FullName
    $Source = Join-Path $Folder base.msi
    $A = Join-Path $Folder a.msp
    $B = Join-Path $Folder b.msp
    $C = Join-Path $Folder c.msp
    New-TestTransformDatabase $Source
  }

  It 'preserves legacy order and identifies exact companion storages' {
    $null = New-TestSequencePatch $Source $A
    $null = New-TestSequencePatch $Source $B
    $Result = Assert-PatchSequence @($B, $A)
    $Result.Patches.TransformStorage -join ',' | Should -BeExactly 'Target,Target'
    $Result.Patches.CompanionStorage -join ',' | Should -BeExactly '#Target,#Target'
  }

  It 'uses CFB name comparison when pairing a differently cased companion' {
    $null = New-TestSequencePatch $Source $A -CompanionName '#target'
    $Result = Assert-PatchSequence @($A)
    $Result.Patches[0].CompanionStorage | Should -BeExactly '#target'
  }

  It 'orders a family numerically and pads missing sequence components' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '2' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'Main'; Sequence = '1.2.3.4' })
    $null = New-TestSequencePatch $Source $C @(@{Name = 'Main'; Sequence = '1.20' })
    $Result = Assert-PatchSequence @($A, $C, $B)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($B, $C, $A) -join ',')
  }

  It 'uses target-specific sequence rows and ignores rows for other products' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Product = '{88C56496-DB23-4D47-BCA0-C6815B4B33B6}'; Sequence = '1' }, @{Name = 'Main'; Product = '{9AC77279-50AA-4707-829B-81BDCE847294}'; Sequence = '3' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'Main'; Sequence = '2' })
    $Result = Assert-PatchSequence @($A, $B)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($B, $A) -join ',')
  }

  It 'does not hide a native sequencing disagreement for conflicting neutral and specific rows' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '1' }, @{Name = 'Main'; Product = '{9AC77279-50AA-4707-829B-81BDCE847294}'; Sequence = '3' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'Main'; Sequence = '2' })
    $Result = Get-MsiPatchSequence -Path $Source -PatchPath $A, $B
    $Result.Status | Should -BeExactly Indeterminate
    $Result.OrderedPaths | Should -BeNullOrEmpty
    $Result.Patches[0].Diagnostic | Should -Match 'neutral and target-specific'
    { [Microsoft.Deployment.WindowsInstaller.Installer]::DetermineApplicablePatches($Source, [string[]]@($A, $B), $null) } | Should -Throw '*No valid sequence*'
  }

  It 'places legacy patches before sequenced small updates' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '1' })
    $null = New-TestSequencePatch $Source $B
    $Result = Assert-PatchSequence @($A, $B)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($B, $A) -join ',')
  }

  It 'supersedes an earlier update only when every family is covered' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'One'; Sequence = '1' }, @{Name = 'Two'; Sequence = '1' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'One'; Sequence = '2'; Attributes = 1 })
    $null = New-TestSequencePatch $Source $C @(@{Name = 'Two'; Sequence = '2'; Attributes = 1 })
    $Result = Assert-PatchSequence @($A, $B)
    $Result.Patches[0].Outcome | Should -BeExactly Sequenced
    $Result = Assert-PatchSequence @($A, $B, $C) -AllowIndependentOrder
    $Result.Patches[0].Outcome | Should -BeExactly Superseded
  }

  It 'honors legacy obsolescence and ignores it on sequenced patches' {
    $Code = New-TestSequencePatch $Source $A
    $null = New-TestSequencePatch $Source $B -Obsolete $Code
    $Result = Assert-PatchSequence @($A, $B)
    $Result.Patches[0].Outcome | Should -BeExactly Superseded
    $null = New-TestSequencePatch $Source $C @(@{Name = 'Main'; Sequence = '2' }) -Obsolete $Code
    $Result = Assert-PatchSequence @($A, $C)
    $Result.Patches[0].Outcome | Should -BeExactly Sequenced
  }

  It 'retains input order for equal family sequence values and identical neutral overrides' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '2' }, @{Name = 'Main'; Product = '{9AC77279-50AA-4707-829B-81BDCE847294}'; Sequence = '2' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'Main'; Sequence = '2' })
    $null = Assert-PatchSequence @($B, $A) -AllowEqualSequenceOrder
    $null = Assert-PatchSequence @($A, $B) -AllowEqualSequenceOrder
  }

  It 'does not turn an equal sequence into an edge opposing another family' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'One'; Sequence = '1' }, @{Name = 'Two'; Sequence = '2' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'One'; Sequence = '1' }, @{Name = 'Two'; Sequence = '1' })
    $Result = Assert-PatchSequence @($A, $B)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($B, $A) -join ',')
  }

  It 'excludes patches with a mismatched base language or product' -ForEach @(@{Field = 'ProductLanguage'; Value = '1031' }, @{Field = 'ProductCode'; Value = '{C77210BE-2418-4C18-B729-D6EA3180C43D}' }) {
    $null = New-TestSequencePatch $Source $A
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute(('UPDATE `Property` SET `Value` = ''{0}'' WHERE `Property` = ''{1}''' -f $Value, $Field)) }
    $Result = Get-MsiPatchSequence -Path $Source -PatchPath $A
    $Result.Status | Should -BeExactly Complete
    $Result.Patches[0].Outcome | Should -BeExactly Inapplicable
    $Result.OrderedPaths | Should -BeNullOrEmpty
    $NativeRejected = [Collections.Generic.List[string]]::new()
    $Handler = [Microsoft.Deployment.WindowsInstaller.InapplicablePatchHandler] { param($Path, $NativeError) $NativeRejected.Add($Path) }
    $Native = [Microsoft.Deployment.WindowsInstaller.Installer]::DetermineApplicablePatches($Source, [string[]]@($A), $Handler)
    $Native | Should -BeNullOrEmpty
    $NativeRejected | Should -HaveCount 1
  }

  It 'returns no sequence for contradictory multi-family constraints' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'One'; Sequence = '1' }, @{Name = 'Two'; Sequence = '2' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'One'; Sequence = '2' }, @{Name = 'Two'; Sequence = '1' })
    $Result = Get-MsiPatchSequence -Path $Source -PatchPath $A, $B
    $Result.Status | Should -BeExactly Indeterminate
    $Result.OrderedPaths | Should -BeNullOrEmpty
    { [Microsoft.Deployment.WindowsInstaller.Installer]::DetermineApplicablePatches($Source, [string[]]@($A, $B), $null) } | Should -Throw
  }

  It 'does not pretend to sequence major upgrades or absent companions' -ForEach @(@{Scenario = 'MajorUpgrade' }, @{Scenario = 'MissingCompanion' }) {
    $Options = if ($Scenario -eq 'MajorUpgrade') { @{ProductCode = '{A4E634C0-373A-418A-84E9-1D3FEAC14980}' } } else { @{WithoutCompanion = $true } }
    $null = New-TestSequencePatch $Source $A @Options
    $Result = Get-MsiPatchSequence -Path $Source -PatchPath $A
    $Result.Status | Should -BeExactly Indeterminate
    $Result.OrderedPaths | Should -BeNullOrEmpty
  }

  It 'rejects duplicate patch codes and malformed sequence fields' {
    $null = New-TestSequencePatch $Source $A
    [IO.File]::Copy($A, $B)
    { Get-MsiPatchSequence -Path $Source -PatchPath $A, $B } | Should -Throw '*duplicate patch codes*'
    $null = New-TestSequencePatch $Source $C @(@{Name = 'Main'; Sequence = '65536' })
    { Get-MsiPatchSequence -Path $Source -PatchPath $C } | Should -Throw '*sequence component*'
  }

  It 'sequences a minor upgrade and advances later applicability' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '20' }) -Version 1.1.0
    $V11 = Join-Path $Folder v11.msi
    [IO.File]::Copy($Source, $V11)
    Edit-TestTransformDatabase $V11 { param($Db) $Db.Execute('UPDATE `Property` SET `Value` = ''1.1.0'' WHERE `Property` = ''ProductVersion''') }
    $null = New-TestSequencePatch $V11 $B @(@{Name = 'Main'; Sequence = '1' }) -Version 1.2.0
    $Result = Assert-PatchSequence @($B, $A)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($A, $B) -join ',')
    $Result.Patches[0].Applicability.AuthoredRevision.OriginalProductVersion | Should -BeExactly 1.1.0
  }

  It 'places a strict small update before the first minor upgrade' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '1' }) -Version 1.1.0
    $null = New-TestSequencePatch $Source $B @(@{Name = 'Main'; Sequence = '100' }) -Validation 'Language, Product, UpdateVersion, NewEqualBaseVersion, UpgradeCode'
    $Result = Assert-PatchSequence @($A, $B)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($B, $A) -join ',')
  }

  It 'places a small update at the product version created by a minor upgrade' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '100' }) -Version 1.1.0
    $V11 = Join-Path $Folder v11.msi
    [IO.File]::Copy($Source, $V11)
    Edit-TestTransformDatabase $V11 { param($Db) $Db.Execute('UPDATE `Property` SET `Value` = ''1.1.0'' WHERE `Property` = ''ProductVersion''') }
    $null = New-TestSequencePatch $V11 $B @(@{Name = 'Main'; Sequence = '1' }) -Version 1.1.0
    $Result = Assert-PatchSequence @($B, $A)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($A, $B) -join ',')
  }

  It 'assigns a flexible small update to the highest compatible minor version' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '1' }) -Version 1.1.0
    $null = New-TestSequencePatch $Source $B @(@{Name = 'Main'; Sequence = '2' }) -Version 1.2.0 -Validation 'Language, Product, UpdateVersion, NewGreaterEqualBaseVersion, UpgradeCode'
    $null = New-TestSequencePatch $Source $C @(@{Name = 'Main'; Sequence = '3' }) -Validation 'Language, Product, UpdateVersion, NewGreaterEqualBaseVersion, UpgradeCode'
    $Result = Assert-PatchSequence @($C, $B, $A)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($A, $B, $C) -join ',')
  }

  It 'places a legacy minor upgrade before sequenced updates at its resulting version' {
    $null = New-TestSequencePatch $Source $A -Version 1.1.0
    $V11 = Join-Path $Folder v11.msi
    [IO.File]::Copy($Source, $V11)
    Edit-TestTransformDatabase $V11 { param($Db) $Db.Execute('UPDATE `Property` SET `Value` = ''1.1.0'' WHERE `Property` = ''ProductVersion''') }
    $null = New-TestSequencePatch $V11 $B @(@{Name = 'Main'; Sequence = '2' }) -Version 1.1.0
    $Result = Assert-PatchSequence @($B, $A)
    $Result.OrderedPaths -join ',' | Should -BeExactly (@($A, $B) -join ',')
  }

  It 'leaves minor-upgrade supersedence unresolved rather than dropping a needed predecessor' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '1' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'Main'; Sequence = '2'; Attributes = 1 }) -Version 1.1.0
    $Result = Get-MsiPatchSequence -Path $Source -PatchPath $A, $B
    $Result.Status | Should -BeExactly Indeterminate
    $Result.OrderedPaths | Should -BeNullOrEmpty
    $Result.Patches[1].Diagnostic | Should -Match 'supersedence'
  }

  It 'requires an explicitly constrained predecessor rather than guessing a missing upgrade' {
    $V11 = Join-Path $Folder v11.msi
    [IO.File]::Copy($Source, $V11)
    Edit-TestTransformDatabase $V11 { param($Db) $Db.Execute('UPDATE `Property` SET `Value` = ''1.1.0'' WHERE `Property` = ''ProductVersion''') }
    $null = New-TestSequencePatch $V11 $A @(@{Name = 'Main'; Sequence = '1' }) -Version 1.2.0 -Validation 'Language, Product, UpdateVersion, NewEqualBaseVersion, UpgradeCode'
    $Result = Get-MsiPatchSequence -Path $Source -PatchPath $A
    $Result.Status | Should -BeExactly Complete
    $Result.OrderedPaths | Should -BeNullOrEmpty
    $Result.Patches[0].Outcome | Should -BeExactly Inapplicable
    $Rejected = [Collections.Generic.List[string]]::new()
    $Handler = [Microsoft.Deployment.WindowsInstaller.InapplicablePatchHandler] { param($Path, $NativeError) $Rejected.Add($Path) }
    [Microsoft.Deployment.WindowsInstaller.Installer]::DetermineApplicablePatches($Source, [string[]]@($A), $Handler) | Should -BeNullOrEmpty
    $Rejected | Should -HaveCount 1
  }

  It 'does not erase an unresolved family diagnostic while building minor-upgrade phases' {
    $null = New-TestSequencePatch $Source $A @(@{Name = 'Main'; Sequence = '1' }, @{Name = 'Main'; Product = '{9AC77279-50AA-4707-829B-81BDCE847294}'; Sequence = '3' })
    $null = New-TestSequencePatch $Source $B @(@{Name = 'Main'; Sequence = '1' }) -Version 1.1.0
    $null = New-TestSequencePatch $Source $C @(@{Name = 'Main'; Sequence = '2' })
    $Result = Get-MsiPatchSequence -Path $Source -PatchPath $A, $B, $C
    $Result.Status | Should -BeExactly Indeterminate
    $Result.OrderedPaths | Should -BeNullOrEmpty
    $Result.Patches[0].Diagnostic | Should -Match 'neutral and target-specific'
    $Result.Patches[1].Outcome | Should -BeExactly NotSequenced
    { [Microsoft.Deployment.WindowsInstaller.Installer]::DetermineApplicablePatches($Source, [string[]]@($A, $B, $C), $null) } | Should -Throw '*No valid sequence*'
  }

  It 'matches native Macrobond patch screening at synthetic version <BaseVersion>' -Tag RealFixture -ForEach @(
    @{BaseVersion = '1.22.0'; Eligible = $false }, @{BaseVersion = '1.23.0.3853'; Eligible = $true },
    @{BaseVersion = '1.30.0'; Eligible = $true }, @{BaseVersion = '1.33.107.0'; Eligible = $true }, @{BaseVersion = '1.34.0'; Eligible = $true }
  ) {
    $Patch = Resolve-DumplingsTestFixturePath 'Installers/MSI/Macrobond.Macrobond/1.33.107.0/Patch-1.33.107.0-release.x64.msp'
    if (!(Test-Path -LiteralPath $Patch)) { Set-ItResult -Skipped -Because 'Offline Macrobond MSP fixture unavailable.'; return }
    (Get-FileHash -LiteralPath $Patch).Hash | Should -BeExactly 09D196DE9C663EB72080D4A8AD266065CEF84729C2F9937A059B680CF5345DEE
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('UPDATE `Property` SET `Value` = ''{EC456C6A-DE4C-4C14-AF60-C33BD1A84C4B}'' WHERE `Property` = ''ProductCode''')
      $Db.Execute('UPDATE `Property` SET `Value` = ''{A86A7B74-955C-4655-99AD-DF5F9C594227}'' WHERE `Property` = ''UpgradeCode''')
      $Db.Execute(('UPDATE `Property` SET `Value` = ''{0}'' WHERE `Property` = ''ProductVersion''' -f $BaseVersion))
    }
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Source, $true)
    try { $Summary.Template = 'x64;1033'; $Summary.Persist() } finally { $Summary.Dispose() }
    $Result = Assert-PatchSequence @($Patch)
    $Result.Patches[0].UpdateKind | Should -BeExactly Minor
    $Result.OrderedPaths.Count | Should -Be ([int]$Eligible)
    if ($Eligible) { $Result.Patches[0].CompanionStorage | Should -BeExactly '#RTM.1' }
    $Result.BytesRead | Should -BeLessThan 1MB
  }
}
