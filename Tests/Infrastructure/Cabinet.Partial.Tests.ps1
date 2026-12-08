#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/CabinetFixture.ps1')
  $Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/Cabinet.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/Network.Web/Libraries/Networking/Web.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1" -ErrorAction Stop
  if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) { Add-Type -Path "$Root/Tests/Services/WinGetHttpRangeFixture.cs" }
}

Describe 'Partial cabinet directory evidence' -Tag Unit {
  BeforeEach {
    $Fixture = New-TestCabinet -Folders @(@{
        Compression = 0
        Blocks      = @(foreach ($Index in 0..7) { @{ Data = [byte[]]::new(32768); ExpandedLength = 32768 } })
      }) -Files @(
      @{ Name = 'first.bin'; Length = 32768; Offset = 0; Folder = 0 }
      @{ Name = 'sub\second.bin'; Length = 7 * 32768; Offset = 32768; Folder = 0 }
    )
    $Path = Join-Path $TestDrive 'partial.cab'
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $Source = $Remote = $Server = $null
  }
  AfterEach { ${Source}?.Dispose(); ${Remote}?.Dispose(); ${Server}?.Dispose() }

  It 'returns only detached catalog evidence without decoding a payload or loading FDI' {
    Mock Import-CabinetDependency -ModuleName Cabinet { throw 'Unexpected native fallback.' }
    $Result = Get-CabinetPartialInfo -Path $Path
    $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
    $Result.EvidenceScope | Should -BeExactly 'CabinetCatalog'
    $Result.EvidenceOnly | Should -BeTrue
    $Result.WholeFileVerified | Should -BeFalse
    $Result.Metadata.Entries.Count | Should -Be 2
    $Result.Metadata.Entries[1].FolderOffset | Should -Be 32768
    $Result.BytesRead | Should -BeLessThan 1KB
    ($Result.Metadata.Entries | Select-Object FullName, SourceName, Length | ConvertTo-Json -Compress) | Should -BeExactly (Get-CabinetEntry -Path $Path | ConvertTo-Json -Compress)
    ($Result | ConvertTo-Json -Depth 8 -Compress) | Should -Not -Match 'SourceStream|InstallerSha256|ProductCode'
    Should -Invoke Import-CabinetDependency -ModuleName Cabinet -Times 0 -Exactly
  }

  It 'discovers the directory over HTTP within the independent transport and parser budgets' {
    $Server = [Dumplings.Tests.HttpRangeFixture]::new('Normal', $Fixture.Bytes.Length, $Fixture.Bytes)
    $Remote = New-WinGetHttpRangeStream -Uri $Server.Url -BlockSize 256 -MaxBytes 4KB -MaxRequests 8 -RecordRanges
    $Remote.Position = 33
    $Result = Get-CabinetPartialInfo -Stream $Remote -MaximumReadBytes 1KB
    $Expected = Get-CabinetPartialInfo -Path $Path
    $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
    ($Result.Metadata | ConvertTo-Json -Depth 8 -Compress) | Should -BeExactly ($Expected.Metadata | ConvertTo-Json -Depth 8 -Compress)
    $Remote.Position | Should -Be 33
    $Remote.CanRead | Should -BeTrue
    $Remote.ResponseBytesRead | Should -BeLessOrEqual 4KB
    $Remote.ResponseBytesRead | Should -BeLessThan $Fixture.Bytes.Length
    ($Remote.CompletedRanges | Measure-Object -Property Length -Sum).Sum | Should -Be $Remote.ResponseBytesRead
  }

  It 'preserves the caller position for a bounded embedded cabinet' {
    $Bytes = [byte[]]::new(37 + $Fixture.Bytes.Length + 23)
    $Fixture.Bytes.CopyTo($Bytes, 37)
    $Source = [IO.MemoryStream]::new($Bytes, $false)
    $Source.Position = 11
    $Result = Get-CabinetPartialInfo -Stream $Source -Offset 37 -Length $Fixture.Bytes.Length
    $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
    $Result.Metadata.Entries.Count | Should -Be 2
    $Source.Position | Should -Be 11
    $Source.CanRead | Should -BeTrue
  }

  It 'reports <Case> atomically without a complete-file fallback' -ForEach @(
    @{ Case = 'logical read limit'; Options = @{ MaximumReadBytes = 16 }; Reason = 'LimitExceeded'; Mutation = '' }
    @{ Case = 'catalog limit'; Options = @{ MaximumEntries = 1 }; Reason = 'LimitExceeded'; Mutation = '' }
    @{ Case = 'truncated cabinet'; Options = @{}; Reason = 'Malformed'; Mutation = 'Truncated' }
    @{ Case = 'linked cabinet header'; Options = @{}; Reason = 'Unsupported'; Mutation = 'Linked' }
  ) {
    if ($Mutation -ceq 'Truncated') { $Fixture.Bytes = $Fixture.Bytes[0..($Fixture.Bytes.Length - 2)] }
    if ($Mutation -ceq 'Linked') { $Fixture.Bytes[30] = 1 }
    $Source = [IO.MemoryStream]::new([byte[]]$Fixture.Bytes, $false)
    $Source.Position = 7
    $Result = Get-CabinetPartialInfo -Stream $Source @Options
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly $Reason -Because $Result.Diagnostic
    $Result.ObtainedFields | Should -HaveCount 0
    $Result.UnavailableFields | Should -BeExactly @('Entries')
    $Result.Metadata | Should -BeNullOrEmpty
    $Source.Position | Should -Be 7
    $Source.CanRead | Should -BeTrue
  }
}
