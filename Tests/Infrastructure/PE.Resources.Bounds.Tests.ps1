# SPDX-License-Identifier: Apache-2.0

Describe 'PE resource directory bounds' -Tag Unit {
  BeforeAll {
    $Toolkit = Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit'
    Import-Module (Join-Path $Toolkit 'Libraries/Infrastructure/Runtime.psm1') -ErrorAction Stop
    Import-InstallerInfrastructure

    function Set-ResourceUInt16 ([byte[]]$Bytes, [int]$Offset, [uint16]$Value) {
      [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset)
    }

    function Set-ResourceUInt32 ([byte[]]$Bytes, [int]$Offset, [uint32]$Value) {
      [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset)
    }

    function Assert-ResourceError ([scriptblock]$Action, [type]$ExceptionType, [string]$Message) {
      $Failure = $Action | Should -Throw -ExpectedMessage $Message -PassThru
      $Failure.Exception.InnerException.GetType().FullName | Should -BeExactly $ExceptionType.FullName
    }

    function New-ResourceLayout ([long]$Offset, [uint32]$Size) {
      $Layout = [Dumplings.InstallerInfrastructure.PeLayoutData]::new()
      $Layout.ResourceRva = 0x1000
      $Layout.ResourceOffset = $Offset
      $Layout.ResourceSize = $Size
      $Layout.Sections.Add([Dumplings.InstallerInfrastructure.PeSectionData]@{
          Name = '.rsrc'; VirtualAddress = 0x1000; VirtualSize = $Size; RawOffset = $Offset; RawSize = $Size
        })
      $Layout.Sections.Add([Dumplings.InstallerInfrastructure.PeSectionData]@{
          Name = '.data'; VirtualAddress = 0x2000; VirtualSize = 56; RawOffset = 200; RawSize = 56
        })
      $Layout
    }
  }

  BeforeEach {
    $Base = 32
    $Bytes = [byte[]]::new(256)
    $Layout = New-ResourceLayout $Base 100

    # Type 10 -> named Test directory -> language 1033 -> one data entry.
    Set-ResourceUInt16 $Bytes ($Base + 14) 1
    Set-ResourceUInt32 $Bytes ($Base + 16) 10
    Set-ResourceUInt32 $Bytes ($Base + 20) (0x80000000u -bor 24)
    Set-ResourceUInt16 $Bytes ($Base + 24 + 12) 1
    Set-ResourceUInt32 $Bytes ($Base + 40) (0x80000000u -bor 72)
    Set-ResourceUInt32 $Bytes ($Base + 44) (0x80000000u -bor 48)
    Set-ResourceUInt16 $Bytes ($Base + 48 + 14) 1
    Set-ResourceUInt32 $Bytes ($Base + 64) 1033
    Set-ResourceUInt32 $Bytes ($Base + 68) 84
    Set-ResourceUInt16 $Bytes ($Base + 72) 4
    [Text.Encoding]::Unicode.GetBytes('Test').CopyTo($Bytes, $Base + 74)
    Set-ResourceUInt32 $Bytes ($Base + 84) 0x2010
    Set-ResourceUInt32 $Bytes ($Base + 88) 4
    Set-ResourceUInt32 $Bytes ($Base + 92) 1200
  }

  It 'accepts a data entry ending at the table boundary and a payload RVA in another section' {
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    $Stream.Position = 7
    try {
      $Resources = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($Stream, $Layout, 1, $true)
      $Resources | Should -HaveCount 1
      $Resources[0].TypeId | Should -Be 10
      $Resources[0].Name | Should -BeExactly 'Test'
      $Resources[0].LanguageId | Should -Be 1033
      $Resources[0].CodePage | Should -Be 1200
      $Resources[0].Offset | Should -Be 216
      $Resources[0].Size | Should -Be 4
      $Stream.Position | Should -Be 7
    } finally { $Stream.Dispose() }
  }

  It 'rejects <Case> outside ResourceSize even when the bytes still fit in the file' -ForEach @(
    @{ Case = 'a root directory header'; Size = 15; ErrorText = 'directory header' }
    @{ Case = 'a directory entry table'; Size = 23; ErrorText = 'directory entries' }
    @{ Case = 'a child directory header'; Size = 39; ErrorText = 'directory header' }
    @{ Case = 'a resource name length'; Size = 73; ErrorText = 'name length' }
    @{ Case = 'resource name characters'; Size = 81; ErrorText = 'name characters' }
    @{ Case = 'a leaf data entry'; Size = 99; ErrorText = 'data entry' }
  ) {
    $Layout.ResourceSize = $Size
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    $Stream.Position = 9
    try {
      Assert-ResourceError { [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($Stream, $Layout, 1, $true) } `
      ([IO.InvalidDataException]) "*$ErrorText*outside*resource table*"
      $Stream.Position | Should -Be 9
    } finally { $Stream.Dispose() }
  }

  It 'checks the physical file bound when the declared resource table extends beyond it' {
    $Stream = [IO.MemoryStream]::new($Bytes, 0, ($Base + 99), $false)
    try {
      Assert-ResourceError { [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($Stream, $Layout, 1, $true) } `
      ([IO.InvalidDataException]) '*data entry*outside*resource table*'
    } finally { $Stream.Dispose() }
  }

  It 'classifies <Case> without emitting an earlier valid leaf' -ForEach @(
    @{ Case = 'a malformed leaf past the cap'; DataEntry = 85; Limit = $false; Message = '*data entry*outside*resource table*' }
    @{ Case = 'a well-formed leaf past the cap'; DataEntry = 84; Limit = $true; Message = '*more than 1 leaf resources*' }
  ) {
    Set-ResourceUInt16 $Bytes ($Base + 48 + 14) 2
    Set-ResourceUInt16 $Bytes ($Base + 24 + 12) 0
    Set-ResourceUInt16 $Bytes ($Base + 24 + 14) 1
    Set-ResourceUInt32 $Bytes ($Base + 40) 1
    Set-ResourceUInt32 $Bytes ($Base + 72) 1036
    Set-ResourceUInt32 $Bytes ($Base + 76) $DataEntry
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    $Seen = [Collections.Generic.List[object]]::new()
    $ExceptionType = if ($Limit) { [Dumplings.InstallerInfrastructure.PeResourceLimitException] } else { [IO.InvalidDataException] }
    try {
      Assert-ResourceError {
        [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($Stream, $Layout, 1, $true) |
          ForEach-Object { $Seen.Add($_) }
      } $ExceptionType $Message
      $Seen | Should -HaveCount 0
    } finally { $Stream.Dispose() }
  }

  It 'classifies <Case> above the reader cap' -ForEach @(
    @{ Case = 'a complete name'; Name = $true; Truncated = $false; Message = '*name is too long*' }
    @{ Case = 'a truncated name'; Name = $true; Truncated = $true; Message = '*name characters*outside*resource table*' }
    @{ Case = 'a complete directory table'; Name = $false; Truncated = $false; Message = '*directory contains too many entries*' }
    @{ Case = 'a truncated directory table'; Name = $false; Truncated = $true; Message = '*directory entries*outside*resource table*' }
  ) {
    if ($Name) {
      [Array]::Resize([ref]$Bytes, $Base + 74 + 32769 * 2)
      Set-ResourceUInt16 $Bytes ($Base + 72) 32769
    } else {
      [Array]::Resize([ref]$Bytes, $Base + 16 + 65536 * 8)
      Set-ResourceUInt16 $Bytes ($Base + 12) 32768
      Set-ResourceUInt16 $Bytes ($Base + 14) 32768
    }
    $Layout.ResourceSize = $Bytes.Length - $Base - [int]$Truncated
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    $ExceptionType = if ($Truncated) { [IO.InvalidDataException] } else { [Dumplings.InstallerInfrastructure.PeResourceLimitException] }
    try {
      Assert-ResourceError { [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($Stream, $Layout, 1, $true) } `
        $ExceptionType $Message
    } finally { $Stream.Dispose() }
  }

  It 'bounds visits to repeated directory entries even without any leaves' {
    $TypeCount = 257
    $NameCount = 256
    $NameTable = 16 + 8 * $TypeCount
    $EmptyLanguageTable = $NameTable + 16 + 8 * $NameCount
    $Bytes = [byte[]]::new($EmptyLanguageTable + 16)
    Set-ResourceUInt16 $Bytes 14 $TypeCount
    Set-ResourceUInt16 $Bytes ($NameTable + 14) $NameCount
    for ($Index = 0; $Index -lt $TypeCount; $Index++) {
      Set-ResourceUInt32 $Bytes (16 + $Index * 8) $Index
      Set-ResourceUInt32 $Bytes (20 + $Index * 8) (0x80000000u -bor $NameTable)
    }
    for ($Index = 0; $Index -lt $NameCount; $Index++) {
      Set-ResourceUInt32 $Bytes ($NameTable + 16 + $Index * 8) $Index
      Set-ResourceUInt32 $Bytes ($NameTable + 20 + $Index * 8) (0x80000000u -bor $EmptyLanguageTable)
    }
    $Layout = New-ResourceLayout 0 $Bytes.Length
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    try {
      Assert-ResourceError { [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($Stream, $Layout, 10000, $true) } `
      ([Dumplings.InstallerInfrastructure.PeResourceLimitException]) '*directory entry traversal limit*'
    } finally { $Stream.Dispose() }
  }

  It 'reuses aliased resource names by offset and enforces the cumulative decoded-name budget' {
    # 1. 2,000 named entries all aliasing the same 8,000-char UTF-16 name (16M logical chars, 8K unique) succeed via offset cache.
    $AliasCount = 2000
    $AliasNameChars = 8000
    $EmptyChild = 16 + 8 * $AliasCount
    $NameOffset = $EmptyChild + 16
    $AliasBuf = [byte[]]::new($NameOffset + 2 + $AliasNameChars * 2)
    Set-ResourceUInt16 $AliasBuf 12 $AliasCount
    for ($i = 0; $i -lt $AliasCount; $i++) {
      Set-ResourceUInt32 $AliasBuf (16 + $i * 8) (0x80000000u -bor [uint32]$NameOffset)
      Set-ResourceUInt32 $AliasBuf (20 + $i * 8) (0x80000000u -bor [uint32]$EmptyChild)
    }
    Set-ResourceUInt16 $AliasBuf $NameOffset $AliasNameChars
    [Text.Encoding]::Unicode.GetBytes('A' * $AliasNameChars).CopyTo($AliasBuf, $NameOffset + 2)
    $AliasLayout = New-ResourceLayout 0 $AliasBuf.Length
    $AliasStream = [IO.MemoryStream]::new($AliasBuf, $false)
    try {
      $Res = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($AliasStream, $AliasLayout, 10000, $true)
      $Res | Should -HaveCount 0
    } finally { $AliasStream.Dispose() }

    # 2. 40 distinct 30,000-char UTF-16 names (1.2M unique chars > 1M budget) fail with decoded name budget error.
    $DistinctCount = 40
    $DistinctChars = 30000
    $EntryStride = 2 + $DistinctChars * 2
    $EmptyChild2 = 16 + 8 * $DistinctCount
    $NamesBase = $EmptyChild2 + 16
    $DistinctBuf = [byte[]]::new($NamesBase + $DistinctCount * $EntryStride)
    Set-ResourceUInt16 $DistinctBuf 12 $DistinctCount
    for ($i = 0; $i -lt $DistinctCount; $i++) {
      $ThisNameOff = $NamesBase + $i * $EntryStride
      Set-ResourceUInt32 $DistinctBuf (16 + $i * 8) (0x80000000u -bor [uint32]$ThisNameOff)
      Set-ResourceUInt32 $DistinctBuf (20 + $i * 8) (0x80000000u -bor [uint32]$EmptyChild2)
      Set-ResourceUInt16 $DistinctBuf $ThisNameOff $DistinctChars
    }
    $DistinctLayout = New-ResourceLayout 0 $DistinctBuf.Length
    $DistinctStream = [IO.MemoryStream]::new($DistinctBuf, $false)
    try {
      Assert-ResourceError { [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($DistinctStream, $DistinctLayout, 10000, $true) } `
      ([Dumplings.InstallerInfrastructure.PeResourceLimitException]) '*decoded name budget*'
    } finally { $DistinctStream.Dispose() }
  }
}
