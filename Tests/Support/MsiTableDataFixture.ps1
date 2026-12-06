function Set-TestMsiTableDataUInt ([byte[]]$Bytes, [int]$Offset, [uint32]$Value, [int]$Width) {
  [Array]::Copy([BitConverter]::GetBytes($Value), 0, $Bytes, $Offset, $Width)
}

function ConvertTo-TestMsiTableDataStreamName ([string]$Name, [bool]$Table) {
  $Alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._'
  $Encoded = $(if ($Table) { [string][char]0x4840 } else { '' })
  for ($i = 0; $i -lt $Name.Length; $i++) {
    $First = $Alphabet.IndexOf($Name[$i])
    $Second = if ($i + 1 -lt $Name.Length) { $Alphabet.IndexOf($Name[$i + 1]) } else { -1 }
    if ($First -lt 0) { $Encoded += $Name[$i] }
    elseif ($Second -lt 0) { $Encoded += [char](0x4800 + $First) }
    else { $Encoded += [char](0x3800 + $First + ($Second -shl 6)); $i++ }
  }
  return $Encoded
}

function New-TestMsiTableDataCatalog ([string[]]$Names, [object[]]$ColumnRows, [string[]]$Strings, [int]$Width = 2) {
  $Ids = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
  $StringData = [Text.Encoding]::Latin1.GetBytes(($Strings -join ''))
  $Pool = [byte[]]::new(4 + $Strings.Count * 4)
  Set-TestMsiTableDataUInt $Pool 0 ($Width -eq 3 ? (2147483648L + 1252) : 1252) 4
  for ($i = 0; $i -lt $Strings.Count; $i++) {
    $Ids[$Strings[$i]] = $i + 1
    Set-TestMsiTableDataUInt $Pool (4 + $i * 4) $Strings[$i].Length 2
    Set-TestMsiTableDataUInt $Pool (6 + $i * 4) 1 2
  }

  $Tables = [byte[]]::new($Names.Count * $Width)
  for ($i = 0; $i -lt $Names.Count; $i++) {
    Set-TestMsiTableDataUInt $Tables ($i * $Width) $Ids[$Names[$i]] $Width
  }
  $Rows = $ColumnRows.Count
  $Columns = [byte[]]::new($Rows * (2 * $Width + 4))
  for ($i = 0; $i -lt $Rows; $i++) {
    $Table, $Ordinal, $Name, $RawType = $ColumnRows[$i]
    Set-TestMsiTableDataUInt $Columns ($i * $Width) $Ids[$Table] $Width
    Set-TestMsiTableDataUInt $Columns ($Rows * $Width + $i * 2) (0x8000 + $Ordinal) 2
    Set-TestMsiTableDataUInt $Columns ($Rows * ($Width + 2) + $i * $Width) $Ids[$Name] $Width
    Set-TestMsiTableDataUInt $Columns ($Rows * (2 * $Width + 2) + $i * 2) (0x8000 -bxor $RawType) 2
  }
  @{ Ids = $Ids; Pool = $Pool; StringData = $StringData; Tables = $Tables; Columns = $Columns }
}

function New-TestMsiPropertyMember {
  $Catalog = New-TestMsiTableDataCatalog -Names @('Property') -ColumnRows @(@('Property', 1, 'Property', 0x2D48), @('Property', 2, 'Value', 0x1F00)) -Strings @('Property', 'Value', 'ProductCode', '{BA2AA104-4EB9-4A29-808C-C2DFA3697D41}', 'ProductName', 'Portable fixture')
  $Rows = [byte[]]::new(8)
  $Index = 0
  foreach ($Name in 'ProductCode', 'ProductName', '{BA2AA104-4EB9-4A29-808C-C2DFA3697D41}', 'Portable fixture') {
    Set-TestMsiTableDataUInt $Rows $Index $Catalog.Ids[$Name] 2
    $Index += 2
  }
  New-TestMsiTableDataCompoundMember -Entries @(
    @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
    @{ Name = '_StringPool'; Start = 0; Data = $Catalog.Pool }
    @{ Name = '_StringData'; Start = 1; Data = $Catalog.StringData }
    @{ Name = '_Tables'; Start = 3; Data = $Catalog.Tables }
    @{ Name = '_Columns'; Start = 4; Data = $Catalog.Columns }
    @{ Name = 'Property'; Start = 6; Data = $Rows }
  )
}

