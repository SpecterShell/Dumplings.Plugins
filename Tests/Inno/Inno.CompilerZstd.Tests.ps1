. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\InnoTestSetup.ps1')

Describe 'Inno Zstandard fixture inputs' -Tag Unit {
  It 'keeps the checked-in payload bytes at the expected hashes' {
    $Project = Join-Path $PSScriptRoot 'Fixtures/Zstd'
    $Spec = Import-PowerShellDataFile -LiteralPath (Join-Path $Project 'Fixture.psd1')
    foreach ($Payload in $Spec.Payloads.GetEnumerator()) {
      $File = Join-Path $Project ([IO.Path]::GetFileName($Payload.Key))
      (Get-DumplingsTestFixtureHash -Path $File) | Should -BeExactly $Payload.Value
    }
  }
}

Describe 'Compiler-built Inno Zstandard solid payload' -Tag RealFixture {
  It 'extracts pinned files from the actual Zstandard frame and rejects corruption' {
    $Spec = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Fixtures/Zstd/Fixture.psd1')
    $Fixture = Resolve-DumplingsTestFixturePath -RelativePath $Spec.RelativePath
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because "The guest-built Inno fixture is not cached: $($Spec.RelativePath)"
      return
    }
    $Spec.InstallerSha256 | Should -Match '\A[0-9A-F]{64}\z' -Because 'a compiled installer must be pinned before this test consumes it'
    (Get-DumplingsTestFixtureHash -Path $Fixture) | Should -BeExactly $Spec.InstallerSha256
    (Get-InnoProbe -Path $Fixture).Applicability | Should -BeExactly 'match'
    $Info = Get-InnoInfo -Path $Fixture
    $Info.ParserVersionInfo.CatalogFormatId | Should -BeExactly '720000-u'
    $Info.PrivilegesRequired | Should -BeExactly 'lowest'

    $FrameOffset = InModuleScope InnoFormat -Parameters @{ Fixture = $Fixture } {
      $Context = Get-InnoAnalysisContext -Path $Fixture
      $Parsed = $Context.ParsedLayout
      $Header = $Parsed.ExtractionHeader
      $Layout = $Context.Layout
      $Fixed = Read-InnoHeaderFixedData -Bytes $Parsed.HeaderBlockInfo.Bytes -Layout $Layout
      $Fixed.CompressMethod | Should -BeExactly 'Zstd'
      $Fixed.CompressMethodValue | Should -Be 5
      $Entries = @(Get-InnoFileEntries -Bytes $Parsed.HeaderBlockInfo.Bytes -Layout $Layout -SearchOffset $Header.SearchOffset `
          -Count $Header.Counts.NumFileEntries -FileLocationCount $Header.Counts.NumFileLocationEntries)
      $Entries | Should -HaveCount 2
      $Entries[0].LocationEntry | Should -Not -Be $Entries[1].LocationEntry
      $Stream = [IO.File]::OpenRead($Fixture)
      $Reader = [IO.BinaryReader]::new($Stream)
      try {
        $LocationBlock = Read-InnoMetadataBlock -Reader $Reader -Offset $Parsed.HeaderBlockInfo.NextOffset -Layout $Layout
        $Locations = @(foreach ($Entry in $Entries) {
            Read-InnoFileLocation -Bytes $LocationBlock.Bytes -Count $Header.Counts.NumFileLocationEntries -Index $Entry.LocationEntry -Layout $Layout
          })
        $Locations[0].Flags.ChunkCompressed | Should -BeTrue
        $Locations[1].Flags.ChunkCompressed | Should -BeTrue
        $Locations[1].StartOffset | Should -Be $Locations[0].StartOffset
        $Locations[1].ChunkCompressedSize | Should -Be $Locations[0].ChunkCompressedSize
        $Locations[0].ChunkSuboffset | Should -Be 0
        $Locations[1].ChunkSuboffset | Should -Be $Locations[0].OriginalSize
        $Locations[1].ChunkSuboffset | Should -BeGreaterThan 0
        $Context.OffsetTable.Offset1 | Should -BeGreaterThan 0
        $Offset = $Context.OffsetTable.Offset1 + $Locations[1].StartOffset
        $Stream.Position = $Offset
        [Convert]::ToHexString($Reader.ReadBytes(8)) | Should -BeExactly '7A6C621A28B52FFD'
        $Offset + 4 # Start of the Zstandard frame, after the Inno chunk marker.
      } finally { $Reader.Dispose() }
    }

    foreach ($Payload in $Spec.Payloads.GetEnumerator()) {
      $Name = [IO.Path]::GetFileName($Payload.Key)
      $Output = Join-Path $TestDrive $Name
      $File = @(Expand-InnoInstaller -Path $Fixture -DestinationPath $Output -Name $Name -CollisionAction Error)
      $File | Should -HaveCount 1
      ([IO.Path]::GetRelativePath($Output, $File[0].FullName) -replace '\\', '/') | Should -BeExactly $Payload.Key
      (Get-DumplingsTestFixtureHash -Path $File[0].FullName) | Should -BeExactly $Payload.Value
      @(Get-ChildItem -LiteralPath $Output -Recurse -File) | Should -HaveCount 1
    }

    $Corrupt = Join-Path $TestDrive 'corrupt-inno-zstd-solid.exe'
    Copy-Item -LiteralPath $Fixture -Destination $Corrupt
    $Stream = [IO.File]::Open($Corrupt, [IO.FileMode]::Open, [IO.FileAccess]::Write)
    try {
      $Stream.Position = $FrameOffset
      $Stream.WriteByte(0xD7) # Invalidates Zstandard magic without changing any Inno metadata.
    } finally { $Stream.Dispose() }
    (Get-InnoInfo -Path $Corrupt).ParserVersionInfo.CatalogFormatId | Should -BeExactly '720000-u'
    $Rejected = Join-Path $TestDrive 'rejected'
    { Expand-InnoInstaller -Path $Corrupt -DestinationPath $Rejected -Name 'selected.txt' -CollisionAction Error } | Should -Throw
    @(Get-ChildItem -LiteralPath $Rejected -Recurse -File) | Should -BeNullOrEmpty
  }
}
