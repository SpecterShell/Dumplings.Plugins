#Requires -Version 7.4
# SPDX-License-Identifier: MIT
BeforeAll {
  $Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/WinGet.Analysis.Partial/Libraries/WinGet/WinGetPartialAnalysis.psm1" -ErrorAction Stop
  function New-TestPartialFamily {
    param([string]$Id = 'msi', [string[]]$Fields = @('Properties'), [scriptblock]$Read)
    [pscustomobject]@{
      Id = $Id; Aliases = @(); Probe = { throw 'A partial consumer must not probe.' }; Operations = @{ Inspect = { throw 'No full inspection.' } }
      PartialInspection = @{ Fields = $Fields; Invoke = $Read }
    }
  }
  function New-TestPartialEnvelope {
    param(
      [string]$Field = 'Properties',
      $Metadata = @{ Properties = @{ ProductCode = 'new-product'; UpgradeCode = 'stable-upgrade'; ProductName = 'Not ARP evidence' } },
      $SourceRange = [pscustomobject]@{ Offset = 0L; Length = 3L }
    )
    [pscustomobject]@{
      Status = 'Complete'; Reason = $null; Diagnostic = $null; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false
      SourceRange = $SourceRange
      RequestedFields = [string[]]@($Field); ObtainedFields = [string[]]@($Field); UnavailableFields = [string[]]@(); Metadata = $Metadata
    }
  }
}

