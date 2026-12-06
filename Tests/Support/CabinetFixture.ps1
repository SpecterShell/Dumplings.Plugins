# SPDX-License-Identifier: MIT

function Get-TestCabinetChecksum ([byte[]]$Data) {
  [uint32]$Checksum = 0
  $At = 0
  for (; $At + 4 -le $Data.Length; $At += 4) {
    $Checksum = $Checksum -bxor [BitConverter]::ToUInt32($Data, $At)
  }
  [uint32]$Tail = 0
  for (; $At -lt $Data.Length; $At++) { $Tail = ($Tail -shl 8) -bor $Data[$At] }
  return ($Checksum -bxor $Tail)
}

function New-TestCabinet (
  [hashtable[]]$Folders,
  [hashtable[]]$Files,
  [byte[]]$HeaderReserve = @(),
  [byte[]]$FolderReserve = @(),
  [byte[]]$DataReserve = @()
) {
  $Memory = [IO.MemoryStream]::new()
  $Writer = [IO.BinaryWriter]::new($Memory)
  try {
    $Writer.Write([Text.Encoding]::ASCII.GetBytes('MSCF'))
    $Writer.Write([byte[]]::new(20))
    $Writer.Write([byte]3)
    $Writer.Write([byte]1)
    $Writer.Write([uint16]$Folders.Count)
    $Writer.Write([uint16]$Files.Count)
    $HasReserve = $HeaderReserve.Length -or $FolderReserve.Length -or $DataReserve.Length
    $Writer.Write([uint16]($HasReserve ? 4 : 0))
    $Writer.Write([uint16]73)
    $Writer.Write([uint16]0)
    if ($HasReserve) {
      $Writer.Write([uint16]$HeaderReserve.Length)
      $Writer.Write([byte]$FolderReserve.Length)
      $Writer.Write([byte]$DataReserve.Length)
      $Writer.Write($HeaderReserve)
    }
    $FolderOffsets = [Collections.Generic.List[int]]::new()
    foreach ($Folder in $Folders) {
      $FolderOffsets.Add([int]$Memory.Position)
      $Writer.Write([uint32]0) # The CFDATA offset is patched after writing the file table.
      $Writer.Write([uint16]$Folder.Blocks.Count)
      $Writer.Write([uint16]$Folder.Compression)
      $Writer.Write($FolderReserve)
    }
    $FilesOffset = $Memory.Position
    $FileOffsets = [Collections.Generic.List[int]]::new()
    foreach ($File in $Files) {
      $FileOffsets.Add([int]$Memory.Position)
      $Writer.Write([uint32]$File.Length)
      $Writer.Write([uint32]$File.Offset)
      $Writer.Write([uint16]$File.Folder)
      $Writer.Write([uint16]0x5821)
      $Writer.Write([uint16]0)
      $Writer.Write([uint16]($File.Utf8 ? 0xA0 : 0x20))
      $Encoding = $File.Utf8 ? [Text.Encoding]::UTF8 : [Text.Encoding]::ASCII
      $NameBytes = $File.ContainsKey('NameBytes') ? [byte[]]$File.NameBytes : $Encoding.GetBytes($File.Name)
      $Writer.Write($NameBytes)
      $Writer.Write([byte]0)
    }
    $BlockOffsets = [Collections.Generic.List[int[]]]::new()
    for ($i = 0; $i -lt $Folders.Count; $i++) {
      $At = $Memory.Position
      $Memory.Position = $FolderOffsets[$i]
      $Writer.Write([uint32]$At)
      $Memory.Position = $At
      $Offsets = [Collections.Generic.List[int]]::new()
      foreach ($Block in $Folders[$i].Blocks) {
        $Offsets.Add([int]$Memory.Position)
        $Header = [byte[]]([BitConverter]::GetBytes([uint16]$Block.Data.Length) +
          [BitConverter]::GetBytes([uint16]$Block.ExpandedLength) + $DataReserve)
        $Checksum = (Get-TestCabinetChecksum $Block.Data) -bxor (Get-TestCabinetChecksum $Header)
        $Writer.Write([uint32]($Block.NoChecksum ? 0 : $Checksum))
        $Writer.Write($Header)
        $Writer.Write([byte[]]$Block.Data)
      }
      $BlockOffsets.Add($Offsets.ToArray())
    }
    $Memory.Position = 8
    $Writer.Write([uint32]$Memory.Length)
    $Memory.Position = 16
    $Writer.Write([uint32]$FilesOffset)
    [pscustomobject]@{
      Bytes         = $Memory.ToArray()
      FileOffsets   = $FileOffsets.ToArray()
      FolderOffsets = $FolderOffsets.ToArray()
      BlockOffsets  = $BlockOffsets.ToArray()
    }
  } finally {
    $Writer.Dispose()
    $Memory.Dispose()
  }
}

