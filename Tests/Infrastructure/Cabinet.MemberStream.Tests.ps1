#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/CabinetFixture.ps1')
  $Infrastructure = Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit/Libraries/Infrastructure'
  Import-Module (Join-Path $Infrastructure 'Cabinet.psm1') -ErrorAction Stop
  Import-Module (Join-Path $Infrastructure 'Binary.psm1') -ErrorAction Stop

  if (!('Dumplings.Tests.CabinetRestoreFailureStream' -as [type])) {
    Add-Type -TypeDefinition @'
using System.IO;
namespace Dumplings.Tests {
  public sealed class CabinetRestoreFailureStream : MemoryStream {
    public int RestoreAttempts { get; private set; }
    public CabinetRestoreFailureStream(byte[] bytes) : base(bytes, false) { base.Position = 13; }
    public override long Position {
      get => base.Position;
      set {
        if (value == 13) {
          RestoreAttempts++;
          throw new IOException("CAB position restore failed.");
        }
        base.Position = value;
      }
    }
  }
}
'@
  }

  function New-MemberTestCabinet {
    param ([int]$Compression = 0)
    New-TestCabinet -Folders @(
      @{ Compression = 0; Blocks = @(@{ Data = [byte[]]@(1, 2, 3); ExpandedLength = 3 }) }
      @{ Compression = $Compression; Blocks = @(@{ Data = [byte[]]@(7, 8, 9); ExpandedLength = 3 }) }
    ) -Files @(
      @{ Name = 'ignored.bin'; Length = 3; Offset = 0; Folder = 0 }
      @{ Name = '../selected.bin'; Length = 3; Offset = 0; Folder = 1 }
    )
  }
}

