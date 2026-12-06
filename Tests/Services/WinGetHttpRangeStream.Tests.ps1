#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'WinGet HTTP range stream' -Tag Unit {
  BeforeAll {
    $root = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
    Import-Module "$root/Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1" -ErrorAction Stop
    if (-not ('Dumplings.Tests.HttpRangeFixture' -as [type])) {
      Add-Type -LiteralPath "$PSScriptRoot/WinGetHttpRangeFixture.cs" -ErrorAction Stop
    }

    function Open-FixtureRangeStream ($Mode, [long]$Length = 8192, [byte[]]$Content, [hashtable]$Options = @{}) {
      $case.Server = [Dumplings.Tests.HttpRangeFixture]::new($Mode, $Length, $Content)
      $case.Stream = New-WinGetHttpRangeStream -Uri ([uri]$case.Server.Url) @Options
    }

    function Assert-SafeRangeError ($Action, [string]$Message) {
      $failure = try { & $Action; $null } catch { $_.Exception }
      $failure | Should -Not -BeNullOrEmpty
      $inner = $failure.GetBaseException()
      $inner | Should -BeOfType [IO.IOException]
      $inner.Message | Should -BeLike $Message
      $failure.ToString() | Should -Not -Match 'fixture-secret|fixture-redirect-secret|127\.0\.0\.1'
      $inner.InnerException | Should -BeNullOrEmpty
    }
  }

  BeforeEach { $case = @{} }
  AfterEach {
    if ($case.Stream) { $case.Stream.Dispose() }
    if ($case.Server) { $case.Server.Dispose() }
  }

  It 'exports a read-only seekable stream and pins the redirected URI and ETag' {
    (Get-Command New-WinGetHttpRangeStream).ModuleName | Should -BeExactly 'WinGetDownload'
    Open-FixtureRangeStream -Mode Redirect -Options @{ BlockSize = 64 }
    $stream = $case.Stream
    $stream | Should -BeOfType [IO.Stream]
    $stream.CanRead | Should -BeTrue
    $stream.CanSeek | Should -BeTrue
    $stream.CanWrite | Should -BeFalse
    $stream.Length | Should -Be 8192
    $stream.Position | Should -Be 0
    $stream.Seek(-32, 'End') | Should -Be 8160
    $bytes = [byte[]]::new(8)
    $stream.ReadExactly($bytes, 0, 8)
    ($bytes -join ',') | Should -BeExactly ((8160..8167 | ForEach-Object { $_ % 251 }) -join ',')
    $stream.Position = 8162
    $stream.ReadByte() | Should -Be (8162 % 251)
    $stream.Position = $stream.Length + 1
    $stream.ReadByte() | Should -Be -1
    $stream.ResponseBytesRead | Should -Be 65
    $stream.RequestsUsed | Should -Be 3
    $requests = $case.Server.Requests.ToArray()
    $requests[0].Headers.Range | Should -BeExactly 'bytes=0-0'
    $requests[0].Headers['If-Match'] | Should -BeNullOrEmpty
    $requests[1].Target | Should -BeExactly '/final?key=fixture-redirect-secret'
    $requests[2].Target | Should -BeExactly $requests[1].Target
    $requests[2].Headers.Range | Should -BeExactly 'bytes=8128-8191'
    $requests[2].Headers['If-Match'] | Should -BeExactly '"asset-a"'
    $requests[2].Headers['Accept-Encoding'] | Should -BeExactly 'identity'
    $requests[2].Headers.Connection | Should -BeExactly 'close'
    { $stream.Seek(-1, 'Begin') } | Should -Throw '*precedes the start*'
    { $stream.WriteByte(1) } | Should -Throw
    $stream.Dispose()
    $stream.CanRead | Should -BeFalse
    { $stream.ReadByte() } | Should -Throw '*disposed*'
  }

  It 'reads ZipArchive metadata without downloading the whole unrelated entry' {
    # Newer .NET ZipArchive versions scan more than 4 KiB backwards for the end record.
    $budget = 8KB
    $payloadBytes = 128KB
    $memory = [IO.MemoryStream]::new()
    try {
      $zip = [IO.Compression.ZipArchive]::new($memory, 'Create', $true)
      try {
        $entry = $zip.CreateEntry('payload.bin', 'NoCompression').Open()
        try { $entry.Write([byte[]]::new($payloadBytes), 0, $payloadBytes) } finally { $entry.Dispose() }
        $entry = $zip.CreateEntry('AppxManifest.xml').Open()
        $data = [Text.Encoding]::UTF8.GetBytes('<Package>fixture</Package>')
        try { $entry.Write($data, 0, $data.Length) } finally { $entry.Dispose() }
      } finally { $zip.Dispose() }
      Open-FixtureRangeStream -Mode Normal -Length $memory.Length -Content $memory.ToArray() -Options @{ MaxBytes = $budget; BlockSize = 256 }
      $zip = [IO.Compression.ZipArchive]::new($case.Stream, 'Read', $true)
      try {
        $reader = [IO.StreamReader]::new($zip.GetEntry('AppxManifest.xml').Open())
        try { $reader.ReadToEnd() | Should -BeExactly '<Package>fixture</Package>' } finally { $reader.Dispose() }
      } finally { $zip.Dispose() }
      $case.Stream.ResponseBytesRead | Should -BeLessThan $budget
    } finally { $memory.Dispose() }
  }

  It 'records completed ranges only when requested, without retaining URLs or headers' {
    Open-FixtureRangeStream -Mode Redirect -Options @{ BlockSize = 64; RecordRanges = $true }
    $case.Stream.Position = 100
    $case.Stream.ReadByte() | Should -Be (100 % 251)
    $case.Stream.ReadByte() | Should -Be (101 % 251)
    $Trace = $case.Stream.CompletedRanges
    $Trace.Count | Should -Be 2
    $Trace[0].Offset | Should -Be 0
    $Trace[0].Length | Should -Be 1
    $Trace[0].RequestNumber | Should -Be 2
    $Trace[1].Offset | Should -Be 64
    $Trace[1].Length | Should -Be 64
    $Trace[1].RequestNumber | Should -Be 3
    ($Trace | ConvertTo-Json -Compress) | Should -Not -Match 'fixture-secret|127\.0\.0\.1|ETag|Headers'
    $Trace[0] = $null
    $case.Stream.CompletedRanges[0].Length | Should -Be 1
  }

  It 'keeps local cursor restoration available after failure without retrying the read' {
    Open-FixtureRangeStream -Mode LaterFull -Options @{ RecordRanges = $true }
    $case.Stream.Position = 100
    Assert-SafeRangeError { $case.Stream.ReadByte() } '*full response*'
    $case.Stream.Position = 7
    $case.Stream.Position | Should -Be 7
    $case.Stream.Length | Should -Be 8192
    $case.Stream.CompletedRanges.Count | Should -Be 1
    Assert-SafeRangeError { $case.Stream.ReadByte() } '*after a failed request*'
    $case.Stream.RequestsUsed | Should -Be 2
    $case.Stream.ResponseBytesRead | Should -Be 1
  }

  It 'does not retain a trace by default' {
    Open-FixtureRangeStream -Mode Normal
    $case.Stream.Position = 100
    $null = $case.Stream.ReadByte()
    $case.Stream.CompletedRanges | Should -HaveCount 0
  }

  It 'serves file-backed fixtures without a whole-file byte array' {
    $Path = Join-Path $TestDrive 'range-source.bin'
    [IO.File]::WriteAllBytes($Path, [byte[]](0..255))
    $case.Server = [Dumplings.Tests.HttpRangeFixture]::FromFile('Normal', $Path)
    $case.Stream = New-WinGetHttpRangeStream -Uri $case.Server.Url -BlockSize 32 -RecordRanges
    $case.Stream.Position = 201
    $case.Stream.ReadByte() | Should -Be 201
    $case.Stream.ResponseBytesRead | Should -Be 33
    $case.Stream.CompletedRanges[1].Offset | Should -Be 192
  }

  It 'seeks past the 32-bit boundary without requesting the skipped bytes' {
    Open-FixtureRangeStream -Mode Normal -Length 5GB -Options @{ BlockSize = 32 }
    $case.Stream.Seek(4GB, 'Begin') | Should -Be 4GB
    $case.Stream.ReadByte() | Should -Be (4GB % 251)
    $case.Server.Requests.ToArray()[1].Headers.Range | Should -BeExactly 'bytes=4294967296-4294967327'
    $case.Stream.ResponseBytesRead | Should -Be 33
  }

  It 'rejects <Mode> during opening with a sanitized exception' -ForEach @(
    @{ Mode = 'Full'; Message = '*full response*no installer body was read*' }
    @{ Mode = 'MissingTag'; Message = '*strong ETag*' }
    @{ Mode = 'WeakTag'; Message = '*strong ETag*' }
    @{ Mode = 'DuplicateTag'; Message = '*strong ETag*' }
    @{ Mode = 'DuplicateRange'; Message = '*invalid Content-Range*' }
    @{ Mode = 'MissingRange'; Message = '*invalid Content-Range*' }
    @{ Mode = 'WrongStart'; Message = '*invalid Content-Range*' }
    @{ Mode = 'Encoded'; Message = '*non-identity*' }
    @{ Mode = 'TransferCoding'; Message = '*unsupported transfer coding*' }
    @{ Mode = 'Multipart'; Message = '*multiple ranges*' }
    @{ Mode = 'WrongContentLength'; Message = '*invalid Content-Length*' }
    @{ Mode = 'Truncated'; Message = '*body*' }
    @{ Mode = 'LongChunked'; Message = '*longer than the requested range*' }
  ) {
    Assert-SafeRangeError { Open-FixtureRangeStream -Mode $Mode -Options @{ TimeoutSec = 3 } } $Message
    $case.Server.Requests.Count | Should -Be 1
  }

  It 'rejects <Mode> on a later read without exposing bytes or retrying' -ForEach @(
    @{ Mode = 'ChangedUri'; Message = '*final URI changed*' }
    @{ Mode = 'ChangedTag'; Message = '*object changed*' }
    @{ Mode = 'ChangedLength'; Message = '*invalid Content-Range*' }
    @{ Mode = 'Precondition'; Message = '*object changed*' }
    @{ Mode = 'LaterFull'; Message = '*full response*no installer body was read*' }
  ) {
    Open-FixtureRangeStream -Mode $Mode
    $case.Stream.Position = 100
    $buffer = [byte[]](255)
    Assert-SafeRangeError { $case.Stream.Read($buffer, 0, 1) } $Message
    $buffer[0] | Should -Be 255
    $case.Stream.ResponseBytesRead | Should -Be 1
    Assert-SafeRangeError { $case.Stream.ReadByte() } '*after a failed request*'
    $case.Server.Requests.Count | Should -Be 2
    $case.Server.Requests.ToArray()[1].Headers['If-Match'] | Should -BeExactly '"asset-a"'
  }

  It 'counts a short later body but does not complete or publish that block' {
    Open-FixtureRangeStream -Mode TruncatedLater -Options @{ BlockSize = 16; RecordRanges = $true }
    $case.Stream.Position = 100
    $buffer = [byte[]](255)
    Assert-SafeRangeError { $case.Stream.Read($buffer, 0, 1) } '*body*'
    $buffer[0] | Should -Be 255
    $case.Stream.Position | Should -Be 100
    $case.Stream.ResponseBytesRead | Should -Be 16
    $case.Stream.CompletedRanges.Count | Should -Be 1
    $case.Stream.CompletedRanges[0].Length | Should -Be 1
    Assert-SafeRangeError { $case.Stream.ReadByte() } '*after a failed request*'
    $case.Server.Requests.Count | Should -Be 2
    $case.Server.Requests.ToArray()[1].BodyBytesWritten | Should -Be 15
  }

  It 'counts opening redirects toward the request budget' {
    Open-FixtureRangeStream -Mode Redirect -Options @{ MaxRequests = 2 }
    $case.Stream.Position = 10
    Assert-SafeRangeError { $case.Stream.ReadByte() } '*request budget exhausted*'
    $case.Server.Requests.Count | Should -Be 2
  }

  It 'caps physical GETs when HttpClient retries a dropped connection' {
    Assert-SafeRangeError { Open-FixtureRangeStream -Mode DropConnection -Options @{ MaxRequests = 1 } } '*request budget exhausted*'
    $case.Server.Requests.Count | Should -Be 1
  }

  It 'shortens the last range to fit the remaining byte budget' {
    Open-FixtureRangeStream -Mode Normal -Options @{ MaxBytes = 5; BlockSize = 5 }
    $case.Stream.Position = 10
    $buffer = [byte[]]::new(9)
    $case.Stream.Read($buffer, 0, $buffer.Length) | Should -Be 4
    $case.Server.Requests.ToArray()[1].Headers.Range | Should -BeExactly 'bytes=10-13'
    $case.Stream.ResponseBytesRead | Should -Be 5
    Assert-SafeRangeError { $case.Stream.ReadByte() } '*byte budget exhausted*'
    $case.Server.Requests.Count | Should -Be 2
  }

  It 'reuses aligned blocks across more alternating seeks than the request budget' {
    Open-FixtureRangeStream -Mode Normal -Options @{ BlockSize = 256; MaxRequests = 64 }
    $stream = $case.Stream
    $offsets = 257, 1046, 3090
    foreach ($iteration in 0..39) {
      foreach ($offset in $offsets) {
        $stream.Position = $offset + ($iteration % 16)
        $stream.ReadByte() | Should -Be (($offset + ($iteration % 16)) % 251)
      }
    }
    $stream.RequestsUsed | Should -Be 4
    $stream.ResponseBytesRead | Should -Be 769
    ($case.Server.Requests.ToArray().Headers.Range -join ',') | Should -BeExactly 'bytes=0-0,bytes=256-511,bytes=1024-1279,bytes=3072-3327'
  }

  It 'evicts the least recently used block once eight blocks are cached' {
    Open-FixtureRangeStream -Mode Normal -Options @{ BlockSize = 16 }
    $stream = $case.Stream
    foreach ($page in 1..8) {
      $stream.Position = $page * 16
      $stream.ReadByte() | Should -Be ($page * 16)
    }
    $stream.Position = 17
    $stream.ReadByte() | Should -Be 17
    $stream.Position = 145
    $stream.ReadByte() | Should -Be 145
    $stream.RequestsUsed | Should -Be 10
    $stream.Position = 18
    $stream.ReadByte() | Should -Be 18
    $stream.RequestsUsed | Should -Be 10
    $stream.Position = 33
    $stream.ReadByte() | Should -Be 33
    $stream.RequestsUsed | Should -Be 11
    $stream.ResponseBytesRead | Should -Be 161
  }

  It 'accepts an exact chunked range but never exceeds the body cap checking for extra bytes' {
    Open-FixtureRangeStream -Mode Chunked -Options @{ MaxBytes = 3; BlockSize = 1 }
    $case.Stream.Position = 10
    $case.Stream.ReadByte() | Should -Be 10
    $case.Stream.ResponseBytesRead | Should -Be 2
    Assert-SafeRangeError { $case.Stream.ReadByte() } '*byte budget cannot accommodate*'
    $case.Stream.ResponseBytesRead | Should -Be 2
  }

  It 'applies the deadline while waiting for headers' {
    Assert-SafeRangeError { Open-FixtureRangeStream -Mode StallHeaders -Options @{ TimeoutSec = 1 } } '*time budget exceeded*'
  }

  It 'applies the same stream deadline while reading later bodies' {
    Open-FixtureRangeStream -Mode StallBody -Options @{ TimeoutSec = 2 }
    $case.Stream.Position = 11
    Assert-SafeRangeError { $case.Stream.ReadByte() } '*time budget exceeded*'
    $case.Stream.ResponseBytesRead | Should -Be 1
    $case.Server.Requests.Count | Should -Be 2
  }

  It 'rejects user information and non-HTTP URIs without leaking their values' {
    Assert-SafeRangeError { New-WinGetHttpRangeStream -Uri 'http://user:fixture-secret@127.0.0.1/test' } '*without user information*'
    Assert-SafeRangeError { New-WinGetHttpRangeStream -Uri 'file:///fixture-secret' } '*HTTP or HTTPS URI*'
  }
}
