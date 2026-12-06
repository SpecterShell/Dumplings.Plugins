# SPDX-License-Identifier: MIT

function New-TestPeVersionBlock {
  param([string]$Key, [uint16]$Type, [byte[]]$Value = @(), [object[]]$Children = @())
  $Stream = [IO.MemoryStream]::new()
  $Writer = [IO.BinaryWriter]::new($Stream, [Text.Encoding]::Unicode, $true)
  try {
    $Writer.Write([uint16]0)
    $Writer.Write([uint16]($Type -eq 1 ? $Value.Length / 2 : $Value.Length))
    $Writer.Write($Type)
    $Writer.Write([Text.Encoding]::Unicode.GetBytes($Key + [char]0))
    while ($Stream.Position % 4) { $Writer.Write([byte]0) }
    $Writer.Write($Value)
    foreach ($Child in $Children) {
      while ($Stream.Position % 4) { $Writer.Write([byte]0) }
      $Writer.Write([byte[]]$Child)
    }
    $Length = $Stream.Length
    $Stream.Position = 0
    $Writer.Write([uint16]$Length)
    return , $Stream.ToArray()
  } finally { $Writer.Dispose(); $Stream.Dispose() }
}

function New-TestPartialPe {
  <#
  .SYNOPSIS
    Build a minimal PE32+ image with version, manifest and unrelated resource data.
  #>
  param([int]$UnrelatedBytes = 256KB)
  $Strings = @(
    foreach ($Pair in ([ordered]@{ CompanyName = 'Fixture Vendor'; FileDescription = 'Partial read fixture'; FileVersion = '1.2.3.4'; ProductName = 'Fixture Product'; ProductVersion = '1.2.3' }).GetEnumerator()) {
      , (New-TestPeVersionBlock $Pair.Key 1 ([Text.Encoding]::Unicode.GetBytes($Pair.Value + [char]0)))
    }
  )
  $Table = New-TestPeVersionBlock '040904b0' 1 -Children $Strings
  $StringInfo = New-TestPeVersionBlock 'StringFileInfo' 1 -Children @(, $Table)
  $Fixed = [byte[]]::new(52)
  [BitConverter]::GetBytes(0xFEEF04BDu).CopyTo($Fixed, 0)
  [BitConverter]::GetBytes(0x00010000u).CopyTo($Fixed, 4)
  [BitConverter]::GetBytes(0x00010002u).CopyTo($Fixed, 8)
  [BitConverter]::GetBytes(0x00030004u).CopyTo($Fixed, 12)
  [BitConverter]::GetBytes(0x00010002u).CopyTo($Fixed, 16)
  [BitConverter]::GetBytes(0x00030000u).CopyTo($Fixed, 20)
  [BitConverter]::GetBytes(0x3fu).CopyTo($Fixed, 24)
  [BitConverter]::GetBytes(0x00040004u).CopyTo($Fixed, 32)
  [BitConverter]::GetBytes(1u).CopyTo($Fixed, 36)
  $Version = New-TestPeVersionBlock 'VS_VERSION_INFO' 0 $Fixed -Children @(, $StringInfo)
  $Manifest = [Text.Encoding]::UTF8.GetBytes('<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0"><trustInfo xmlns="urn:schemas-microsoft-com:asm.v3"><security><requestedPrivileges><requestedExecutionLevel level="asInvoker" uiAccess="false"/></requestedPrivileges></security></trustInfo></assembly>')
  # Three resource types, each with one name and language. All metadata and
  # selected payloads precede the unrelated RCDATA bytes in the same section.
  $VersionOffset = 232
  $ManifestOffset = ($VersionOffset + $Version.Length + 3) -band -4
  $UnrelatedOffset = ($ManifestOffset + $Manifest.Length + 3) -band -4
  $ResourceSize = $UnrelatedOffset + $UnrelatedBytes
  $RawSize = ($ResourceSize + 511) -band -512
  $Bytes = [byte[]]::new(512 + $RawSize)
  function Set-U16([int]$Offset, [uint16]$Value) { [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset) }
  function Set-U32([int]$Offset, [uint32]$Value) { [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset) }
  $Bytes[0] = 0x4d; $Bytes[1] = 0x5a
  Set-U32 0x3c 0x80
  [Text.Encoding]::ASCII.GetBytes("PE`0`0").CopyTo($Bytes, 0x80)
  Set-U16 0x84 0x8664; Set-U16 0x86 1
  Set-U16 0x94 240; Set-U16 0x96 0x22
  $Optional = 0x98
  Set-U16 $Optional 0x20b
  [BitConverter]::GetBytes(0x140000000UL).CopyTo($Bytes, $Optional + 24)
  Set-U32 ($Optional + 32) 4096; Set-U32 ($Optional + 36) 512
  Set-U16 ($Optional + 40) 6; Set-U16 ($Optional + 48) 6
  Set-U32 ($Optional + 56) (($ResourceSize + 8191) -band -4096)
  Set-U32 ($Optional + 60) 512; Set-U16 ($Optional + 68) 2
  Set-U32 ($Optional + 108) 16
  Set-U32 ($Optional + 112 + 16) 0x1000; Set-U32 ($Optional + 112 + 20) $ResourceSize
  $Section = $Optional + 240
  [Text.Encoding]::ASCII.GetBytes('.rsrc').CopyTo($Bytes, $Section)
  Set-U32 ($Section + 8) $ResourceSize; Set-U32 ($Section + 12) 0x1000
  Set-U32 ($Section + 16) $RawSize; Set-U32 ($Section + 20) 512
  Set-U32 ($Section + 36) 0x40000040
  Set-U16 (512 + 14) 3
  $Index = 0
  foreach ($Resource in @(
      @{ Type = 10; Offset = $UnrelatedOffset; Length = $UnrelatedBytes }
      @{ Type = 16; Offset = $VersionOffset; Length = $Version.Length }
      @{ Type = 24; Offset = $ManifestOffset; Length = $Manifest.Length }
    )) {
    $TypeDirectory = 40 + $Index * 48
    $LanguageDirectory = $TypeDirectory + 24
    $DataEntry = 184 + $Index * 16
    Set-U32 (512 + 16 + $Index * 8) $Resource.Type
    Set-U32 (512 + 20 + $Index * 8) (0x80000000u -bor $TypeDirectory)
    Set-U16 (512 + $TypeDirectory + 14) 1
    Set-U32 (512 + $TypeDirectory + 16) 1
    Set-U32 (512 + $TypeDirectory + 20) (0x80000000u -bor $LanguageDirectory)
    Set-U16 (512 + $LanguageDirectory + 14) 1
    Set-U32 (512 + $LanguageDirectory + 16) 1033
    Set-U32 (512 + $LanguageDirectory + 20) $DataEntry
    Set-U32 (512 + $DataEntry) (0x1000 + $Resource.Offset)
    Set-U32 (512 + $DataEntry + 4) $Resource.Length
    $Index++
  }
  $Version.CopyTo($Bytes, 512 + $VersionOffset)
  $Manifest.CopyTo($Bytes, 512 + $ManifestOffset)
  [pscustomobject]@{ Bytes = $Bytes; UnrelatedOffset = 512 + $UnrelatedOffset; VersionLength = $Version.Length }
}
