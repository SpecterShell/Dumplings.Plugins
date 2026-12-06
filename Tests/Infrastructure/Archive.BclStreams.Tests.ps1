#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Standard-library compression without archive dependencies' -Tag Unit {
  It 'decodes Deflate, GZip and Zlib from an independently imported Archive module' {
    $Module = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit/Libraries/Infrastructure/Archive.psm1'))
    $Pwsh = (Get-Process -Id $PID).Path
    $Text = & $Pwsh -NoProfile -NonInteractive -Command {
      param($Module)
      $ErrorActionPreference = 'Stop'
      Import-Module $Module -ErrorAction Stop
      foreach ($Algorithm in 'Deflate', 'GZip', 'Zlib') {
        $Type = switch ($Algorithm) {
          Deflate { [IO.Compression.DeflateStream] }
          GZip { [IO.Compression.GZipStream] }
          Zlib { [IO.Compression.ZLibStream] }
        }
        $Expected = [Text.Encoding]::UTF8.GetBytes('portable metadata payload')
        $Packed = [IO.MemoryStream]::new()
        $Compressor = $Type::new($Packed, [IO.Compression.CompressionMode]::Compress, $true)
        try { $Compressor.Write($Expected) } finally { $Compressor.Dispose() }
        $Packed.Position = 0
        $Decoder = New-InstallerDecompressionStream -Algorithm $Algorithm -Stream $Packed -LeaveOpen
        $Plain = [IO.MemoryStream]::new()
        try { $Decoder.CopyTo($Plain) } finally { $Decoder.Dispose() }
        try {
          if ([Convert]::ToBase64String($Plain.ToArray()) -cne [Convert]::ToBase64String($Expected) -or !$Packed.CanRead) { throw "Incorrect $Algorithm bytes or ownership." }
        } finally { $Packed.Dispose(); $Plain.Dispose() }
      }
      if ('SharpCompress.Archives.ArchiveFactory' -as [type]) { throw 'Standard-library compression loaded SharpCompress.' }
      'Three standard-library codecs passed without an archive runtime.'
    } -args $Module 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Text -join "`n")
    $Text | Should -BeExactly 'Three standard-library codecs passed without an archive runtime.'
  }
}
