. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS first-header search windows' -Tag Unit {
  It 'Should preserve <Case>' -ForEach @(
    @{ Case = 'a signature straddling the prefix'; Offset = 1MB - 8; Decoys = 0; Expected = $true }
    @{ Case = 'the 256th candidate in the first window'; Offset = 1MB + 512; Decoys = 255; Expected = $true }
    @{ Case = 'the candidate cap across both parts of the first window'; Offset = 1MB + 512; Decoys = 256; Expected = $false }
    @{ Case = 'a new candidate budget after the first window'; Offset = 16MB; Decoys = 256; Expected = $true }
  ) {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Header = & $Module {
      param([int]$Offset, [int]$Decoys)

      $Bytes = [byte[]]::new($Offset + 1024)
      # Minimal PE32 stub, with the NSIS archive aligned relative to its start.
      $Stub = if ($Offset % 512 -eq 0) { 0 } else { $Offset - 512 }
      [BitConverter]::GetBytes([uint16]0x5A4D).CopyTo($Bytes, $Stub)
      [BitConverter]::GetBytes([uint32]0x80).CopyTo($Bytes, $Stub + 0x3C)
      [BitConverter]::GetBytes([uint32]0x4550).CopyTo($Bytes, $Stub + 0x80)
      [BitConverter]::GetBytes([uint16]0x14C).CopyTo($Bytes, $Stub + 0x84)
      [BitConverter]::GetBytes([uint16]0xE0).CopyTo($Bytes, $Stub + 0x94)
      [BitConverter]::GetBytes([uint16]0x10B).CopyTo($Bytes, $Stub + 0x98)

      for ($Index = 0; $Index -lt $Decoys; $Index++) {
        # Put the last decoy after the prefix to exercise the remaining budget.
        $Decoy = if ($Index -eq 255) { 1MB + 128 } else { 512 + 32 * $Index }
        [BitConverter]::GetBytes([uint32]::MaxValue).CopyTo($Bytes, $Decoy)
        $Script:NSIS_FIRST_HEADER_SIGNATURE.CopyTo($Bytes, $Decoy + 4)
      }
      $Script:NSIS_FIRST_HEADER_SIGNATURE.CopyTo($Bytes, $Offset + 4)
      [BitConverter]::GetBytes([uint32]128).CopyTo($Bytes, $Offset + 20)
      [BitConverter]::GetBytes([uint32]1024).CopyTo($Bytes, $Offset + 24)
      $Stream = [IO.MemoryStream]::new($Bytes, $false)
      try { Get-NSISFirstHeaderCandidate -Stream $Stream }
      finally { $Stream.Dispose() }
    } $Offset $Decoys

    if ($Expected) {
      $Header.Offset | Should -Be $Offset
      $Header.FirstHeaderSignatureRoute | Should -BeExactly 'standard'
    } else {
      $Header | Should -BeNullOrEmpty
    }
  }
}
