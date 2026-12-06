#Requires -Version 7.4
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  $Plugins = Join-Path $Script:DumplingsPluginRoot 'Plugins'
  $Msi = Join-Path $Plugins 'Installer.MSI/Libraries/Installers'
  Import-Module (Join-Path $Msi 'MSIPartial.psm1') -ErrorAction Stop
  if (!('Dumplings.Tests.GuardedMsiReadStream' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;

namespace Dumplings.Tests
{
    public sealed class GuardedMsiReadStream : MemoryStream
    {
        private readonly long low, high;
        public long BytesRead { get; private set; }

        public GuardedMsiReadStream(byte[] bytes, int offset, int length) : base(bytes, false)
        {
            low = offset;
            high = (long)offset + length;
        }

        public override int Read(Span<byte> destination)
        {
            if (Position < low || Position > high || destination.Length > high - Position)
                throw new InvalidOperationException("Read request left the declared MSI member.");
            // Deliberately return short reads without reaching EOF.
            int count = base.Read(destination.Slice(0, Math.Min(destination.Length, 17)));
            BytesRead += count;
            return count;
        }
    }

    public sealed class FailingMsiReadStream : MemoryStream
    {
        private readonly long failReadAt, refusePosition;
        private bool failed;
        public int RejectedPositionChanges { get; private set; }

        public FailingMsiReadStream(byte[] bytes, long failReadAt, long refusePosition) : base(bytes, false)
        {
            this.failReadAt = failReadAt;
            this.refusePosition = refusePosition;
            base.Position = 99;
        }

        public override long Length => failed ? throw new IOException("Source is unusable after failed request.") : base.Length;

        public override long Position
        {
            get => base.Position;
            set
            {
                if (failed || value == refusePosition)
                {
                    RejectedPositionChanges++;
                    throw new IOException("Cannot restore stream position.");
                }
                base.Position = value;
            }
        }

        public override int Read(Span<byte> destination)
        {
            if (base.Position < failReadAt) return base.Read(destination);
            failed = true;
            throw new IOException("The range request timed out.");
        }
    }
}
'@
  }

  function Set-TestMsiUInt32([byte[]]$Bytes, [int]$Offset, [uint32]$Value) {
    [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset)
  }

  function New-TestMsiMember {
    param([switch]$LongReferences)

    $Buffer = [byte[]]::new(2560)
    [Convert]::FromHexString('D0CF11E0A1B11AE1').CopyTo($Buffer, 0)
    [Convert]::FromHexString('3E000300FEFF09000600').CopyTo($Buffer, 24)
    Set-TestMsiUInt32 $Buffer 44 1 # FAT sector 0
    Set-TestMsiUInt32 $Buffer 48 1 # Directory sector 1
    Set-TestMsiUInt32 $Buffer 56 4096
    Set-TestMsiUInt32 $Buffer 60 2 # miniFAT sector 2
    Set-TestMsiUInt32 $Buffer 64 1
    Set-TestMsiUInt32 $Buffer 68 4294967294
    [Array]::Fill($Buffer, [byte]255, 80, 432)
    [Array]::Fill($Buffer, [byte]255, 512, 512)
    Set-TestMsiUInt32 $Buffer 512 4294967293
    foreach ($Offset in 516, 520, 524) { Set-TestMsiUInt32 $Buffer $Offset 4294967294 }

    $Text = [Text.Encoding]::Latin1
    $Values = 'ProductCode', '{730AB29F-226E-431A-AECC-FA484FD96B85}', 'ProductName', ('Caf' + [char]233), 'ProductLanguage', '1033', 'ALLUSERS', '2'
    $PoolSize = 4 * ($Values.Count + 1)
    $Flags = [uint32]1252
    if ($LongReferences) { $Flags += [uint32]2147483648 }
    Set-TestMsiUInt32 $Buffer 2048 $Flags
    $DataSize = 0
    for ($i = 0; $i -lt $Values.Count; $i++) {
      $TextBytes = $Text.GetBytes($Values[$i])
      [BitConverter]::GetBytes([uint16]$TextBytes.Length).CopyTo($Buffer, 2052 + 4 * $i)
      [BitConverter]::GetBytes([uint16]1).CopyTo($Buffer, 2054 + 4 * $i)
      $TextBytes.CopyTo($Buffer, 2112 + $DataSize)
      $DataSize += $TextBytes.Length
    }
    $Width = $LongReferences ? 3 : 2
    $References = 1, 3, 5, 7, 2, 4, 6, 8
    for ($i = 0; $i -lt $References.Count; $i++) { $Buffer[2368 + $i * $Width] = $References[$i] }

    [Array]::Fill($Buffer, [byte]255, 1536, 512)
    Set-TestMsiUInt32 $Buffer 1536 4294967294
    Set-TestMsiUInt32 $Buffer 1540 2
    Set-TestMsiUInt32 $Buffer 1544 4294967294
    Set-TestMsiUInt32 $Buffer 1556 4294967294

    $Alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._'
    $Entries = @(
      @{ Name = 'Root Entry'; Kind = 5; Right = 4294967295; Start = 3; Size = 512 }
      @{ Name = '_StringPool'; Kind = 2; Right = 2; Start = 0; Size = $PoolSize }
      @{ Name = '_StringData'; Kind = 2; Right = 3; Start = 1; Size = $DataSize }
      @{ Name = 'Property'; Kind = 2; Right = 4294967295; Start = 5; Size = $References.Count * $Width }
    )
    for ($i = 0; $i -lt $Entries.Count; $i++) {
      $Entry = $Entries[$i]
      $Name = if ($i -eq 0) { $Entry.Name } else {
        $Encoded = [Text.StringBuilder]::new().Append([char]0x4840)
        for ($n = 0; $n -lt $Entry.Name.Length; $n += 2) {
          $First = $Alphabet.IndexOf($Entry.Name[$n])
          $Value = ($n + 1 -eq $Entry.Name.Length) ? (0x4800 + $First) : (0x3800 + $First + 64 * $Alphabet.IndexOf($Entry.Name[$n + 1]))
          $null = $Encoded.Append([char]$Value)
        }
        $Encoded.ToString()
      }
      $Start = 1024 + 128 * $i
      [Text.Encoding]::Unicode.GetBytes($Name).CopyTo($Buffer, $Start)
      [BitConverter]::GetBytes([uint16](2 * ($Name.Length + 1))).CopyTo($Buffer, $Start + 64)
      $Buffer[$Start + 66] = $Entry.Kind
      Set-TestMsiUInt32 $Buffer ($Start + 68) 4294967295
      Set-TestMsiUInt32 $Buffer ($Start + 72) $Entry.Right
      Set-TestMsiUInt32 $Buffer ($Start + 76) ($i -eq 0 ? 1 : 4294967295)
      Set-TestMsiUInt32 $Buffer ($Start + 116) $Entry.Start
      Set-TestMsiUInt32 $Buffer ($Start + 120) $Entry.Size
    }
    ([guid]'000c1084-0000-0000-c000-000000000046').ToByteArray().CopyTo($Buffer, 1104)
    return , $Buffer
  }
}

