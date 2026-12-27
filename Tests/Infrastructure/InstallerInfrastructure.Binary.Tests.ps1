. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\InstallerInfrastructureTestSetup.ps1')

Describe 'Find-BinaryPattern' {
  It 'finds overlapping matches and honors match limits' {
    $Bytes = [Text.Encoding]::ASCII.GetBytes('AAAAA')
    @(Find-BinaryPattern -Bytes $Bytes -Pattern ([Text.Encoding]::ASCII.GetBytes('AAA'))) | Should -Be @(0, 1, 2)
    @(Find-BinaryPattern -Bytes $Bytes -Pattern ([Text.Encoding]::ASCII.GetBytes('AA')) -Maximum 2) | Should -Be @(0, 1)
  }

  It 'finds a match spanning the scanner chunk boundary and supports reverse order' {
    $Path = Join-Path $Script:TemporaryRoot 'boundary.bin'
    $Bytes = [byte[]]::new(1048584)
    [Text.Encoding]::ASCII.GetBytes('PATTERN').CopyTo($Bytes, 1048573)
    [Text.Encoding]::ASCII.GetBytes('PATTERN').CopyTo($Bytes, 10)
    [IO.File]::WriteAllBytes($Path, $Bytes)
    @(Find-BinaryPattern -Path $Path -Pattern ([Text.Encoding]::ASCII.GetBytes('PATTERN'))) | Should -Be @(10, 1048573)
    @(Find-BinaryPattern -Path $Path -Pattern ([Text.Encoding]::ASCII.GetBytes('PATTERN')) -Reverse) | Should -Be @(1048573, 10)
    @(Find-BinaryPattern -Path $Path -Pattern ([Text.Encoding]::ASCII.GetBytes('PATTERN')) -Reverse -Maximum 1) | Should -Be @(1048573)
  }

  It 'rejects malformed scan ranges' {
    { Find-BinaryPattern -Bytes ([byte[]](1, 2, 3)) -Pattern ([byte[]](1)) -StartOffset 4 } | Should -Throw
  }

  It 'searches caller-owned streams with alignment and restores position' {
    $Stream = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes('----MATCH---MATCH'))
    $Stream.Position = 3
    try {
      @(Find-BinaryPattern -Stream $Stream -Pattern ([Text.Encoding]::ASCII.GetBytes('MATCH')) -Alignment 4) | Should -Be @(4, 12)
      $Stream.Position | Should -Be 3
    } finally { $Stream.Dispose() }
  }
}

