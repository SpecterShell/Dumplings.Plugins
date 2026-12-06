# SPDX-License-Identifier: GPL-3.0-or-later
. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS fixed-width command records' -Tag Unit {
  BeforeAll {
    $Format = Get-DumplingsInProcessTestModule NSIS NSISFormat
    $Decode = {
      param([byte[]]$Records, [long]$Count, [bool]$IsNsisBi, [bool]$Shift, [pscustomobject]$VersionInfo)

      $Header = [byte[]](@(0xCC, 0xCC, 0xCC, 0xCC) + $Records + @(0, 0, 0, 0))
      $Blocks = [pscustomobject[]]@(
        [pscustomobject]@{ Offset = 0; Count = 0 }
        [pscustomobject]@{ Offset = 0; Count = 0 }
        [pscustomobject]@{ Offset = 4; Count = $Count }
        [pscustomobject]@{ Offset = 4 + $Records.Length; Count = 0 }
      )
      Get-NSISEntries -HeaderBytes $Header -BlockHeaders $Blocks -VersionInfo $VersionInfo -IsNsisBi $IsNsisBi -HasNsisBiExternalOpcodes:$Shift
    }
  }

  It 'preserves signed and unsigned views, mutable note properties, and record boundaries' {
    $Bytes = [Convert]::FromHexString(('33000000 00000080 FFFFFFFF FFFFFF7F 00000000 78563412 01000080 ' +
        '02000000 01000000 02000000 03000000 04000000 05000000 06000000').Replace(' ', ''))
    $Entries = @(& $Format $Decode $Bytes 2 $false $true)
    $Entries | Should -HaveCount 2
    $Entry = $Entries[0]
    ($Entry -is [pscustomobject]) | Should -BeTrue
    $Entry.PSObject.Properties.Name | Should -BeExactly @('Opcode', 'RawOpcode', 'LayoutOpcode', 'Raw', 'Values')
    $Entry.RawOpcode | Should -BeOfType ([uint32])
    $Entry.RawOpcode | Should -Be 51
    $Entry.LayoutOpcode | Should -Be 51
    $Entry.Opcode | Should -Be 51
    $Entry.Raw.GetType() | Should -Be ([uint32[]])
    $Entry.Values.GetType() | Should -Be ([int[]])
    $Entry.Raw | Should -Be @([uint32]51, [uint32]2147483648, [uint32]4294967295, [uint32]2147483647, [uint32]0, [uint32]305419896, [uint32]2147483649)
    $Entry.Values | Should -Be @(51, [int]::MinValue, -1, [int]::MaxValue, 0, 305419896, -2147483647)
    $Entry.Opcode = 7
    $Entry.Raw[1] = 99
    $Entry.Opcode | Should -Be 7
    $Entry.LayoutOpcode | Should -Be 51
    $Entry.Values[1] | Should -Be ([int]::MinValue)
    $Entries[1].Raw | Should -Be @(2, 1, 2, 3, 4, 5, 6)
  }

  It 'preserves NSISBI extension operands with external opcode shifting set to <Shift>' -ForEach @(
    @{ Shift = $false }
    @{ Shift = $true }
  ) {
    $Bytes = [Convert]::FromHexString(('15000000 01000000 02000000 03000000 04000000 05000000 06000000 FFFFFFFF 01000080 ' +
        '35000000 07000000 08000000 09000000 0A000000 0B000000 0C000000 00000080 78563412').Replace(' ', ''))
    $Entries = @(& $Format $Decode $Bytes 2 $true $Shift)
    $Entries | Should -HaveCount 2
    $Entries[0].Raw | Should -Be @(21, 1, 2, 3, 4, 5, 6, [uint32]4294967295, [uint32]2147483649)
    $Entries[0].Values | Should -Be @(21, 1, 2, 3, 4, 5, 6, -1, -2147483647)
    $Entries[1].Raw | Should -Be @(53, 7, 8, 9, 10, 11, 12, [uint32]2147483648, 305419896)
    $Entries[1].Values | Should -Be @(53, 7, 8, 9, 10, 11, 12, [int]::MinValue, 305419896)
    $ExpectedFirst = if ($Shift) { & $Format { $Script:NSIS_OPCODE_EXTRACT_STUB_FILE } } else { 21 }
    $Entries[0].LayoutOpcode | Should -Be $ExpectedFirst
    $Entries[1].LayoutOpcode | Should -Be ($Shift ? 51 : 53)
    $Entries.Opcode | Should -Be $Entries.LayoutOpcode
  }

  It 'applies catalog normalization without changing raw or layout opcodes' {
    $Profile = [pscustomobject]@{ OpcodeRoute = 'stub-table'; OpcodeMap = [int[]]@(5, 7, 9) }
    $Version = [pscustomobject]@{ Profile = $Profile; LogCmdIsEnabled = $false }
    $Bytes = [byte[]]::new(56)
    $Bytes[0] = 2
    $Bytes[28] = 3
    $Entries = @(& $Format $Decode $Bytes 2 $false $false $Version)
    $Entries.RawOpcode | Should -Be @(2, 3)
    $Entries.LayoutOpcode | Should -Be @(2, 3)
    $Entries.Opcode | Should -Be @(9, -1)
  }

  It 'normalizes repeated and uncommon raw NSISBI opcodes without changing their words' {
    $Bytes = [byte[]]::new(144)
    $Bytes[0] = $Bytes[36] = 21
    $Bytes[73] = 1 # Raw opcode 256 in the third record.
    $Bytes[108] = 22
    $Entries = @(& $Format $Decode $Bytes 4 $true $true)
    $Entries.RawOpcode | Should -Be @(21, 21, 256, 22)
    $Entries.LayoutOpcode | Should -Be @(1000, 1000, 254, 1001)
    $Entries | ForEach-Object { $_.Values[0] | Should -Be $_.RawOpcode }
  }

  It 'rejects a truncated <Size>-byte record even when the next block has additional bytes' -ForEach @(
    @{ Size = 28; IsNsisBi = $false }
    @{ Size = 36; IsNsisBi = $true }
  ) {
    $Bytes = [byte[]]::new($Size - 1)
    { & $Format $Decode $Bytes 1 $IsNsisBi $true } | Should -Throw '*entry table is truncated*'
  }

  It 'preserves the entry limit, high-bit opcode rejection, and empty-table behavior' {
    $Limit = & $Format { $Script:NSIS_MAX_ENTRY_COUNT }
    $Bytes = [byte[]]::new(36)
    $Bytes[3] = 0x80
    { & $Format $Decode $Bytes ($Limit + 1) $false $false } | Should -Throw '*entry table exceeds the supported parser limit*'
    { & $Format $Decode $Bytes 1 $false $false } | Should -Throw '*System.Int32*'
    { & $Format $Decode $Bytes 1 $true $true } | Should -Throw '*System.Int32*'
    @(& $Format $Decode ([byte[]]::new(0)) 0 $false $false) | Should -HaveCount 0
  }
}
