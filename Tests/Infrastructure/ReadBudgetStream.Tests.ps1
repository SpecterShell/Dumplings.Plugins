#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit/Libraries/Infrastructure/Binary.psm1') -ErrorAction Stop
  $WarmView = New-BoundedReadStream -Stream ([IO.MemoryStream]::new()) -Offset 0 -Length 0
  $WarmView.Dispose()
  if (!('Dumplings.Tests.ReadBudgetFixture' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
namespace Dumplings.Tests {
  public sealed class ReadBudgetFixture : MemoryStream {
    public int Reads;
    public int Chunk = int.MaxValue;
    public ReadBudgetFixture(byte[] bytes) : base(bytes, false) { }
    public override int Read(byte[] buffer, int offset, int count) { Reads++; return base.Read(buffer, offset, Math.Min(count, Chunk)); }
    public override int Read(Span<byte> buffer) {
      Reads++;
      int count = (int)Math.Min(Math.Min(buffer.Length, Chunk), Length - Position);
      for (int i = 0; i < count; i++) buffer[i] = (byte)base.ReadByte();
      return count;
    }
    public static int ReadSpan(Stream stream, byte[] buffer) { return stream.Read(buffer.AsSpan()); }
  }
}
'@
  }
}

Describe 'Bounded parser read budgets' -Tag Unit {
  BeforeEach {
    $Source = [Dumplings.Tests.ReadBudgetFixture]::new([byte[]](0..31))
    $View = $null
  }
  AfterEach { ${View}?.Dispose(); $Source.Dispose() }

  It 'keeps the four-argument constructor and bounds a member independently of its read budget' {
    $View = [Dumplings.InstallerInfrastructure.BoundedReadStream]::new($Source, 9, 4, $true)
    $View.ReadByte() | Should -Be 9
    $View.Seek(-1, 'End') | Should -Be 3
    $View.ReadByte() | Should -Be 12
    $View.ReadByte() | Should -Be -1
    $View.BytesRead | Should -Be 2
    $View.MaximumReadBytes | Should -Be ([long]::MaxValue)
    { $View.Seek(1, 'Current') } | Should -Throw '*outside*'
  }

  It 'charges rereads while seeks, zero-length reads and EOF consume no budget' {
    $View = New-BoundedReadStream -Stream $Source -Offset 4 -Length 4 -LeaveOpen -MaximumReadBytes 4
    $Buffer = [byte[]]::new(2)
    $View.Read($Buffer, 0, 2) | Should -Be 2
    $View.Position = 0
    $View.Read($Buffer, 0, 2) | Should -Be 2
    $View.Read($Buffer, 0, 0) | Should -Be 0
    $View.Position = 4
    $View.ReadByte() | Should -Be -1
    $View.BytesRead | Should -Be 4
    $View.Position = 0
    { $View.ReadByte() } | Should -Throw '*read budget*'
    $Source.Reads | Should -Be 2
  }

  It 'rejects a request beyond the budget before changing source position or reading bytes' {
    $View = New-BoundedReadStream -Stream $Source -Offset 4 -Length 8 -LeaveOpen -MaximumReadBytes 3
    $Source.Position = 21
    $Failure = try { $View.Read([byte[]]::new(4), 0, 4); $null } catch { $_.Exception.GetBaseException() }
    $Failure.GetType().FullName | Should -BeExactly 'Dumplings.InstallerInfrastructure.ReadBudgetExceededException'
    $Failure.MaximumReadBytes | Should -Be 3
    $Failure.RequestedBytes | Should -Be 4
    $Failure.BytesRead | Should -Be 0
    $View.BytesRead | Should -Be 0
    $Source.Reads | Should -Be 0
    $Source.Position | Should -Be 21
  }

  It 'charges actual short reads and checks both span and byte-array calls' {
    $Source.Chunk = 2
    $View = New-BoundedReadStream -Stream $Source -Offset 0 -Length 8 -LeaveOpen -MaximumReadBytes 5
    $View.Read([byte[]]::new(4), 0, 4) | Should -Be 2
    [Dumplings.Tests.ReadBudgetFixture]::ReadSpan($View, [byte[]]::new(3)) | Should -Be 2
    $View.ReadByte() | Should -Be 4
    $View.BytesRead | Should -Be 5
    { [Dumplings.Tests.ReadBudgetFixture]::ReadSpan($View, [byte[]]::new(1)) } | Should -Throw '*read budget*'
    $Source.Reads | Should -Be 3
  }

  It 'releases a view without closing a caller-owned stream and rejects access after disposal' {
    $View = New-BoundedReadStream -Stream $Source -Offset 0 -Length 8 -LeaveOpen
    $View.Dispose()
    $View.Dispose()
    $View.CanRead | Should -BeFalse
    $View.CanSeek | Should -BeFalse
    { $View.ReadByte() } | Should -Throw '*disposed*'
    $Source.CanRead | Should -BeTrue
  }

  It 'closes an owned source and rejects overflowing byte-array arguments before a source read' {
    $View = New-BoundedReadStream -Stream $Source -Offset 0 -Length 8
    { $View.Read([byte[]]::new(3), [int]::MaxValue, 1) } | Should -Throw
    $Source.Reads | Should -Be 0
    $View.Dispose()
    $Source.CanRead | Should -BeFalse
  }
}
