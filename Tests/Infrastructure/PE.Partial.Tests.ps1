#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/PartialPeFixture.ps1')
  $Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/PE.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1" -ErrorAction Stop
  if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) { Add-Type -Path "$Root/Tests/Services/WinGetHttpRangeFixture.cs" }
}

Describe 'Bounded partial PE metadata' -Tag Unit {
  BeforeEach {
    $Fixture = New-TestPartialPe
    $Path = Join-Path $TestDrive 'metadata.exe'
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $Source = $Remote = $Server = $null
  }
  AfterEach { ${Source}?.Dispose(); ${Remote}?.Dispose(); ${Server}?.Dispose() }

  It 'matches local full helpers while excluding the unrelated resource payload' {
    $Actual = Get-PEPartialInfo -Path $Path -Field Layout, ResourceCatalog, VersionStrings, ExecutionLevel
    $Actual.Status | Should -BeExactly 'Complete' -Because $Actual.Diagnostic
    $Actual.Metadata.VersionStrings.ProductName | Should -BeExactly 'Fixture Product'
    $Actual.Metadata.VersionStrings.FileVersion | Should -BeExactly '1.2.3.4'
    $Actual.Metadata.ExecutionLevel | Should -BeExactly (Get-PERequestedExecutionLevel -Path $Path)
    ($Actual.Metadata.VersionStrings | ConvertTo-Json -Compress) | Should -BeExactly (Get-PEVersionStringTable -Path $Path | ConvertTo-Json -Compress)
    $Actual.Metadata.Layout.MachineName | Should -BeExactly 'AMD64'
    $Actual.Metadata.ResourceCatalog.Count | Should -Be 3
    $Actual.BytesRead | Should -BeLessThan 4KB
    $Actual.EvidenceScope | Should -BeExactly 'PEMetadata'
    $Actual.EvidenceOnly | Should -BeTrue
    $Actual.WholeFileVerified | Should -BeFalse
    $Actual.UnavailableFields | Should -HaveCount 0
    ($Actual | ConvertTo-Json -Depth 15 -Compress) | Should -Not -Match 'SourceStream|NativeLayout|InstallerSha256|ProductCode'
  }

  It 'discovers version and manifest ranges over HTTP without a prior local offset trace' {
    $Server = [Dumplings.Tests.HttpRangeFixture]::new('Normal', $Fixture.Bytes.Length, $Fixture.Bytes)
    $Remote = New-WinGetHttpRangeStream -Uri $Server.Url -BlockSize 512 -MaxBytes 8KB -MaxRequests 16 -RecordRanges
    $Remote.Position = 37
    $Expected = Get-PEPartialInfo -Path $Path -Field Layout, ResourceCatalog, VersionStrings, ExecutionLevel
    $Actual = Get-PEPartialInfo -Stream $Remote -Field Layout, ResourceCatalog, VersionStrings, ExecutionLevel
    $Actual.Status | Should -BeExactly 'Complete' -Because $Actual.Diagnostic
    ($Actual.Metadata | ConvertTo-Json -Depth 15 -Compress) | Should -BeExactly ($Expected.Metadata | ConvertTo-Json -Depth 15 -Compress)
    $Actual.BytesRead | Should -Be $Expected.BytesRead
    $Remote.Position | Should -Be 37
    $Remote.CanRead | Should -BeTrue
    $Remote.ResponseBytesRead | Should -BeLessOrEqual 8KB
    $Remote.ResponseBytesRead | Should -BeLessThan $Fixture.Bytes.Length
    $Remote.RequestsUsed | Should -BeLessOrEqual 16
    ($Remote.CompletedRanges | Measure-Object -Property Length -Sum).Sum | Should -Be $Remote.ResponseBytesRead
  }

  It 'limits requested fields and preserves a nested member boundary and caller position' {
    $Bytes = [byte[]]::new(31 + $Fixture.Bytes.Length + 23)
    $Fixture.Bytes.CopyTo($Bytes, 31)
    $Source = [IO.MemoryStream]::new($Bytes, $false)
    $Source.Position = 19
    $Actual = Get-PEPartialInfo -Stream $Source -Offset 31 -Length $Fixture.Bytes.Length -Field Layout
    $Actual.Status | Should -BeExactly 'Complete' -Because $Actual.Diagnostic
    $Actual.RequestedFields | Should -BeExactly @('Layout')
    $Actual.ObtainedFields | Should -BeExactly @('Layout')
    $Actual.Metadata.PSObject.Properties.Name | Should -BeExactly @('Layout')
    $Actual.SourceRange.Offset | Should -Be 31
    $Actual.SourceRange.Length | Should -Be $Fixture.Bytes.Length
    $Source.Position | Should -Be 19
    $Source.CanRead | Should -BeTrue
  }

  It 'returns atomic limit evidence for <Case>' -ForEach @(
    @{ Case = 'logical reads'; Options = @{ MaximumReadBytes = 32 } }
    @{ Case = 'selected resource allocation'; Options = @{ MaximumResourceBytes = 32 } }
    @{ Case = 'resource catalog count'; Options = @{ MaximumResources = 1 } }
  ) {
    $Source = [IO.File]::OpenRead($Path)
    $Source.Position = 17
    $Actual = Get-PEPartialInfo -Stream $Source @Options
    $Actual.Status | Should -BeExactly 'Incomplete'
    $Actual.Reason | Should -BeExactly 'LimitExceeded' -Because $Actual.Diagnostic
    $Actual.Metadata | Should -BeNullOrEmpty
    $Actual.ObtainedFields | Should -HaveCount 0
    $Actual.UnavailableFields | Should -HaveCount 3
    $Source.Position | Should -Be 17
    $Source.CanRead | Should -BeTrue
  }

  It 'keeps a transport rejection separate from malformed PE evidence and does not fetch a fallback' {
    $Server = [Dumplings.Tests.HttpRangeFixture]::new('LaterFull', $Fixture.Bytes.Length, $Fixture.Bytes)
    $Remote = New-WinGetHttpRangeStream -Uri $Server.Url -BlockSize 512
    $Remote.Position = 11
    $Actual = Get-PEPartialInfo -Stream $Remote
    $Actual.Status | Should -BeExactly 'Incomplete'
    $Actual.Reason | Should -BeExactly 'ReadError'
    $Actual.Metadata | Should -BeNullOrEmpty
    $Actual.Diagnostic | Should -Not -Match '127\.0\.0\.1|fixture-secret'
    $Remote.ResponseBytesRead | Should -Be 1
    $Remote.RequestsUsed | Should -Be 2
    $Remote.Position | Should -Be 11
  }

  It 'does not return successful layout fields after encountering malformed requested data' {
    $Fixture.Bytes[0] = 0
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 7
    $Actual = Get-PEPartialInfo -Stream $Source
    $Actual.Status | Should -BeExactly 'Incomplete'
    $Actual.Reason | Should -BeExactly 'Malformed'
    $Actual.Metadata | Should -BeNullOrEmpty
    $Actual.ObtainedFields | Should -HaveCount 0
    $Source.Position | Should -Be 7
  }

  It 'reads an overstated text length only through its bounded terminator and records recovery' {
    $Key = [Text.Encoding]::Unicode.GetBytes('CompanyName' + [char]0)
    $KeyAt = -1
    for ($Index = 0; $Index -lt $Fixture.Bytes.Length - $Key.Length; $Index += 2) {
      if ($Fixture.Bytes[$Index] -eq $Key[0] -and [Text.Encoding]::Unicode.GetString($Fixture.Bytes, $Index, $Key.Length) -ceq ('CompanyName' + [char]0)) { $KeyAt = $Index; break }
    }
    $KeyAt | Should -BeGreaterThan 0
    $BlockAt = $KeyAt - 6
    [BitConverter]::GetBytes([uint16]([BitConverter]::ToUInt16($Fixture.Bytes, $BlockAt + 2) + 1)).CopyTo($Fixture.Bytes, $BlockAt + 2)
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $Result = Get-PEPartialInfo -Path $Path
    $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
    $Result.Metadata.VersionStrings.CompanyName | Should -BeExactly 'Fixture Vendor'
    $Result.Notices.Count | Should -Be 1
    $Result.Notices[0].Id | Should -BeExactly 'PE.VersionString.TerminatedLengthMismatch'
    $Result.Notices[0].Key | Should -BeExactly 'CompanyName'
    if ($IsWindows) { [Diagnostics.FileVersionInfo]::GetVersionInfo($Path).CompanyName | Should -BeExactly $Result.Metadata.VersionStrings.CompanyName }
    $End = $BlockAt + [BitConverter]::ToUInt16($Fixture.Bytes, $BlockAt)
    $Fixture.Bytes[$End - 2] = 88
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $Failed = Get-PEPartialInfo -Path $Path
    $Failed.Status | Should -BeExactly 'Incomplete'
    $Failed.Reason | Should -BeExactly 'Malformed'
    $Failed.Metadata | Should -BeNullOrEmpty
  }
}
