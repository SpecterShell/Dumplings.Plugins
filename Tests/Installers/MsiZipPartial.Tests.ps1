#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Named ZIP member MSI inspection' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1') -Global -ErrorAction Stop
    Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/Binary.psm1') -Global -ErrorAction Stop
    Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/Archive.psm1') -Global -ErrorAction Stop
    Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
    function New-TestZip([string[]]$Names, [byte[]]$Data, [IO.Compression.CompressionLevel]$Level) {
      $stream = [IO.MemoryStream]::new()
      $archive = [IO.Compression.ZipArchive]::new($stream, 'Create', $true)
      try {
        foreach ($name in $Names) {
          $entry = $archive.CreateEntry($name, $Level).Open()
          try { $entry.Write($Data) } finally { $entry.Dispose() }
        }
      } finally { $archive.Dispose() }
      $stream.Position = 3
      return , $stream
    }
  }

  It 'refuses an ambiguous name instead of selecting the first entry' {
    $stream = New-TestZip @('a.msi', 'A.MSI') (1..24) NoCompression
    try {
      { Get-MsiZipPartialInfo $stream a.msi } | Should -Throw '*Ambiguous*'
      $stream.Position | Should -Be 3
    } finally { $stream.Dispose() }
  }

  It 'requires an exact member path and an explicit budget for deflate' {
    $stream = New-TestZip 'sub/inner.msi' ([byte[]]::new(2000)) Optimal
    try {
      { Get-MsiZipPartialInfo $stream inner.msi } | Should -Throw '*not found*'
      { Get-MsiZipPartialInfo $stream '../sub/inner.msi' } | Should -Throw '*relative path*'
      { Get-MsiZipPartialInfo $stream sub/inner.msi } | Should -Throw '*spool budget*'
      { Get-MsiZipPartialInfo $stream sub/inner.msi -MaximumSpoolBytes 128 } | Should -Throw '*spool budget*'
      $stream.Position | Should -Be 3
    } finally { $stream.Dispose() }
  }

  It 'rejects disagreement between the central and local header' {
    $stream = New-TestZip 'inner.msi' (1..24) NoCompression
    try {
      $stream.GetBuffer()[30] = 0x78
      { Get-MsiZipPartialInfo $stream inner.msi } | Should -Throw '*local header*'
      $stream.Position | Should -Be 3
    } finally { $stream.Dispose() }
  }

  It 'rejects a bad CRC after spooling without consuming or closing the outer stream' {
    $stream = New-TestZip 'inner.msi' ([byte[]]::new(8192)) Optimal
    try {
      $bytes = $stream.GetBuffer()
      $directory = [BitConverter]::ToUInt32($bytes, [int]$stream.Length - 6)
      $bytes[14] = $bytes[14] -bxor 1
      $bytes[$directory + 16] = $bytes[14]
      { Get-MsiZipPartialInfo $stream inner.msi -MaximumSpoolBytes 8KB } | Should -Throw '*CRC32*'
      $stream.Position | Should -Be 3
    } finally { $stream.Dispose() }
  }

  It 'reads identical base properties through <Level> packaging' -Tag RealFixture -ForEach @(
    @{ Level = 'NoCompression'; Budget = 0 }
    @{ Level = 'Optimal'; Budget = 2MB }
  ) {
    $msi = Resolve-DumplingsTestFixturePath -RelativePath 'Installers/MSI/BelgianGovernment.eIDViewer/5.1.31.6342/BeidViewer-5.1.31.6342.msi'
    if (!(Test-Path -LiteralPath $msi)) { Set-ItResult -Skipped -Because 'eID Viewer fixture unavailable'; return }
    $file = [IO.File]::OpenRead($msi)
    try { $expected = Get-MsiPartialInfo $file } finally { $file.Dispose() }
    $stream = New-TestZip 'sub/inner.msi' ([IO.File]::ReadAllBytes($msi)) $Level
    try {
      $actual = Get-MsiZipPartialInfo $stream sub/inner.msi -MaximumSpoolBytes $Budget
      $actual.Status | Should -BeExactly 'Complete'
      $actual.Metadata.ProductCode | Should -BeExactly '{F3DC7F06-92FF-4C98-87F5-72C0B7866342}'
      ($actual.Metadata | ConvertTo-Json -Compress) | Should -BeExactly ($expected.Metadata | ConvertTo-Json -Compress)
      $stream.Position | Should -Be 3
    } finally { $stream.Dispose() }
  }
}
