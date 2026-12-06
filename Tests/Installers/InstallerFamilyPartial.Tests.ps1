#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Explicit family partial inspection' -Tag Unit {
  BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1') -ErrorAction Stop
  }
  BeforeEach {
    $Source = [IO.MemoryStream]::new([byte[]]@(10, 20, 30, 40), $false)
    $Source.Position = 3
    $Family = @{
      Id = 'partial-fixture'; Aliases = @('partial-alias')
      Probe = { throw 'Full-file probing must not run.' }; Operations = @{}
      PartialInspection = @{
        Fields = @('Header')
        Invoke = {
          param($Stream, $Options)
          $Stream.Position = $Options.Offset ?? 0
          [pscustomobject]@{
            Status = 'Complete'; Reason = $null; Diagnostic = $null
            EvidenceOnly = $true; WholeFileVerified = $false
            RequestedFields = @('Header'); ObtainedFields = @('Header'); UnavailableFields = @()
            Metadata = [pscustomobject]@{ Byte = $Stream.ReadByte() }
          }
        }
      }
    }
  }
  AfterEach { $Source.Dispose() }

  It 'uses the selected stream callback without claiming an outer-family match' {
    $Result = Invoke-InstallerFamilyOperation -Stream $Source -Family partial-alias -Operation InspectPartial -Registry (New-InstallerFamilyRegistry $Family)
    $Result.Family | Should -BeExactly 'partial-fixture'
    $Result.Applicability | Should -BeExactly 'indeterminate'
    $Result.Candidates | Should -HaveCount 0
    $Result.DiagnosticKind | Should -BeNullOrEmpty
    $Result.Result.Metadata.Byte | Should -Be 10
    $Source.Position | Should -Be 3
    $Source.CanRead | Should -BeTrue
  }

  It 'uses the same callback for a resolved local file' {
    $Path = Join-Path $TestDrive 'fixture[1].bin'
    [IO.File]::WriteAllBytes($Path, $Source.ToArray())
    Push-Location $TestDrive
    try { $Result = Invoke-InstallerFamilyOperation -Path './fixture[1].bin' -Family partial-fixture -Operation InspectPartial -Options @{ Offset = 2 } -Registry (New-InstallerFamilyRegistry $Family) }
    finally { Pop-Location }
    $Result.Result.Metadata.Byte | Should -Be 30
    # The operation must have closed its own file handle.
    $Exclusive = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
    $Exclusive.Dispose()
  }

  It 'restores a borrowed stream after a failing callback' {
    $Family.PartialInspection.Invoke = { param($Stream) $Stream.Position = 1; throw 'Controlled decoder failure.' }
    { Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Operation InspectPartial -Registry (New-InstallerFamilyRegistry $Family) } | Should -Throw '*Controlled decoder failure*'
    $Source.Position | Should -Be 3
    $Source.CanRead | Should -BeTrue
  }

  It 'preserves incomplete evidence rather than invoking another operation' {
    $Family.PartialInspection.Invoke = { [pscustomobject]@{ Status = 'Incomplete'; Reason = 'LimitExceeded'; Diagnostic = 'Read cap reached.'; EvidenceOnly = $true; WholeFileVerified = $false; RequestedFields = @('Header'); ObtainedFields = @(); UnavailableFields = @('Header'); Metadata = $null } }
    $Result = Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Operation InspectPartial -Registry (New-InstallerFamilyRegistry $Family)
    $Result.DiagnosticKind | Should -BeExactly 'Incomplete'
    $Result.Result.Reason | Should -BeExactly 'LimitExceeded'
    $Result.Result.Metadata | Should -BeNullOrEmpty
    $Source.Position | Should -Be 3
  }

  It 'reports a missing capability without probing or reading the input' {
    $Family.Remove('PartialInspection')
    $Result = Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Operation InspectPartial -Registry (New-InstallerFamilyRegistry $Family)
    $Result.DiagnosticKind | Should -BeExactly 'Unsupported'
    $Result.Result | Should -BeNullOrEmpty
    $Source.Position | Should -Be 3
  }

  It 'does not allow a full-probe operation to shadow the partial contract' {
    $Family.Operations.InspectPartial = { throw 'Wrong routing contract.' }
    { New-InstallerFamilyRegistry $Family } | Should -Throw '*Invalid operation*InspectPartial*'
  }

  It 'requires explicit family selection and rejects nonpartial stream operations' {
    $Registry = New-InstallerFamilyRegistry $Family
    { Invoke-InstallerFamilyOperation -Stream $Source -Operation InspectPartial -Registry $Registry } | Should -Throw '*explicit Family*'
    { Invoke-InstallerFamilyOperation -Stream $Source -Family missing -Operation InspectPartial -Registry $Registry } | Should -Throw '*Unknown installer family*'
    { Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Registry $Registry } | Should -Throw '*requires Operation InspectPartial*'
    $Source.Position | Should -Be 3
  }

  It 'rejects input replacement through <Key>' -ForEach @(@{ Key = 'Path' }, @{ Key = 'Stream' }) {
    { Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Operation InspectPartial -Options @{ $Key = 'replacement' } -Registry (New-InstallerFamilyRegistry $Family) } | Should -Throw '*not inside Options*'
    $Source.Position | Should -Be 3
  }

  It 'accepts a typed dictionary of parser options' {
    $Options = [Collections.Generic.Dictionary[string, object]]::new()
    $Options.Add('Offset', 1)
    $Result = Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Operation InspectPartial -Options $Options -Registry (New-InstallerFamilyRegistry $Family)
    $Result.Result.Metadata.Byte | Should -Be 20
    $Source.Position | Should -Be 3
  }

  It 'rejects a result that claims whole-file verification' {
    $Family.PartialInspection.Invoke = { [pscustomobject]@{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $true } }
    { Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Operation InspectPartial -Registry (New-InstallerFamilyRegistry $Family) } | Should -Throw '*invalid partial evidence envelope*'
  }

  It 'rejects a coercible non-Boolean <Field> flag (<Value>)' -ForEach @(
    @{ Field = 'EvidenceOnly'; Value = 'True' }, @{ Field = 'EvidenceOnly'; Value = 1 }
    @{ Field = 'WholeFileVerified'; Value = 'False' }, @{ Field = 'WholeFileVerified'; Value = 0 }
  ) {
    $Envelope = [pscustomobject]@{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; RequestedFields = @('Header'); ObtainedFields = @('Header'); UnavailableFields = @(); Metadata = @{ Byte = 10 } }
    $Envelope.$Field = $Value
    $Family.PartialInspection.Invoke = { $Envelope }.GetNewClosure()
    { Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Operation InspectPartial -Registry (New-InstallerFamilyRegistry $Family) } | Should -Throw '*invalid partial evidence envelope*'
    $Source.Position | Should -Be 3
  }

  It 'rejects undeclared, duplicated or inconsistent returned groups: <Case>' -ForEach @(
    @{ Case = 'undeclared field'; Fields = @('Other'); Status = 'Complete'; Obtained = @('Other'); Unavailable = @(); Metadata = @{ Byte = 10 } }
    @{ Case = 'duplicate field'; Fields = @('Header', 'Header'); Status = 'Complete'; Obtained = @('Header'); Unavailable = @(); Metadata = @{ Byte = 10 } }
    @{ Case = 'omitted successful group'; Fields = @('Header'); Status = 'Complete'; Obtained = @(); Unavailable = @(); Metadata = @{ Byte = 10 } }
    @{ Case = 'partial metadata after failure'; Fields = @('Header'); Status = 'Incomplete'; Obtained = @(); Unavailable = @('Header'); Metadata = @{ Byte = 10 } }
  ) {
    $Envelope = [pscustomobject]@{ Status = $Status; EvidenceOnly = $true; WholeFileVerified = $false; RequestedFields = $Fields; ObtainedFields = $Obtained; UnavailableFields = $Unavailable; Metadata = $Metadata }
    $Family.PartialInspection.Invoke = { $Envelope }.GetNewClosure()
    { Invoke-InstallerFamilyOperation -Stream $Source -Family partial-fixture -Operation InspectPartial -Registry (New-InstallerFamilyRegistry $Family) } | Should -Throw '*partial field*'
    $Source.Position | Should -Be 3
  }

  It 'rejects invalid capability declarations: <Case>' -ForEach @(
    @{ Case = 'empty fields'; Partial = @{ Fields = @(); Invoke = {} } }
    @{ Case = 'duplicate fields'; Partial = @{ Fields = @('A', 'A'); Invoke = {} } }
    @{ Case = 'noncallback'; Partial = @{ Fields = @('A'); Invoke = 'Invoke-A' } }
    @{ Case = 'unknown key'; Partial = @{ Fields = @('A'); Invoke = {}; Fallback = {} } }
  ) {
    $Family.PartialInspection = $Partial
    { New-InstallerFamilyRegistry $Family } | Should -Throw '*partial inspection*'
  }
}