Describe 'Bounded binary streams' {
  It 'returns exact decompressed bytes at segment and output boundaries (<Size> bytes)' -ForEach @(
    @{ Size = 0 }, @{ Size = 1 }, @{ Size = 4096 }, @{ Size = 12288 }, @{ Size = 190001 }
  ) {
    $raw = [byte[]]::new($Size)
    [Random]::new(37).NextBytes($raw)
    $source = [IO.MemoryStream]::new()
    try {
      $encoder = [IO.Compression.GZipStream]::new($source, [IO.Compression.CompressionMode]::Compress, $true)
      try { $encoder.Write($raw, 0, $Size) } finally { $encoder.Dispose() }
      $limit = [Math]::Max(1, $Size)
      foreach ($bound in $limit, ($limit + 1)) {
        $source.Position = 0
        $result = Expand-InstallerCompressedStream -Algorithm GZip -Stream $source -AsByteArray -MaximumBytes $bound
        $result.GetType() | Should -Be ([byte[]])
        [Linq.Enumerable]::SequenceEqual($raw, $result) | Should -BeTrue
      }
      if ($Size -gt 1) {
        $source.Position = 0
        { Expand-InstallerCompressedStream -Algorithm GZip -Stream $source -AsByteArray -MaximumBytes ($Size - 1) } | Should -Throw
        $source.Position = 0
        { Expand-InstallerCompressedStream -Algorithm GZip -Stream $source -AsByteArray -MaximumBytes ($Size + 1) -UncompressedSize ($Size + 1) } | Should -Throw
        $source.Position = 0
        { Expand-InstallerCompressedStream -Algorithm GZip -Stream $source -AsByteArray -MaximumBytes $Size -UncompressedSize ($Size - 1) } | Should -Throw
      }
      $source.CanRead | Should -BeTrue
    } finally { $source.Dispose() }
  }

  It 'returns byte arrays without pipeline boxing and restores random-access positions' {
    $Source = [IO.MemoryStream]::new([byte[]](0, 1, 2, 3, 4))
    $Source.Position = 4
    try {
      $Bytes = Read-BinaryBytes -Stream $Source -Offset 1 -Count 3
      $Bytes.GetType() | Should -Be ([byte[]])
      $Bytes | Should -Be ([byte[]](1, 2, 3))
      $Source.Position | Should -Be 4
    } finally { $Source.Dispose() }
  }

  It 'limits a substream and leaves caller-owned streams open' {
    $Source = [IO.MemoryStream]::new([byte[]](0, 1, 2, 3, 4, 5))
    $Range = New-BoundedReadStream -Stream $Source -Offset 2 -Length 3 -LeaveOpen
    try {
      $Output = [byte[]]::new(4)
      $Range.Read($Output, 0, $Output.Length) | Should -Be 3
      $Output[0..2] | Should -Be @(2, 3, 4)
      $Range.ReadByte() | Should -Be -1
    } finally { $Range.Dispose() }
    $Source.CanRead | Should -BeTrue
    $Source.Dispose()
  }

  It 'spills non-seekable nested content to an automatically deleted file' {
    $Raw = [byte[]]::new(32768)
    for ($Index = 0; $Index -lt $Raw.Length; $Index++) { $Raw[$Index] = $Index % 251 }
    $Compressed = [IO.MemoryStream]::new()
    $Encoder = [IO.Compression.GZipStream]::new($Compressed, [IO.Compression.CompressionMode]::Compress, $true)
    $Encoder.Write($Raw, 0, $Raw.Length)
    $Encoder.Dispose()
    $Compressed.Position = 0
    $Decoder = [IO.Compression.GZipStream]::new($Compressed, [IO.Compression.CompressionMode]::Decompress, $true)
    $Context = New-InstallerSeekableStream -SourceStream $Decoder -MaximumBytes 65536 -MemoryThresholdBytes 1024
    $TemporaryPath = $Context.TemporaryPath
    try {
      $Context.Length | Should -Be $Raw.Length
      $TemporaryPath | Should -Not -BeNullOrEmpty
      $TemporaryPath | Should -Exist
    } finally {
      $Context.Dispose()
      $Decoder.Dispose()
      $Compressed.Dispose()
    }
    $TemporaryPath | Should -Not -Exist
  }

  It 'bounds seekable nested content from the caller current position' {
    $Source = [IO.MemoryStream]::new([byte[]](0, 1, 2, 3, 4))
    $Source.Position = 2
    $Context = New-InstallerSeekableStream -SourceStream $Source -MaximumBytes 3
    try {
      $Context.Length | Should -Be 3
      $Context.Stream.ReadByte() | Should -Be 2
    } finally { $Context.Dispose() }
    $Source.CanRead | Should -BeTrue
    $Source.Dispose()
  }

  It 'rejects seekable content that exceeds the spool limit' {
    $Source = [IO.MemoryStream]::new([byte[]](0, 1, 2, 3))
    try { { New-InstallerSeekableStream -SourceStream $Source -MaximumBytes 3 } | Should -Throw }
    finally { $Source.Dispose() }
  }

  It 'computes the standard CRC32 vector and enforces copy limits' {
    $CrcBytes = [Text.Encoding]::ASCII.GetBytes('__123456789__')
    Get-BinaryCrc32 -Bytes $CrcBytes -Offset 2 -Count 9 | Should -Be ([uint32]3421780262)
    Get-BinaryCrc32 -Bytes $CrcBytes | Should -Not -Be ([uint32]3421780262)
    { Get-BinaryCrc32 -Bytes $CrcBytes -Offset 8 -Count 6 } | Should -Throw
    $CrcSource = [IO.MemoryStream]::new([byte[]](1, 2))
    try {
      Get-BinaryCrc32 -Stream $CrcSource -SuffixBytes ([byte[]](3)) | Should -Be (Get-BinaryCrc32 -Bytes ([byte[]](1, 2, 3)))
      $CrcSource.Position | Should -Be 0
    } finally { $CrcSource.Dispose() }
    $Source = [IO.MemoryStream]::new([byte[]](1, 2, 3))
    $Destination = [IO.MemoryStream]::new()
    try { { Copy-BoundedStream -Source $Source -Destination $Destination -MaximumBytes 2 } | Should -Throw }
    finally { $Destination.Dispose(); $Source.Dispose() }
  }

  It 'computes a stream CRC32 and consumed length in one bounded pass' {
    $Source = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes('123456789'))
    $Source.Position = 2
    try {
      $Result = [Dumplings.InstallerInfrastructure.BinaryIO]::Crc32WithLength($Source, $true, 7, [byte[]](0x21))
      $Result.Checksum | Should -Be (Get-BinaryCrc32 -Bytes ([Text.Encoding]::ASCII.GetBytes('3456789!')))
      $Result.Length | Should -Be 8
      $Source.Position | Should -Be 2

      { [Dumplings.InstallerInfrastructure.BinaryIO]::Crc32WithLength($Source, $true, 6, $null) } | Should -Throw
      $Source.Position | Should -Be 2
    } finally { $Source.Dispose() }
  }

  It 'copies and decodes a bounded fixed-XOR stream' {
    $Source = [IO.MemoryStream]::new([byte[]](0xC0, 0xED, 0xE4, 0xE4, 0xE7))
    $Destination = [IO.MemoryStream]::new()
    try {
      Copy-BinaryXorStream -Source $Source -Destination $Destination -Key 0x88 -ExpectedBytes 5 | Should -Be 5
      [Text.Encoding]::ASCII.GetString($Destination.ToArray()) | Should -Be 'Hello'
    } finally {
      $Destination.Dispose()
      $Source.Dispose()
    }
  }
}

