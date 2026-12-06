#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/Installer.MSI/Installer.MSI.psd1" -ErrorAction Stop
  Import-Module "$Root/Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1" -ErrorAction Stop
  if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) { Add-Type -Path "$Root/Tests/Services/WinGetHttpRangeFixture.cs" }
}

Describe 'MSI family partial metadata' -Tag Unit {
  BeforeEach { $Fixture = New-TestMsiPropertyMember; $Stream = $Remote = $Server = $null }
  AfterEach { ${Stream}?.Dispose(); ${Remote}?.Dispose(); ${Server}?.Dispose() }

  It 'uses portable partial inspection with the full backend set to <Reader>' -ForEach @(@{ Reader = 'Native' }, @{ Reader = 'Managed' }) {
    $Family = New-MsiInProcessFamilyPlugin -Configuration @{ Reader = $Reader }
    $Family.PartialInspection.Fields | Should -BeExactly @('Properties', 'SummaryInformation')
    $Registry = New-InstallerFamilyRegistry $Family
    $Stream = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Stream.Position = 17
    $Result = Invoke-InstallerFamilyOperation -Stream $Stream -Family wix -Operation InspectPartial -Registry $Registry
    $Result.Result.Status | Should -BeExactly 'Complete' -Because $Result.Result.Diagnostic
    $Result.Result.Metadata.Properties.ProductName | Should -BeExactly 'Portable fixture'
    $Result.Result.Metadata.Properties.ProductCode | Should -BeExactly '{BA2AA104-4EB9-4A29-808C-C2DFA3697D41}'
    $Result.Result.RequestedFields | Should -BeExactly @('Properties')
    $Result.Result.ObtainedFields | Should -BeExactly @('Properties')
    $Result.Result.WholeFileVerified | Should -BeFalse
    $Result.Result.TransformsApplied | Should -BeFalse
    $Result.Applicability | Should -BeExactly 'indeterminate'
    $Stream.Position | Should -Be 17
    $Stream.CanRead | Should -BeTrue
  }

  It 'keeps all requested groups unavailable when the summary is absent' {
    $Stream = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Result = Invoke-InstallerFamilyOperation -Stream $Stream -Family msi -Operation InspectPartial -Options @{ IncludeSummaryInformation = $true } -Registry (New-InstallerFamilyRegistry (New-MsiInProcessFamilyPlugin))
    $Result.Result.Status | Should -BeExactly 'Incomplete'
    $Result.Result.Metadata | Should -BeNullOrEmpty
    $Result.Result.ObtainedFields | Should -HaveCount 0
    $Result.Result.UnavailableFields | Should -BeExactly @('Properties', 'SummaryInformation')
  }

  It 'preserves a bounded member offset and logical read failure' {
    $Bytes = [byte[]]::new(31 + $Fixture.Bytes.Length + 1024)
    $Fixture.Bytes.CopyTo($Bytes, 31)
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    $Stream.Position = 19
    $Registry = New-InstallerFamilyRegistry (New-MsiInProcessFamilyPlugin)
    $Options = @{ Offset = 31; Length = $Fixture.Bytes.Length; MaximumReadBytes = 512 }
    $Limited = Invoke-InstallerFamilyOperation -Stream $Stream -Family msi -Operation InspectPartial -Options $Options -Registry $Registry
    $Limited.Result.Status | Should -BeExactly 'Incomplete'
    $Limited.Result.Reason | Should -BeExactly 'LimitExceeded'
    $Limited.Result.Metadata | Should -BeNullOrEmpty
    $Stream.Position | Should -Be 19
    $Options.MaximumReadBytes = 64KB
    $Complete = Invoke-InstallerFamilyOperation -Stream $Stream -Family msi -Operation InspectPartial -Options $Options -Registry $Registry
    $Complete.Result.Status | Should -BeExactly 'Complete' -Because $Complete.Result.Diagnostic
    $Complete.Result.SourceRange.Offset | Should -Be 31
    $Complete.Result.SourceRange.Length | Should -Be $Fixture.Bytes.Length
    $Stream.Position | Should -Be 19
  }

  It 'reads an MSI member over HTTP through the same installed family callback' {
    $Envelope = [byte[]]::new(4096 + $Fixture.Bytes.Length + 1MB)
    $Fixture.Bytes.CopyTo($Envelope, 4096)
    $Server = [Dumplings.Tests.HttpRangeFixture]::new('Normal', $Envelope.Length, $Envelope)
    $Remote = New-WinGetHttpRangeStream -Uri $Server.Url -BlockSize 4KB -MaxBytes 256KB -MaxRequests 32 -RecordRanges
    $Remote.Position = 29
    $Result = Invoke-InstallerFamilyOperation -Stream $Remote -Family msi -Operation InspectPartial -Options @{ Offset = 4096; Length = $Fixture.Bytes.Length; MaximumReadBytes = 64KB } -Registry (New-InstallerFamilyRegistry (New-MsiInProcessFamilyPlugin))
    $Result.Result.Status | Should -BeExactly 'Complete' -Because $Result.Result.Diagnostic
    $Result.Result.Metadata.Properties.ProductName | Should -BeExactly 'Portable fixture'
    $Remote.Position | Should -Be 29
    $Remote.CanRead | Should -BeTrue
    $Remote.ResponseBytesRead | Should -BeLessThan $Envelope.Length
    $Remote.RequestsUsed | Should -BeLessOrEqual 32
  }
}