Describe 'Open-CabinetMemberStream' {
  BeforeEach {
    $Scratch = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $SpoolPath = Join-Path $Scratch 'member.tmp'
    $Arguments = @{ Name = '../selected.bin'; MaximumBytes = 3; MaximumDecodedBytes = 3; MaximumEntries = 2 }
    $Source = $View = $Member = $null
    Mock New-CabinetMemberSpoolPath -ModuleName Cabinet { $SpoolPath }
    Mock Import-CabinetDependency -ModuleName Cabinet { throw 'Unexpected native CAB fallback.' }
  }

  AfterEach {
    ${Member}?.Dispose()
    ${View}?.Dispose()
    if ($Source) {
      $Source.CanRead | Should -BeTrue
      $Source.Position | Should -Be 13
      $Source.Dispose()
    }
    Should -Invoke Import-CabinetDependency -ModuleName Cabinet -Times 0 -Exactly
  }

  It 'spools only the exact nonfirst stored member, leaving the borrowed source open' {
    $Fixture = New-MemberTestCabinet
    # An invalid checksum in the other folder proves it is not decoded.
    $At = $Fixture.BlockOffsets[0][0]
    $Fixture.Bytes[$At] = $Fixture.Bytes[$At] -bxor 0x80
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 13

    $Member = Open-CabinetMemberStream -Stream $Source @Arguments
    $Member.GetType() | Should -Be ([IO.FileStream])
    $Member.Name | Should -BeExactly $SpoolPath
    $Member.CanRead | Should -BeTrue
    $Member.CanSeek | Should -BeTrue
    $Member.CanWrite | Should -BeFalse
    $Member.Position | Should -Be 0
    $Member.Length | Should -Be 3
    $Member.Position = 2
    $Member.ReadByte() | Should -Be 9
    $Member.Position = 0
    $Member.ReadByte() | Should -Be 7
    $Member.Dispose()
    $Member = $null
    [IO.File]::Exists($SpoolPath) | Should -BeFalse
    @(Get-ChildItem -LiteralPath $Scratch -Force).Count | Should -Be 0
    [IO.File]::Exists((Join-Path $TestDrive 'selected.bin')) | Should -BeFalse
  }

  It 'opens a selected MSZIP member across history-dependent blocks with separate budgets' {
    $Fixture = New-TestCabinetWithMsZipHistory
    $Expected = [byte[]]$Fixture.Payload[$Fixture.PrefixLength..($Fixture.Payload.Length - 1)]
    $Source = [IO.MemoryStream]::new($Fixture.Cabinet.Bytes, $false)
    $Source.Position = 13
    $Arguments.Name = 'spanning.bin'
    $Arguments.MaximumBytes = $Expected.Length
    $Arguments.MaximumDecodedBytes = $Fixture.Payload.Length

    $Member = Open-CabinetMemberStream -Stream $Source @Arguments
    $Member.Length | Should -Be $Expected.Length
    $Observed = [Security.Cryptography.SHA256]::HashData($Member)
    [Convert]::ToHexString($Observed) | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Expected)))
    $Member.Dispose()
    $Member = $null
    [IO.File]::Exists($SpoolPath) | Should -BeFalse
  }

  It 'preserves <Case> failure type and leaves no spool' -ForEach @(
    @{ Case = 'late data checksum'; ErrorType = 'System.IO.InvalidDataException'; Message = '*checksum*' }
    @{ Case = 'truncated cabinet'; ErrorType = 'System.IO.InvalidDataException'; Message = '*header range*' }
    @{ Case = 'truncated MSZIP data'; ErrorType = 'System.IO.EndOfStreamException'; Message = '*MSZIP data is truncated*' }
    @{ Case = 'linked cabinet'; ErrorType = 'System.NotSupportedException'; Message = '*linked cabinet*' }
    @{ Case = 'unsupported compression'; ErrorType = 'System.NotSupportedException'; Message = '*stored and MSZIP*' }
    @{ Case = 'missing exact name'; ErrorType = 'System.IO.InvalidDataException'; Message = '*entry was not found*' }
    @{ Case = 'member output budget'; ErrorType = 'Dumplings.InstallerInfrastructure.CabinetLimitException'; Message = '*output limit*' }
    @{ Case = 'skipped MSZIP prefix budget'; ErrorType = 'Dumplings.InstallerInfrastructure.CabinetLimitException'; Message = '*decoded-byte limit*' }
    @{ Case = 'catalog entry budget'; ErrorType = 'Dumplings.InstallerInfrastructure.CabinetLimitException'; Message = '*catalog exceeds*' }
    @{ Case = 'caller source budget'; ErrorType = 'Dumplings.InstallerInfrastructure.ReadBudgetExceededException'; Message = '*budget*' }
  ) {
    $Fixture = New-MemberTestCabinet
    switch ($Case) {
      'truncated cabinet' { $Fixture.Bytes = [byte[]]$Fixture.Bytes[0..($Fixture.Bytes.Length - 2)] }
      'linked cabinet' { $Fixture.Bytes[30] = 1 }
      'unsupported compression' { $Fixture = New-MemberTestCabinet -Compression 3 }
      'missing exact name' { $Arguments.Name = '*.bin' }
      'member output budget' { $Arguments.MaximumBytes = 2 }
      'catalog entry budget' { $Arguments.MaximumEntries = 1 }
      'truncated MSZIP data' {
        $Block = New-TestCabinetFixedBlock -Literals ([byte[]]@(65, 66, 67)) -MissingEnd
        $Fixture = New-TestCabinet -Folders @(@{ Compression = 1; Blocks = @(@{ Data = $Block; ExpandedLength = 3 }) }) `
          -Files @(@{ Name = '../selected.bin'; Length = 3; Offset = 0; Folder = 0 })
      }
      { $_ -in 'late data checksum', 'skipped MSZIP prefix budget' } {
        $History = New-TestCabinetWithMsZipHistory
        $Fixture = $History.Cabinet
        $Arguments.Name = 'spanning.bin'
        $Arguments.MaximumBytes = $History.Payload.Length - $History.PrefixLength
        $Arguments.MaximumDecodedBytes = $History.Payload.Length
        if ($Case -eq 'late data checksum') {
          $At = $Fixture.BlockOffsets[0][2]
          $Fixture.Bytes[$At] = $Fixture.Bytes[$At] -bxor 0x80
        } else { $Arguments.MaximumDecodedBytes-- }
      }
    }
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 13
    $InputStream = $Source
    if ($Case -eq 'caller source budget') {
      $View = New-BoundedReadStream -Stream $Source -Offset 0 -Length $Fixture.Bytes.Length -LeaveOpen -MaximumReadBytes 16
      $View.Position = 7
      $InputStream = $View
    }

    $Failure = { Open-CabinetMemberStream -Stream $InputStream @Arguments } | Should -Throw -ExpectedMessage $Message -PassThru
    $Failure.Exception.GetType().FullName | Should -BeExactly $ErrorType
    @(Get-ChildItem -LiteralPath $Scratch -Force).Count | Should -Be 0
    if ($View) {
      $View.Position | Should -Be 7
      $View.CanRead | Should -BeTrue
    }
  }

  It 'does not overwrite or delete a preexisting file at the spool path' {
    [IO.File]::WriteAllText($SpoolPath, 'not owned')
    $Fixture = New-MemberTestCabinet
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 13

    { Open-CabinetMemberStream -Stream $Source @Arguments } | Should -Throw -ExceptionType ([IO.IOException])
    [IO.File]::ReadAllText($SpoolPath) | Should -BeExactly 'not owned'
    @(Get-ChildItem -LiteralPath $Scratch -Force).Count | Should -Be 1
  }

  It 'cleans up after <Case> without closing the source or masking the first failure' -ForEach @(
    @{ Case = 'position restoration fails after extraction'; BadChecksum = $false; ErrorType = 'System.IO.IOException'; Message = '*position restore failed*' }
    @{ Case = 'extraction and position restoration both fail'; BadChecksum = $true; ErrorType = 'System.IO.InvalidDataException'; Message = '*checksum*' }
  ) {
    $Fixture = New-MemberTestCabinet
    if ($BadChecksum) {
      $At = $Fixture.BlockOffsets[1][0]
      $Fixture.Bytes[$At] = $Fixture.Bytes[$At] -bxor 0x80
    }
    $Unrelated = Join-Path $Scratch 'unrelated.tmp'
    [IO.File]::WriteAllText($Unrelated, 'not owned')
    $Borrowed = [Dumplings.Tests.CabinetRestoreFailureStream]::new($Fixture.Bytes)
    try {
      $Failure = {
        $Unexpected = Open-CabinetMemberStream -Stream $Borrowed @Arguments
        $Unexpected.Dispose()
      } | Should -Throw -ExpectedMessage $Message -PassThru
      $Failure.Exception.GetType().FullName | Should -BeExactly $ErrorType
      $Borrowed.RestoreAttempts | Should -Be 1
      $Borrowed.CanRead | Should -BeTrue
      [IO.File]::Exists($SpoolPath) | Should -BeFalse
      [IO.File]::ReadAllText($Unrelated) | Should -BeExactly 'not owned'
    } finally { $Borrowed.Dispose() }
  }
}

Describe 'CAB member system temp lifetime' {
  It 'allocates distinct spools and deletes each on close' {
    $Source = [IO.MemoryStream]::new((New-MemberTestCabinet).Bytes, $false)
    $First = $Second = $null
    try {
      $ArgsForMember = @{ Stream = $Source; Name = '../selected.bin'; MaximumBytes = 3; MaximumDecodedBytes = 3 }
      $First = Open-CabinetMemberStream @ArgsForMember
      $Second = Open-CabinetMemberStream @ArgsForMember
      $FirstPath = $First.Name
      $SecondPath = $Second.Name
      $FirstPath | Should -Not -Be $SecondPath
      [IO.Path]::GetDirectoryName($FirstPath) | Should -Be ([IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()))

      $First.Dispose()
      [IO.File]::Exists($FirstPath) | Should -BeFalse
      $Second.ReadByte() | Should -Be 7
      $Second.Dispose()
      [IO.File]::Exists($SecondPath) | Should -BeFalse
    } finally {
      ${First}?.Dispose()
      ${Second}?.Dispose()
      $Source.Dispose()
    }
  }
}