Describe 'Read-InstallerHeader' {
  BeforeAll {
    Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Analysis\Libraries\Infrastructure\InstallerAnalyzer.psm1') -Force -ErrorAction Stop
  }

  It 'reads the requested prefix and clamps files larger than Int32.MaxValue' {
    $SmallPath = Join-Path $Script:TemporaryRoot 'header-small.bin'
    [IO.File]::WriteAllBytes($SmallPath, [byte[]](1..16))
    $SmallHeader = InModuleScope InstallerAnalyzer -Parameters @{ File = (Get-Item -LiteralPath $SmallPath) } {
      param ($File)
      Read-InstallerHeader -File $File -Count 8
    }
    $SmallHeader.Length | Should -Be 8
    $SmallHeader[0] | Should -Be 1

    # SetLength creates the over-2GB length without allocating data on NTFS.
    $LargePath = Join-Path $Script:TemporaryRoot 'header-large.bin'
    $Stream = [IO.File]::Open($LargePath, [IO.FileMode]::CreateNew)
    try {
      $Stream.SetLength(([int64][int]::MaxValue + 1024))
      $Stream.Write([byte[]](9, 8, 7, 6), 0, 4)
    } finally {
      $Stream.Dispose()
    }
    $LargeHeader = InModuleScope InstallerAnalyzer -Parameters @{ File = (Get-Item -LiteralPath $LargePath) } {
      param ($File)
      Read-InstallerHeader -File $File -Count 8
    }
    $LargeHeader.Length | Should -Be 8
    $LargeHeader[0] | Should -Be 9
  }
}

