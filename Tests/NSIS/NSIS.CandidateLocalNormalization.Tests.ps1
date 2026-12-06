. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS candidate-local log evidence' {
  It 'keeps each record of the same opcode distinct: <Name>' -ForEach @(
    @{ Name = 'both LogText operands in bounds'; Offsets = @(5, 7); HasLog = $true; Ambiguous = $false; NoLogPenalty = 1 }
    @{ Name = 'out-of-bounds LogText operand last'; Offsets = @(5, 9); HasLog = $false; Ambiguous = $true; NoLogPenalty = 0 }
    @{ Name = 'out-of-bounds LogText operand first'; Offsets = @(9, 5); HasLog = $false; Ambiguous = $true; NoLogPenalty = 0 }
  ) {
    $Version = & (Get-DumplingsInProcessTestModule NSIS NSISFormat) {
      param([int[]]$Offsets)

      # The control string fixes the generation at NSIS3. LogText accepts string
      # offsets 5 and 7 but not 9, the end of this UTF-16 table.
      $Strings = [byte[]](0, 0, 0, 0, 3, 0, 128, 128, 0, 0, 97, 0, 0, 0, 98, 0, 0, 0)
      $Opcode = [uint32]$Script:NSIS_OPCODE_SECTION_SET
      $Entries = foreach ($Offset in $Offsets) {
        $Words = [uint32[]]($Opcode, 0, $Offset, 0, 0, 0, 0)
        [pscustomobject]@{
          LayoutOpcode = $Opcode
          RawOpcode    = $Opcode
          Raw          = $Words
          Values       = [int[]]$Words
        }
      }
      Get-NSISVersionInfo -StringsBlock $Strings -Entries $Entries
    } $Offsets

    $Version.LogCmdIsEnabled | Should -Be $HasLog
    $Version.HasSemanticAmbiguity | Should -Be $Ambiguous
    $Version.CandidateLayouts | Should -HaveCount 2
    $WithoutLog = $Version.CandidateLayouts | Where-Object { -not $_.LogCmdIsEnabled }
    $WithLog = $Version.CandidateLayouts | Where-Object LogCmdIsEnabled
    $WithoutLog.SemanticSignature | Should -BeExactly '63=63'
    $WithLog.SemanticSignature | Should -BeExactly '63=70'
    $WithoutLog.SemanticPenalty | Should -Be $NoLogPenalty
    $WithLog.SemanticPenalty | Should -Be 0
  }
}