function Add-TestCabinetBits ([Collections.Generic.List[byte]]$Bits, [int]$Value, [int]$Count, [switch]$Huffman) {
  for ($i = 0; $i -lt $Count; $i++) {
    $Shift = $Huffman ? ($Count - 1 - $i) : $i
    $Bits.Add([byte](($Value -shr $Shift) -band 1))
  }
}

function Add-TestCabinetFixedSymbol ([Collections.Generic.List[byte]]$Bits, [int]$Symbol) {
  if ($Symbol -lt 144) { Add-TestCabinetBits $Bits (0x30 + $Symbol) 8 -Huffman }
  elseif ($Symbol -lt 256) { Add-TestCabinetBits $Bits (0x190 + $Symbol - 144) 9 -Huffman }
  elseif ($Symbol -lt 280) { Add-TestCabinetBits $Bits ($Symbol - 256) 7 -Huffman }
  else { Add-TestCabinetBits $Bits (0xC0 + $Symbol - 280) 8 -Huffman }
}

function New-TestCabinetFixedBlock ([int]$LongCopies, [switch]$ShortCopy, [byte[]]$Literals = @(), [switch]$MissingEnd) {
  $Bits = [Collections.Generic.List[byte]]::new()
  Add-TestCabinetBits $Bits 3 3 # BFINAL followed by fixed-Huffman BTYPE.
  for ($i = 0; $i -lt $LongCopies; $i++) {
    Add-TestCabinetFixedSymbol $Bits 285 # 258 bytes.
    Add-TestCabinetBits $Bits 29 5 -Huffman
    Add-TestCabinetBits $Bits 8191 13 # Distance 32768.
  }
  if ($ShortCopy) {
    Add-TestCabinetFixedSymbol $Bits 273
    Add-TestCabinetBits $Bits 2 3 # 37 bytes.
    Add-TestCabinetBits $Bits 29 5 -Huffman
    Add-TestCabinetBits $Bits 8191 13
  }
  foreach ($Byte in $Literals) { Add-TestCabinetFixedSymbol $Bits $Byte }
  Add-TestCabinetFixedSymbol $Bits 256
  $Length = [int][Math]::Ceiling($Bits.Count / 8)
  if ($MissingEnd) { $Length-- } # For the three-literal fixture, only the end symbol is truncated.
  $Bytes = [byte[]]::new($Length + 2)
  $Bytes[0] = 0x43
  $Bytes[1] = 0x4B
  for ($i = 0; $i -lt [Math]::Min($Length * 8, $Bits.Count); $i++) {
    $At = 2 + ($i -shr 3)
    $Bytes[$At] = $Bytes[$At] -bor ($Bits[$i] -shl ($i -band 7))
  }
  return , $Bytes
}

function New-TestCabinetWithMsZipHistory {
  $Seed = [byte[]]::new(32768)
  [Random]::new(8241).NextBytes($Seed)
  $Seed[32766] = 0x58
  $Seed[32767] = 0x59
  # The first raw block is stored; the following blocks reference preceding CFDATA at distance 32768.
  $First = [byte[]]([Convert]::FromHexString('434B010080FF7F') + $Seed)
  $Second = New-TestCabinetFixedBlock -LongCopies 127 -Literals ([byte[]]@(0x58, 0x59))
  $Third = New-TestCabinetFixedBlock -ShortCopy
  $Payload = [byte[]]::new(2 * $Seed.Length + 37)
  $Seed.CopyTo($Payload, 0)
  $Seed.CopyTo($Payload, $Seed.Length)
  [Array]::Copy($Seed, 0, $Payload, 2 * $Seed.Length, 37)
  $Prefix = 32763
  $Cabinet = New-TestCabinet -Folders @(@{
      Compression = 1; Blocks = @(
        @{ Data = $First; ExpandedLength = 32768 }
        @{ Data = $Second; ExpandedLength = 32768 }
        @{ Data = $Third; ExpandedLength = 37 }
      )
    }) -Files @(
    @{ Name = 'prefix.bin'; Length = $Prefix; Offset = 0; Folder = 0 }
    @{ Name = 'spanning.bin'; Length = $Payload.Length - $Prefix; Offset = $Prefix; Folder = 0 }
  )
  [pscustomobject]@{ Cabinet = $Cabinet; Payload = $Payload; PrefixLength = $Prefix }
}