Describe 'Hardware-accelerated SIMD and CRC-32 parity' {
  It 'matches scalar IEEE CRC-32 across lengths 0..127, unaligned offsets, and multi-chunk streams' {
    Import-InstallerInfrastructure
    $Backend = [Dumplings.InstallerInfrastructure.BinaryIO]::ActiveCrc32Backend
    $Backend | Should -BeIn @('Pclmulqdq', 'ArmCrc32', 'Scalar')

    $Rng = [Random]::new(20261206)
    $Buffer = [byte[]]::new(9000)
    $Rng.NextBytes($Buffer)

    $Lengths = @(0..127) + @(128, 129, 191, 192, 255, 256, 511, 512, 1025, 4096)
    foreach ($Len in $Lengths) {
      $Off = $Len % 31
      $Hw = [Dumplings.InstallerInfrastructure.BinaryIO]::Crc32($Buffer, $Off, $Len)
      $Scalar = [Dumplings.InstallerInfrastructure.BinaryIO]::Crc32Scalar($Buffer, $Off, $Len)
      $Hw | Should -Be $Scalar -Because "CRC-32 must match scalar at len=$Len off=$Off (backend=$Backend)"
    }

    $PrevBuf = [Dumplings.InstallerInfrastructure.BinaryIO]::DefaultCopyBufferBytes
    $Stream = [IO.MemoryStream]::new($Buffer, $false)
    try {
      [Dumplings.InstallerInfrastructure.BinaryIO]::DefaultCopyBufferBytes = 4096
      $StreamCrc = [Dumplings.InstallerInfrastructure.BinaryIO]::Crc32($Stream, $true, [long]::MaxValue)
      $ExpectedCrc = [Dumplings.InstallerInfrastructure.BinaryIO]::Crc32Scalar($Buffer, 0, $Buffer.Length)
      $StreamCrc | Should -Be $ExpectedCrc
      $Stream.Position | Should -Be 0
    } finally {
      [Dumplings.InstallerInfrastructure.BinaryIO]::DefaultCopyBufferBytes = $PrevBuf
      $Stream.Dispose()
    }
  }

  It 'matches scalar XOR and nibble-swap-XOR across lengths 0..127 and unaligned offsets' {
    Import-InstallerInfrastructure
    $Rng = [Random]::new(20261207)
    $Source = [byte[]]::new(256)
    $Rng.NextBytes($Source)

    foreach ($Len in 0..127) {
      $Off = $Len % 31
      $Key = [byte](($Len * 37 + 13) -band 0xFF)
      $XorHw = [byte[]]$Source.Clone()
      $XorSc = [byte[]]$Source.Clone()
      [Dumplings.InstallerInfrastructure.BinaryIO]::XorInPlace($XorHw, $Off, $Len, $Key)
      [Dumplings.InstallerInfrastructure.BinaryIO]::XorInPlaceScalar($XorSc, $Off, $Len, $Key)
      [Dumplings.InstallerInfrastructure.BinaryIO]::SequenceEqual($XorHw, $XorSc) | Should -BeTrue -Because "XorInPlace len=$Len off=$Off"

      $NibbleHw = [byte[]]$Source.Clone()
      $NibbleSc = [byte[]]$Source.Clone()
      [Dumplings.InstallerInfrastructure.BinaryIO]::NibbleSwapXorInPlace($NibbleHw, $Off, $Len, $Key)
      [Dumplings.InstallerInfrastructure.BinaryIO]::NibbleSwapXorInPlaceScalar($NibbleSc, $Off, $Len, $Key)
      [Dumplings.InstallerInfrastructure.BinaryIO]::SequenceEqual($NibbleHw, $NibbleSc) | Should -BeTrue -Because "NibbleSwapXorInPlace len=$Len off=$Off"
    }
  }

  It 'matches scalar repeating-key nibble-swap-XOR across key sizes and non-zero offsets' {
    Import-InstallerInfrastructure
    $Rng = [Random]::new(20261208)
    $Source = [byte[]]::new(256)
    $Rng.NextBytes($Source)

    foreach ($KeyLen in @(1, 3, 4, 7, 13, 16, 32, 45, 64, 80)) {
      $Key = [byte[]]::new($KeyLen)
      $Rng.NextBytes($Key)
      foreach ($Len in @(0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 137)) {
        $KeyOff = $Len + 5
        $Actual = [byte[]]$Source.Clone()
        $Expected = [byte[]]$Source.Clone()
        [Dumplings.InstallerInfrastructure.BinaryIO]::NibbleSwapXorRepeatingKeyInPlace($Actual, 3, $Len, $Key, $KeyOff)
        for ($i = 0; $i -lt $Len; $i++) {
          $v = $Expected[3 + $i]
          $k = $Key[($KeyOff + $i) % $KeyLen]
          $Expected[3 + $i] = [byte](((($v -shl 4) -bor ($v -shr 4)) -band 0xFF) -bxor $k)
        }
        [Dumplings.InstallerInfrastructure.BinaryIO]::SequenceEqual($Actual, $Expected) | Should -BeTrue -Because "KeyLen=$KeyLen Len=$Len"
      }
    }
  }

  It 'scans multi-pattern streams with SearchValues across chunk boundaries and restores position' {
    Import-InstallerInfrastructure
    $Raw = [byte[]]::new(9000)
    for ($i = 0; $i -lt $Raw.Length; $i++) { $Raw[$i] = [byte](($i % 200) + 1) }
    $Needle = [Text.Encoding]::ASCII.GetBytes('NEEDLE_BOUNDARY')
    [Array]::Copy($Needle, 0, $Raw, 4092, $Needle.Length)

    $PrevChunk = [Dumplings.InstallerInfrastructure.PatternSearch]::DefaultChunkSize
    $Stream = [IO.MemoryStream]::new($Raw, $false)
    $Stream.Position = 7
    try {
      [Dumplings.InstallerInfrastructure.PatternSearch]::DefaultChunkSize = 4096
      $Patterns = [byte[][]]@(
        [Text.Encoding]::ASCII.GetBytes('ABSENT_ONE'),
        $Needle,
        [Text.Encoding]::ASCII.GetBytes('NEEDLE_OTHER')
      )
      [Dumplings.InstallerInfrastructure.PatternSearch]::ContainsAnyStream($Stream, $Patterns, 0, 0, $true) | Should -BeTrue
      $Stream.Position | Should -Be 7

      $Misses = [byte[][]]@(
        [Text.Encoding]::ASCII.GetBytes('ABSENT_ONE'),
        [Text.Encoding]::ASCII.GetBytes('ABSENT_TWO')
      )
      [Dumplings.InstallerInfrastructure.PatternSearch]::ContainsAnyStream($Stream, $Misses, 0, 0, $true) | Should -BeFalse
      $Stream.Position | Should -Be 7
    } finally {
      [Dumplings.InstallerInfrastructure.PatternSearch]::DefaultChunkSize = $PrevChunk
      $Stream.Dispose()
    }
  }

  It 'parses bounded XML from path, stream, bytes, content, and reader while prohibiting DTDs and preserving encodings' {
    $Utf16Xml = '<?xml version="1.0" encoding="utf-16"?><Root Name="Utf16Ok" />'
    $Utf16Bytes = [Text.Encoding]::Unicode.GetPreamble() + [Text.Encoding]::Unicode.GetBytes($Utf16Xml)
    $Utf16Path = Join-Path $TestDrive 'utf16.xml'
    [IO.File]::WriteAllBytes($Utf16Path, $Utf16Bytes)

    (Read-InstallerXmlDocument -Path $Utf16Path).DocumentElement.GetAttribute('Name') | Should -BeExactly 'Utf16Ok'
    (Read-InstallerXmlDocument -Bytes $Utf16Bytes).DocumentElement.GetAttribute('Name') | Should -BeExactly 'Utf16Ok'

    $Stream = [IO.MemoryStream]::new($Utf16Bytes, $false)
    try {
      (Read-InstallerXmlDocument -Stream $Stream).DocumentElement.GetAttribute('Name') | Should -BeExactly 'Utf16Ok'
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }

    $BomString = ([char]0xFEFF) + '<Root Name="BomOk" />'
    (ConvertFrom-InstallerXml -Content $BomString).DocumentElement.GetAttribute('Name') | Should -BeExactly 'BomOk'

    $DtdXml = '<!DOCTYPE Root [<!ENTITY a "x">]><Root Name="Dtd" />'
    { ConvertFrom-InstallerXml -Content $DtdXml } | Should -Throw '*DTD*'
    (ConvertFrom-InstallerXml -Content $DtdXml -IgnoreDtd).DocumentElement.GetAttribute('Name') | Should -BeExactly 'Dtd'

    { Read-InstallerXmlDocument -Path $Utf16Path -MaximumBytes 16 } | Should -Throw '*size limit*'
    { Read-InstallerXmlDocument -Bytes $Utf16Bytes -MaximumBytes 16 } | Should -Throw '*size limit*'
    { ConvertFrom-InstallerXml -Content '<Root Name="TooLong" />' -MaximumCharacters 8 } | Should -Throw '*size limit*'

    $BigStream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes('<Root>' + ('x' * 1024) + '</Root>'), $false)
    try {
      { Read-InstallerXmlDocument -Stream $BigStream -MaximumBytes 64 } | Should -Throw '*size limit*'
    } finally { $BigStream.Dispose() }
  }

  It 'locates multiple patterns in a single pass across chunk boundaries and restores stream position via Find-FirstBinaryPattern' {
    Import-InstallerInfrastructure
    $Raw = [byte[]]::new(10000)
    for ($i = 0; $i -lt $Raw.Length; $i++) { $Raw[$i] = [byte](($i % 199) + 1) }
    $P1 = [Text.Encoding]::ASCII.GetBytes('!IN' + [char]0)
    $P2 = [Text.Encoding]::ASCII.GetBytes('!INS')
    $P3 = [Text.Encoding]::ASCII.GetBytes('CROSS_CHUNK_MARKER')
    $Missing = [Text.Encoding]::ASCII.GetBytes('NOT_PRESENT_ANYWHERE')
    [Array]::Copy($P1, 0, $Raw, 500, $P1.Length)
    [Array]::Copy($P2, 0, $Raw, 4094, $P2.Length)
    [Array]::Copy($P3, 0, $Raw, 8185, $P3.Length)

    $PrevChunk = [Dumplings.InstallerInfrastructure.PatternSearch]::DefaultChunkSize
    $Stream = [IO.MemoryStream]::new($Raw, $false)
    $Stream.Position = 13
    try {
      [Dumplings.InstallerInfrastructure.PatternSearch]::DefaultChunkSize = 4096
      $Hits = Find-FirstBinaryPattern -Stream $Stream -Pattern ([byte[][]]@($P1, $P2, $P3, $Missing))
      $Hits.Length | Should -Be 4
      $Hits[0] | Should -Be 500
      $Hits[1] | Should -Be 4094
      $Hits[2] | Should -Be 8185
      $Hits[3] | Should -Be -1
      $Stream.Position | Should -Be 13

      $Bounded = Find-FirstBinaryPattern -Stream $Stream -Pattern ([byte[][]]@($P1, $P2, $P3)) -StartOffset 1000 -Length 3500
      $Bounded[0] | Should -Be -1
      $Bounded[1] | Should -Be 4094
      $Bounded[2] | Should -Be -1
      $Stream.Position | Should -Be 13
    } finally {
      [Dumplings.InstallerInfrastructure.PatternSearch]::DefaultChunkSize = $PrevChunk
      $Stream.Dispose()
    }
  }
}