Describe 'Injected partial installer consumer' -Tag Unit {
  BeforeEach {
    $Bytes = [byte[]]@(1, 2, 3)
    $LocalPath = Join-Path $TestDrive 'local.msi'
    [IO.File]::WriteAllBytes($LocalPath, $Bytes)
    $State = @{ Calls = 0; Source = [IO.MemoryStream]::new($Bytes, $false) }
    $Factory = { param($Uri) $State.Calls++; $State.Uri = $Uri; $State.Source }
    $Family = New-TestPartialFamily -Read { param($Stream, $Options) New-TestPartialEnvelope }
    $Registry = New-InstallerFamilyRegistry -Plugin @($Family)
    $Installer = [ordered]@{
      InstallerType = 'wix'; InstallerUrl = 'https://example.test/app?token=private'; Architecture = 'x64'
      InstallerSha256 = (Get-FileHash -LiteralPath $LocalPath).Hash
    }
  }
  AfterEach { $State.Source.Dispose() }

  It 'keeps remote MSI identity in evidence even with the right declared hash' {
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -OpenStream $Factory
    $Result.Status | Should -BeExactly 'Complete'
    $Result.Family | Should -BeExactly 'msi'
    $Result.Evidence.Metadata.Properties.ProductCode | Should -BeExactly 'new-product'
    $Result.Metadata.Count | Should -Be 0
    $Result.AvailableFields | Should -BeNullOrEmpty
    $State.Calls | Should -Be 1
    $State.Source.CanRead | Should -BeFalse
    $Result.WholeFileVerified | Should -BeFalse
    ($Result | ConvertTo-Json -Depth 12) | Should -Not -Match 'token=private|example.test'
  }

  It 'projects only base MSI identifiers from a matching complete file without network or deletion' {
    $Service = New-WinGetPartialInstallerService -Registry $Registry -OpenStream { throw 'No network.' }
    $Result = & $Service.InspectPartial -Installer $Installer -Path $LocalPath
    $Result.Status | Should -BeExactly 'Complete'
    $Result.Metadata.ProductCode | Should -BeExactly 'new-product'
    $Result.Metadata.UpgradeCode | Should -BeExactly 'stable-upgrade'
    $Result.AvailableFields | Should -BeExactly @('ProductCode', 'UpgradeCode')
    $Result.Metadata.Contains('DisplayName') | Should -BeFalse
    Test-Path -LiteralPath $LocalPath | Should -BeTrue
  }

  It 'keeps a matching file evidence-only for <Case>' -ForEach @(
    @{ Case = 'a reported offset-zero short range with no range options'; Range = @{ Offset = 0L; Length = 2L }; Options = @{} }
    @{ Case = 'a nonzero offset ending at EOF'; Range = @{ Offset = 1L; Length = 2L }; Options = @{ Offset = 1L } }
    @{ Case = 'a nonzero offset with trailing bytes'; Range = @{ Offset = 1L; Length = 1L }; Options = @{ Offset = 1L; Length = 1L } }
    @{ Case = 'missing range evidence'; Range = $null; Options = @{} }
    @{ Case = 'coercible but invalid offset evidence'; Range = @{ Offset = $false; Length = 3L }; Options = @{} }
  ) {
    $Envelope = New-TestPartialEnvelope -SourceRange ([pscustomobject]$Range)
    $Family.PartialInspection.Invoke = { $Envelope }.GetNewClosure()
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -Path $LocalPath -Options $Options
    $Result.Status | Should -BeExactly 'Complete'
    $Result.Metadata.Count | Should -Be 0
    $Result.AvailableFields | Should -BeNullOrEmpty
    $Result.Evidence.Metadata.Properties.ProductCode | Should -BeExactly 'new-product'
    $Result.Evidence.ObtainedFields | Should -BeExactly @('Properties')
  }

  It 'keeps a whole-source local read evidence-only with <Case>' -ForEach @(
    @{ Case = 'no expected hash'; ExpectedHash = $null }
    @{ Case = 'an invalid expected hash'; ExpectedHash = 'not-a-hash' }
    @{ Case = 'a different expected hash'; ExpectedHash = 'A' * 64 }
  ) {
    $Installer.InstallerSha256 = $ExpectedHash
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -Path $LocalPath
    $Result.Status | Should -BeExactly 'Complete'
    $Result.Metadata.Count | Should -Be 0
    $Result.AvailableFields | Should -BeNullOrEmpty
    $Result.Evidence.Metadata.Properties.ProductCode | Should -BeExactly 'new-product'
  }

  It 'does not advertise a missing optional MSI property (<Value>)' -ForEach @(@{ Value = $null }, @{ Value = '' }) {
    $script:MissingUpgradeCode = $Value
    $Family.PartialInspection.Invoke = { param($Stream, $Options) New-TestPartialEnvelope -Metadata @{ Properties = @{ ProductCode = 'new-product'; UpgradeCode = $script:MissingUpgradeCode } } }
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -Path $LocalPath
    $Result.Status | Should -BeExactly 'Complete'
    $Result.AvailableFields | Should -BeExactly @('ProductCode')
    $Result.Metadata.Contains('UpgradeCode') | Should -BeFalse
    $Result.Evidence.ObtainedFields | Should -BeExactly @('Properties')
  }

  It 'rejects an unsupported <Type> without acquiring anything' -ForEach @(@{ Type = 'exe' }, @{ Type = 'zip' }, @{ Type = 'nullsoft' }) {
    $Installer.InstallerType = $Type
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -OpenStream $Factory
    $Result.Reason | Should -BeExactly 'Unsupported'
    $Result.Metadata | Should -BeNullOrEmpty
    $State.Calls | Should -Be 0
  }

  It 'does not enable an absent family or a family without a partial capability' {
    $Family.PartialInspection = $null
    foreach ($R in (New-InstallerFamilyRegistry -Plugin @()), (New-InstallerFamilyRegistry -Plugin @($Family))) {
      (Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $R -OpenStream $Factory).Reason | Should -BeExactly 'Unsupported'
    }
    $State.Calls | Should -Be 0
  }

  It 'requires an explicit wrapper route and keeps selected MSI identity out of updater fields' {
    $Installer.InstallerType = 'exe'
    $Registry = New-InstallerFamilyRegistry -Plugin @(New-TestPartialFamily -Id burn -Fields Msi -Read {
        param($Stream, $Options)
        New-TestPartialEnvelope -Field Msi -Metadata @{ Msi = (& $Options.ReadMsi) }
      })
    $Options = @{ ReadMsi = { New-TestPartialEnvelope } }
    (Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -OpenStream $Factory -Options $Options).Reason | Should -BeExactly 'Unsupported'
    $State.Calls | Should -Be 0
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -Family burn -OpenStream $Factory -Options $Options
    $Result.Status | Should -BeExactly 'Complete'
    $Result.Evidence.Metadata.Msi.Metadata.Properties.ProductCode | Should -BeExactly 'new-product'
    $Result.AvailableFields | Should -BeNullOrEmpty
    $Result.Metadata.Count | Should -Be 0
    $Result.WholeFileVerified | Should -BeFalse
  }

  It 'rejects a missing wrapper MSI reader before acquiring a source' {
    $Installer.InstallerType = 'burn'
    $Registry = New-InstallerFamilyRegistry -Plugin @(New-TestPartialFamily -Id burn -Fields Msi -Read {})
    { Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -Family burn -OpenStream $Factory } | Should -Throw '*ReadMsi*'
    $State.Calls | Should -Be 0
  }

  It 'preserves incomplete field evidence without a projection or fallback' {
    $Family.PartialInspection.Invoke = {
      param($Stream, $Options)
      [pscustomobject]@{ Status = 'Incomplete'; Reason = 'LimitExceeded'; Diagnostic = 'Read budget'; EvidenceOnly = $true; WholeFileVerified = $false
        RequestedFields = [string[]]@('Properties'); ObtainedFields = [string[]]@(); UnavailableFields = [string[]]@('Properties'); Metadata = $null 
      }
    }
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -OpenStream $Factory
    $Result.Reason | Should -BeExactly 'LimitExceeded'
    $Result.Metadata | Should -BeNullOrEmpty
    $Result.Evidence.UnavailableFields | Should -BeExactly @('Properties')
    $State.Source.CanRead | Should -BeFalse
    $State.Calls | Should -Be 1
  }

  It 'does not claim transformed MSI evidence as base identity' {
    $Family.PartialInspection.Invoke = { param($Stream, $Options) $E = New-TestPartialEnvelope; $E.TransformsApplied = $true; $E }
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -Path $LocalPath
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Metadata | Should -BeNullOrEmpty
  }

  It 'does not coerce a non-Boolean transforms flag (<Value>)' -ForEach @(@{ Value = 'False' }, @{ Value = 0 }, @{ Value = $null }) {
    $script:InvalidTransforms = $Value
    $Family.PartialInspection.Invoke = { param($Stream, $Options) $E = New-TestPartialEnvelope; $E.TransformsApplied = $script:InvalidTransforms; $E }
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -Path $LocalPath
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Metadata | Should -BeNullOrEmpty
    $Result.AvailableFields.Count | Should -Be 0
  }

  It 'projects a signature-part hash without claiming package trust or nested metadata' {
    $Installer.InstallerType = 'msix'
    $Family = New-TestPartialFamily -Id msix -Fields SignatureSha256 -Read { param($Stream, $Options) New-TestPartialEnvelope -Field SignatureSha256 -Metadata @{ SignatureSha256 = 'A' * 64 } }
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry (New-InstallerFamilyRegistry -Plugin @($Family)) -Path $LocalPath
    $Result.Metadata.SignatureSha256 | Should -BeExactly ('A' * 64)
    $Result.AvailableFields | Should -BeExactly @('SignatureSha256')
    $Result.WholeFileVerified | Should -BeFalse
  }

  It 'retains absent signature-part evidence without advertising a hash update' {
    $Installer.InstallerType = 'msix'
    $Family = New-TestPartialFamily -Id msix -Fields SignatureSha256 -Read { param($Stream, $Options) New-TestPartialEnvelope -Field SignatureSha256 -Metadata @{ SignatureSha256 = $null } }
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry (New-InstallerFamilyRegistry -Plugin @($Family)) -Path $LocalPath
    $Result.Status | Should -BeExactly 'Complete'
    $Result.AvailableFields.Count | Should -Be 0
    $Result.Metadata.Contains('SignatureSha256') | Should -BeFalse
    $Result.Evidence.ObtainedFields | Should -BeExactly @('SignatureSha256')
  }

  It 'removes URL details from a failed source factory' {
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -OpenStream { throw 'https://example.test/?token=private' }
    $Result.Reason | Should -BeExactly 'ReadError'
    ($Result | ConvertTo-Json -Depth 12) | Should -Not -Match 'example.test|private'
  }

  It 'closes all streams if a factory accidentally emits extra pipeline output' {
    $Result = Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -OpenStream { $State.Source; 'extra' }
    $Result.Status | Should -BeExactly 'Incomplete'
    $State.Source.CanRead | Should -BeFalse
  }

  It 'rejects reserved source options before acquisition' {
    { Read-WinGetPartialInstallerMetadata -Installer $Installer -Registry $Registry -OpenStream $Factory -Options @{ Stream = $State.Source } } | Should -Throw '*Path or OpenStream*'
    $State.Calls | Should -Be 0
  }
}