function New-TestMsiTableDataMember (
  [ValidateSet(2, 3)][int]$Width = 2,
  [string]$GoodTableName = 'Good',
  [uint16]$BinaryMarker = 1
) {
  $Names = @('Sample', $GoodTableName, 'Unrelated', 'Empty')
  $ColumnRows = @(
    @('Sample', 1, 'Code', 0x2D0C), @('Sample', 2, 'Seq', 0x2502), @('Sample', 3, 'Blob', 0x1900)
    @('Sample', 4, 'Score', 0x1104), @('Sample', 5, 'Label', 0x1F40), @('Sample', 6, 'Count', 0x1502)
    @($GoodTableName, 1, 'Code', 0x2D0C), @('Unrelated', 1, 'Code', 0x2D0C), @('Empty', 1, 'Code', 0x2D0C)
  )
  $Strings = $Names + @('Code', 'Seq', 'Blob', 'Score', 'Label', 'Count', 'alpha', 'beta', 'gamma', ('Caf' + [char]233), 'last', 'okay')
  $Catalog = New-TestMsiTableDataCatalog -Names $Names -ColumnRows $ColumnRows -Strings $Strings -Width $Width
  $Ids = $Catalog.Ids

  # Three rows, stored as six adjacent column vectors. Numeric zero on disk represents NULL.
  $Vectors = @(
    @{ Width = $Width; Values = @($Ids['alpha'], $Ids['beta'], $Ids['gamma']) }
    @{ Width = 2; Values = @(32761, 32768, 32779) }
    @{ Width = 2; Values = @($BinaryMarker, 0, 0) }
    @{ Width = 4; Values = @(1, [uint32]::MaxValue, 0) }
    @{ Width = $Width; Values = @($Ids[('Caf' + [char]233)], 0, $Ids['last']) }
    @{ Width = 2; Values = @(1, 0, 65535) }
  )
  $Sample = [byte[]]::new(3 * (2 * $Width + 10))
  $At = 0
  foreach ($Vector in $Vectors) {
    foreach ($Value in $Vector.Values) {
      Set-TestMsiTableDataUInt $Sample $At $Value $Vector.Width
      $At += $Vector.Width
    }
  }
  $Good = [byte[]]::new($Width)
  Set-TestMsiTableDataUInt $Good 0 $Ids['okay'] $Width

  $Entries = @(
    @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
    @{ Name = '_StringPool'; Start = 0; Data = $Catalog.Pool }
    @{ Name = '_StringData'; Start = 2; Data = $Catalog.StringData }
    @{ Name = '_Tables'; Start = 4; Data = $Catalog.Tables }
    @{ Name = '_Columns'; Start = 5; Data = $Catalog.Columns }
    @{ Name = 'Sample'; Start = 7; Data = $Sample }
    @{ Name = $GoodTableName; Start = 8; Data = $Good }
    @{ Name = 'Sample.alpha.-7'; Start = 7; Size = 4096; NonTable = $true }
    @{ Name = 'Unrelated'; Start = 15; Size = 4096 }
  )
  $Member = New-TestMsiTableDataCompoundMember -Entries $Entries
  [pscustomobject]@{
    Bytes = $Member.Bytes; SampleOffset = 3072 + 7 * 64; SampleSizeOffset = $Member.SizeOffsets['Sample']
    SampleLength = $Sample.Length; ColumnsSizeOffset = $Member.SizeOffsets['_Columns']; ColumnsLength = $Catalog.Columns.Length
    RegularStreamsOffset = $Member.RegularStreamsOffset
  }
}