Describe 'Find-InstallerStringWindowPattern equivalence' -Tag 'Unit' {
  BeforeAll {
    Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Analysis\Libraries\Infrastructure\InstallerAnalyzer.psm1') -Force -ErrorAction Stop
  }

  It 'matches Read-InstallerStringWindows across sampled windows, chunk boundaries, UTF-16LE alignment, and case-variant duplicates' {
    Import-InstallerInfrastructure
    $FilePath = Join-Path $TestDrive 'window-pattern-equiv.bin'
    $Size = 65536
    $Budget = 20480 # 5 windows of 4096 bytes each across 64 KiB
    $Data = [byte[]]::new($Size)
    for ($i = 0; $i -lt $Data.Length; $i++) { $Data[$i] = [byte](0x21 + ($i % 13)) }

    # 1. Window 0 (offset 0..4095): ASCII case-variant 'wExTrAcT' -> must hit BOTH 'WExtract' and 'WEXTRACT'
    $AsciiHit = [Text.Encoding]::ASCII.GetBytes('wExTrAcT')
    [Array]::Copy($AsciiHit, 0, $Data, 100, $AsciiHit.Length)

    # 2. Window 0 chunk boundary (with chunkSize=4096 -> test with smaller chunk inside window): use 25000-byte window later,
    #    here test UTF-16LE even-aligned hit in window 2 (offset = round((65536-4096)*2/4) = 30720)
    $Win2Start = [int][Math]::Round((($Size - 4096) * 2) / 4)
    $Utf16Hit = [Text.Encoding]::Unicode.GetBytes('PaQuEt BuIlDeR')
    [Array]::Copy($Utf16Hit, 0, $Data, $Win2Start + 200, $Utf16Hit.Length)

    # 3. UTF-16LE ODD-aligned relative to window start in window 4 (offset = 65536-4096 = 61440) -> must NOT match
    $Win4Start = $Size - 4096
    $OddUtf16 = [Text.Encoding]::Unicode.GetBytes('QSetup')
    [Array]::Copy($OddUtf16, 0, $Data, $Win4Start + 301, $OddUtf16.Length)

    # 4. Gap between window 0 (ends at 4096) and window 1 (starts at 15360): split marker must NOT match across windows
    $SplitLeft = [Text.Encoding]::ASCII.GetBytes('Deploy')
    $SplitRight = [Text.Encoding]::ASCII.GetBytes('Master')
    [Array]::Copy($SplitLeft, 0, $Data, 4096 - $SplitLeft.Length, $SplitLeft.Length)
    [Array]::Copy($SplitRight, 0, $Data, 15360, $SplitRight.Length)

    [IO.File]::WriteAllBytes($FilePath, $Data)
    $FileInfo = Get-Item -LiteralPath $FilePath

    $Stream = [IO.File]::OpenRead($FilePath)
    $Stream.Position = 19
    try {
      $LegacyText = InModuleScope InstallerAnalyzer -Parameters @{ F = $FileInfo; B = $Budget } {
        param($F, $B) Read-InstallerStringWindows -File $F -Budget $B
      }
      $LegacyCandidates = @(InModuleScope InstallerAnalyzer -Parameters @{ F = $FileInfo; B = $Budget; T = $LegacyText } {
          param($F, $B, $T) Get-InstallerGenericExeFamilyCandidate -File $F -Budget $B -Text $T
        })
      $StreamCandidates = @(InModuleScope InstallerAnalyzer -Parameters @{ F = $FileInfo; B = $Budget; S = $Stream } {
          param($F, $B, $S) Get-InstallerGenericExeFamilyCandidate -File $F -Budget $B -Stream $S
        })

      $Stream.Position | Should -Be 19
      $StreamCandidates.Count | Should -Be $LegacyCandidates.Count
      for ($Idx = 0; $Idx -lt $LegacyCandidates.Count; $Idx++) {
        $StreamCandidates[$Idx].Family | Should -BeExactly $LegacyCandidates[$Idx].Family
        $StreamCandidates[$Idx].Confidence | Should -BeExactly $LegacyCandidates[$Idx].Confidence
        ($StreamCandidates[$Idx].MatchedMarkers -join '|') | Should -BeExactly ($LegacyCandidates[$Idx].MatchedMarkers -join '|')
      }

      $IExpress = $StreamCandidates | Where-Object Family -CEQ 'IExpress'
      $IExpress | Should -Not -BeNullOrEmpty
      $IExpress.Confidence | Should -BeExactly 'medium'
      $IExpress.MatchedMarkers | Should -Be @('WExtract', 'WEXTRACT')
      ($StreamCandidates | Where-Object Family -CEQ 'Paquet Builder') | Should -Not -BeNullOrEmpty
      ($StreamCandidates | Where-Object Family -CEQ 'QSetup') | Should -BeNullOrEmpty
      ($StreamCandidates | Where-Object Family -CEQ 'DeployMaster') | Should -BeNullOrEmpty
    } finally {
      $Stream.Dispose()
    }
  }

  It 'rounds windowSize identically to Read-InstallerStringWindows when budget is not divisible by windowCount' {
    Import-InstallerInfrastructure
    $FilePath = Join-Path $TestDrive 'window-pattern-rounding.bin'
    $Size = 65536
    $Budget = 20484 # 20484 / 5 = 4096.8 -> banker's rounding = 4097 (not truncated 4096)
    $Data = [byte[]]::new($Size)
    for ($i = 0; $i -lt $Data.Length; $i++) { $Data[$i] = [byte](0x21 + ($i % 13)) }

    # With WindowSize = 4097, window 4 starts at 65536 - 4097 = 61439 (odd file offset).
    # Offset 62001 is even relative to 61439 (62001 - 61439 = 562), so UTF-16LE must match!
    # Under truncation (WindowSize = 4096, start 61440), 62001 would be odd-relative and miss.
    $Utf16Marker = [Text.Encoding]::Unicode.GetBytes('Paquet Builder')
    [Array]::Copy($Utf16Marker, 0, $Data, 62001, $Utf16Marker.Length)
    [IO.File]::WriteAllBytes($FilePath, $Data)

    $FileInfo = Get-Item -LiteralPath $FilePath
    $Stream = [IO.File]::OpenRead($FilePath)
    try {
      $LegacyText = InModuleScope InstallerAnalyzer -Parameters @{ F = $FileInfo; B = $Budget } {
        param($F, $B) Read-InstallerStringWindows -File $F -Budget $B
      }
      $LegacyCandidates = @(InModuleScope InstallerAnalyzer -Parameters @{ F = $FileInfo; B = $Budget; T = $LegacyText } {
          param($F, $B, $T) Get-InstallerGenericExeFamilyCandidate -File $F -Budget $B -Text $T
        })
      $StreamCandidates = @(InModuleScope InstallerAnalyzer -Parameters @{ F = $FileInfo; B = $Budget; S = $Stream } {
          param($F, $B, $S) Get-InstallerGenericExeFamilyCandidate -File $F -Budget $B -Stream $S
        })

      ($LegacyCandidates | Where-Object Family -CEQ 'Paquet Builder') | Should -Not -BeNullOrEmpty
      ($StreamCandidates | Where-Object Family -CEQ 'Paquet Builder') | Should -Not -BeNullOrEmpty
      $StreamCandidates.Count | Should -Be $LegacyCandidates.Count
    } finally {
      $Stream.Dispose()
    }
  }
}