Describe 'Bounded base MSI Property evidence' {
  It 'reads a nonzero-offset member with <Width>-byte string references, short reads, and an open caller stream' -ForEach @(
    @{ Width = 2 }, @{ Width = 3 }
  ) {
    $Bytes = New-TestMsiMember -LongReferences:($Width -eq 3)
    $Container = [byte[]]::new($Bytes.Length + 123)
    $Bytes.CopyTo($Container, 29)
    $Stream = [Dumplings.Tests.GuardedMsiReadStream]::new($Container, 29, $Bytes.Length)
    try {
      $Stream.Position = 10
      $Result = Get-MsiPartialInfo -Stream $Stream -Offset 29 -Length $Bytes.Length
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.EvidenceOnly | Should -BeTrue
      $Result.Metadata.ProductCode | Should -BeExactly '{730AB29F-226E-431A-AECC-FA484FD96B85}'
      $Result.Metadata.UpgradeCode | Should -BeNullOrEmpty
      $Result.Metadata.ProductName | Should -BeExactly ('Caf' + [char]233)
      $Result.Metadata.ProductLanguage | Should -BeOfType ([int])
      $Result.Metadata.ProductLanguage | Should -Be 1033
      $Result.Metadata.AllUsers | Should -BeExactly '2'
      $Result.BytesRead | Should -Be $Stream.BytesRead
      $Stream.Position | Should -Be 10
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'does not use a valid suffix outside the declared MSI member' {
    $Bytes = New-TestMsiMember
    $Stream = [Dumplings.Tests.GuardedMsiReadStream]::new($Bytes, 0, 2048)
    try {
      $Stream.Position = 41
      $Result = Get-MsiPartialInfo -Stream $Stream -Length 2048
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly 'Truncated'
      $Result.Metadata | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 41
    } finally { $Stream.Dispose() }
  }

  It 'caps cumulative reads and leaves caller position unchanged' {
    $Bytes = New-TestMsiMember
    $Stream = [Dumplings.Tests.GuardedMsiReadStream]::new($Bytes, 0, $Bytes.Length)
    try {
      $Stream.Position = 99
      $Result = Get-MsiPartialInfo -Stream $Stream -MaximumReadBytes 513
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly 'LimitExceeded'
      $Result.BytesRead | Should -Be 512
      $Stream.BytesRead | Should -Be 512
      $Stream.Position | Should -Be 99
    } finally { $Stream.Dispose() }
  }

  It 'reports the original read failure when a poisoned source also refuses restoration' {
    $Stream = [Dumplings.Tests.FailingMsiReadStream]::new((New-TestMsiMember), 512, -1)
    try {
      $Result = Get-MsiPartialInfo -Stream $Stream
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly 'ReadError'
      $Result.Diagnostic | Should -Match 'The range request timed out\.'
      $Result.Diagnostic | Should -Not -Match 'Cannot restore stream position'
      $Result.BytesRead | Should -Be 512
      $Result.Metadata | Should -BeNullOrEmpty
      $Stream.RejectedPositionChanges | Should -Be 1
      $Stream.CanRead | Should -BeTrue

      $Again = Get-MsiPartialInfo -Stream $Stream
      $Again.Status | Should -BeExactly 'Incomplete'
      $Again.Reason | Should -BeExactly 'ReadError'
      $Again.BytesRead | Should -Be 0
      $Stream.RejectedPositionChanges | Should -Be 1
    } finally { $Stream.Dispose() }
  }

  It 'returns no metadata if an otherwise successful read cannot restore position' {
    $Stream = [Dumplings.Tests.FailingMsiReadStream]::new((New-TestMsiMember), [long]::MaxValue, 99)
    try {
      $Result = Get-MsiPartialInfo -Stream $Stream
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly 'ReadError'
      $Result.Diagnostic | Should -Match 'Cannot restore stream position\.'
      $Result.Metadata | Should -BeNullOrEmpty
    } finally { $Stream.Dispose() }
  }

  It 'withholds metadata when <Scenario>' -ForEach @(
    @{ Scenario = 'the storage CLSID identifies a patch'; Offset = 1104; Value = 0x000c1086; Reason = 'NotMsi' }
    @{ Scenario = 'the FAT count is impossible'; Offset = 44; Value = 4294967295; Reason = 'Malformed' }
    @{ Scenario = 'the regular directory chain cycles'; Offset = 516; Value = 1; Reason = 'Malformed' }
    @{ Scenario = 'the miniFAT chain cycles'; Offset = 1540; Value = 1; Reason = 'Malformed' }
    @{ Scenario = 'the root directory tree cycles'; Offset = 1224; Value = 1; Reason = 'Malformed' }
    @{ Scenario = 'the Property stream references a missing string'; Offset = 2368; Value = 65535; Reason = 'Malformed' }
    @{ Scenario = 'the Property stream declares a size larger than the member'; Offset = 1528; Value = 2147483647; Reason = 'Truncated' }
    @{ Scenario = 'the string code page is not available'; Offset = 2048; Value = 65535; Reason = 'UnsupportedCodePage' }
  ) {
    $Bytes = New-TestMsiMember
    Set-TestMsiUInt32 $Bytes $Offset $Value
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    try {
      $Stream.Position = 7
      $Result = Get-MsiPartialInfo -Stream $Stream
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly $Reason -Because $Result.Diagnostic
      $Result.Metadata | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 7
    } finally { $Stream.Dispose() }
  }

  It 'throws on invalid caller ranges or a nonseekable stream' {
    $Bytes = New-TestMsiMember
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    try {
      $Stream.Position = 13
      { Get-MsiPartialInfo -Stream $Stream -Offset 1 -Length $Bytes.Length } | Should -Throw '*member must fit*'
      $Stream.Position | Should -Be 13
      $Nonseekable = [IO.Compression.GZipStream]::new($Stream, [IO.Compression.CompressionMode]::Decompress, $true)
      try { { Get-MsiPartialInfo -Stream $Nonseekable } | Should -Throw '*readable, seekable*' }
      finally { $Nonseekable.Dispose() }
    } finally { $Stream.Dispose() }
  }
}

Describe 'Base MSI Property evidence matches Windows Installer' -Skip:(-not $IsWindows) {
  BeforeAll {
    $Toolkit = Join-Path $Plugins 'Installer.Toolkit/Libraries/Infrastructure'
    foreach ($Name in 'Runtime', 'Binary', 'InstallerDiagnostics', 'InstallerEvidence') {
      Import-Module (Join-Path $Toolkit "$Name.psm1") -DisableNameChecking -ErrorAction Stop
    }
    Import-Module (Join-Path $Msi 'MSI.psm1') -DisableNameChecking -ErrorAction Stop
  }

  It 'matches raw Windows Installer properties in <Path>' -ForEach @(
    @{ Path = 'Installers/MSI/Box.Box/2.51.234/BoxDrive-2.51.234.msi' }
    @{ Path = 'Installers/MSI/NickeManarin.ScreenToGif/2.43.2/ScreenToGif-2.43.2-x64.msi' }
  ) {
    $Fixture = Resolve-DumplingsTestFixturePath -RelativePath $Path
    if (!(Test-Path -LiteralPath $Fixture -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $Path"; return }
    $Pin = Get-Content -LiteralPath "$Fixture.fixture.json" -Raw | ConvertFrom-Json
    (Get-DumplingsTestFixtureHash -Path $Fixture) | Should -BeExactly $Pin.Sha256
    (Get-Item -LiteralPath $Fixture).Length | Should -Be $Pin.Length
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Fixture, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    $Stream = [IO.File]::OpenRead($Fixture)
    try {
      $Result = Get-MsiPartialInfo -Stream $Stream
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.BytesRead | Should -BeLessThan 128KB
      foreach ($Key in 'ProductCode', 'UpgradeCode', 'ProductName', 'ProductVersion', 'Manufacturer', 'ProductLanguage', 'AllUsers', 'MsiInstallPerUser') {
        $PropertyName = $Key.ToUpperInvariant() -cin 'ALLUSERS', 'MSIINSTALLPERUSER' ? $Key.ToUpperInvariant() : $Key
        $Value = $Database.ExecutePropertyQuery($PropertyName)
        if ($Value -and $Key -in 'ProductCode', 'UpgradeCode') { $Value = ([guid]$Value).ToString('B').ToUpperInvariant() }
        if ($null -ne $Value -and $Key -eq 'ProductLanguage') { $Value = [int]$Value }
        $Result.Metadata.$Key | Should -BeExactly $Value -Because $Key
      }
    } finally { $Stream.Dispose(); $Database.Close() }
  }
}