function New-TestMsiTableDataCompoundMember ([hashtable[]]$Entries) {
  # CFB v3: FAT, three directory sectors, miniFAT, two mini-stream sectors, two regular streams.
  $Bytes = [byte[]]::new(24 * 512)
  [Convert]::FromHexString('D0CF11E0A1B11AE1').CopyTo($Bytes, 0)
  [Convert]::FromHexString('3E000300FEFF09000600').CopyTo($Bytes, 24)
  $End = [uint32]4294967294
  $Free = [uint32]::MaxValue
  $Header = @{ 44 = 1; 48 = 1; 56 = 4096; 60 = 4; 64 = 1; 68 = $End; 76 = 0 }
  foreach ($Field in $Header.GetEnumerator()) { Set-TestMsiTableDataUInt $Bytes $Field.Key $Field.Value 4 }
  [Array]::Fill[byte]($Bytes, 255, 80, 944)
  Set-TestMsiTableDataUInt $Bytes 512 4294967293 4
  foreach ($Chain in @(@(1, 2, 3), @(4), @(5, 6), @(7..14), @(15..22))) {
    for ($i = 0; $i -lt $Chain.Count; $i++) {
      Set-TestMsiTableDataUInt $Bytes (512 + $Chain[$i] * 4) ($i + 1 -eq $Chain.Count ? $End : $Chain[$i + 1]) 4
    }
  }

  [Array]::Fill[byte]($Bytes, 255, 2560, 512)
  $SizeOffsets = @{}
  $DirectoryOffset = 1024
  $RootClsidOffset = $DirectoryOffset + 80
  for ($i = 0; $i -lt $Entries.Count; $i++) {
    $Entry = $Entries[$i]
    $At = $DirectoryOffset + 128 * $i
    if ($i -eq 0) { $Encoded = $Entry.Name; $Bytes[$At + 66] = 5 }
    else {
      $Encoded = if ($Entry.LiteralName) { $Entry.Name } else { ConvertTo-TestMsiTableDataStreamName $Entry.Name (!$Entry.NonTable) }
      $Bytes[$At + 66] = 2
    }
    [Text.Encoding]::Unicode.GetBytes($Encoded).CopyTo($Bytes, $At)
    Set-TestMsiTableDataUInt $Bytes ($At + 64) (2 * ($Encoded.Length + 1)) 2
    Set-TestMsiTableDataUInt $Bytes ($At + 68) $Free 4
    Set-TestMsiTableDataUInt $Bytes ($At + 72) ($i -eq 0 -or $i + 1 -eq $Entries.Count ? $Free : $i + 1) 4
    Set-TestMsiTableDataUInt $Bytes ($At + 76) ($i -eq 0 ? 1 : $Free) 4
    Set-TestMsiTableDataUInt $Bytes ($At + 116) $Entry.Start 4
    Set-TestMsiTableDataUInt $Bytes ($At + 120) ($Entry.ContainsKey('Data') ? $Entry.Data.Length : $Entry.Size) 4
    $SizeOffsets[$Entry.Name] = $At + 120
    if (!$Entry.ContainsKey('Data')) { continue }
    $Entry.Data.CopyTo($Bytes, 3072 + $Entry.Start * 64)
    $Slots = [int][Math]::Ceiling($Entry.Data.Length / 64)
    for ($j = 0; $j -lt $Slots; $j++) {
      $Slot = $Entry.Start + $j
      Set-TestMsiTableDataUInt $Bytes (2560 + 4 * $Slot) ($j + 1 -eq $Slots ? $End : $Slot + 1) 4
    }
  }
  ([guid]'000c1084-0000-0000-c000-000000000046').ToByteArray().CopyTo($Bytes, $RootClsidOffset)
  [Array]::Fill[byte]($Bytes, 0xA5, 4096, $Bytes.Length - 4096)
  [pscustomobject]@{
    Bytes = $Bytes; SizeOffsets = $SizeOffsets; RootClsidOffset = $RootClsidOffset; RegularStreamsOffset = 4096
  }
}

function Initialize-TestMsiTableDataGuard {
  if ('Dumplings.Tests.MsiTableDataReadGuard' -as [type]) { return }
  Add-Type -TypeDefinition @'
using System;
using System.IO;
namespace Dumplings.Tests
{
    public sealed class MsiTableDataReadGuard : Stream
    {
        private readonly MemoryStream inner;
        private readonly long start;
        private readonly long end;
        public long BytesRead { get; private set; }
        public MsiTableDataReadGuard(byte[] bytes, long start, long end)
        {
            inner = new MemoryStream(bytes, false);
            this.start = start;
            this.end = end;
        }
        public override bool CanRead => inner.CanRead;
        public override bool CanSeek => inner.CanSeek;
        public override bool CanWrite => false;
        public override long Length => inner.Length;
        public override long Position { get => inner.Position; set => inner.Position = value; }
        public override long Seek(long offset, SeekOrigin origin) => inner.Seek(offset, origin);
        public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));
        public override int Read(Span<byte> buffer)
        {
            if (Position < start || buffer.Length > end - Position)
                throw new InvalidOperationException("Read outside the allowed MSI fixture range.");
            int count = inner.Read(buffer.Slice(0, Math.Min(buffer.Length, 19)));
            BytesRead += count;
            return count;
        }
        public override void Flush() => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        protected override void Dispose(bool disposing)
        {
            if (disposing) inner.Dispose();
            base.Dispose(disposing);
        }
    }
}
'@
}
