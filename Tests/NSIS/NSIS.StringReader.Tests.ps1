. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS string operands' -Tag Unit {
  BeforeAll {
    $script:Simulator = Get-DumplingsInProcessTestModule NSIS NSISSimulation
    function Get-TestStringState ([byte[]]$Block, [string]$Type, [bool]$Unicode) {
      [pscustomobject]@{
        StringsBlock  = $Block
        VersionInfo   = [pscustomobject]@{ Type = $Type; IsV3 = $Type -eq 'NSIS3'; Unicode = $Unicode; VariableRoute = 'current' }
        Variables     = @{ 0 = 'before' }
        LanguageTable = $null
      }
    }
  }

  It 'decodes variables using the active <Type> layout without retaining branch values' -ForEach @(
    @{ Type = 'NSIS3'; Unicode = $true; Block = [byte[]](3, 0, 128, 128, 0, 0) }
    @{ Type = 'NSIS2'; Unicode = $false; Block = [byte[]](253, 128, 128, 0) }
    @{ Type = 'Park'; Unicode = $true; Block = [byte[]](1, 224, 0, 128, 0, 0) }
    @{ Type = 'Park'; Unicode = $false; Block = [byte[]](253, 128, 128, 0) }
  ) {
    $State = Get-TestStringState -Block $Block -Type $Type -Unicode $Unicode
    (& $Simulator { Get-NSISString $args[0] 0 } $State) | Should -BeExactly 'before'
    $State.Variables[0] = 'after'
    (& $Simulator { Get-NSISString $args[0] 0 } $State) | Should -BeExactly 'after'
    (& $Simulator { Get-NSISSymbolicString $args[0] 0 } $State) | Should -BeExactly '$0'
  }

  It 'stops at the terminator even when a packed operand is truncated' {
    $State = Get-TestStringState -Block ([byte[]](65, 253, 128, 0, 66, 0)) -Type NSIS2 -Unicode $false
    (& $Simulator { Get-NSISString $args[0] 0 } $State) | Should -BeExactly 'A'
    (& $Simulator { Get-NSISSymbolicString $args[0] 4 } $State) | Should -BeExactly 'B'
    @(& $Simulator { Get-NSISStringVariableIndex $args[0] 0 } $State) | Should -HaveCount 0
  }

  It 'finds the variable after an escaped control in the <Route> ABI' -ForEach @(
    @{ Route = 'nsis2-ansi'; Unicode = $false; Block = [byte[]](252, 253, 253, 129, 130, 0) }
    @{ Route = 'nsis3-ansi'; Unicode = $false; Block = [byte[]](4, 3, 3, 129, 130, 0) }
    @{ Route = 'park-unicode'; Unicode = $true; Block = [byte[]](0, 224, 1, 224, 1, 224, 1, 129, 0, 0) }
    @{ Route = 'nsis3-unicode'; Unicode = $true; Block = [byte[]](4, 0, 3, 0, 3, 0, 129, 130, 0, 0) }
  ) {
    $State = Get-TestStringState -Block $Block -Type 'custom' -Unicode $Unicode
    $State.VersionInfo | Add-Member StringRoute $Route
    $State.Variables[257] = 'matched'
    $State | Add-Member UnknownVariables ([Collections.Generic.HashSet[int]]::new())
    (& $Simulator { Test-NSISStringOperandUnknown $args[0] 0 } $State) | Should -BeFalse
    (& $Simulator { Get-NSISString $args[0] 0 } $State) | Should -BeLike '*matched'
    $null = $State.UnknownVariables.Add(257)
    (& $Simulator { Test-NSISStringOperandUnknown $args[0] 0 } $State) | Should -BeTrue
    (& $Simulator { Get-NSISString $args[0] 0 } $State) | Should -BeLike '*$_NSIS_UNKNOWN_VAR_257_'
    @(& $Simulator { Get-NSISStringVariableIndex $args[0] 0 } $State) | Should -Be @(257)
  }

  It 'preserves lone UTF-16 code units and ignores an odd trailing byte' {
    $State = Get-TestStringState -Block ([byte[]](0, 216, 65)) -Type NSIS3 -Unicode $true
    [int][char](& $Simulator { Get-NSISString $args[0] 0 } $State) | Should -Be 0xD800
    (& $Simulator { Get-NSISSymbolicString $args[0] 1 } $State) | Should -BeExactly ''
    (& $Simulator { Get-NSISSymbolicString $args[0] 2 } $State) | Should -BeExactly '$_ERROR_BAD_STRING_'
  }

  It 'decodes multibyte literal runs and retains the original symbolic meaning of escaped ANSI bytes' {
    $State = Get-TestStringState -Block ([byte[]](0x82, 0xA0, 0xFC, 0xA6, 0)) -Type NSIS2 -Unicode $false
    $State | Add-Member AnsiEncoding (& $Simulator { Get-NSISAnsiEncoding -CodePage 932 })
    (& $Simulator { Get-NSISString $args[0] 0 } $State) | Should -BeExactly ([string][char]0x3042 + [char]0xFF66)
    (& $Simulator { Get-NSISSymbolicString $args[0] 0 } $State) | Should -BeExactly ([string][char]0x3042 + [char]0xA6)
  }

  It 'keeps layout control counts and does not inspect a truncated operand (<Description>)' -ForEach @(
    @{ Description = 'ANSI controls'; Unicode = $false; Block = [byte[]](0, 3, 128, 0, 253, 0, 3); Expected = @(1, 2, 0, $true) }
    @{ Description = 'ANSI missing operand'; Unicode = $false; Block = [byte[]](0, 3); Expected = @(0, 1, 0, $false) }
    @{ Description = 'Unicode low-byte boundary'; Unicode = $true; Block = [byte[]](0, 0, 0, 1, 3, 0, 128, 128, 0, 0, 253, 0, 0, 0, 1, 224, 0); Expected = @(1, 1, 1, $true) }
    @{ Description = 'Unicode missing operand'; Unicode = $true; Block = [byte[]](0, 0, 0, 0, 3, 0, 128); Expected = @(0, 1, 0, $false) }
  ) {
    $Counts = & $Simulator {
      Import-NSISStringReader
      [Dumplings.InstallerParsers.NSIS.NsisStringReader]::CountLayoutControls($args[0], $args[1])
    } $Block $Unicode
    @($Counts.Nsis2, $Counts.Nsis3, $Counts.Park, $Counts.StrongNsis3) | Should -Be $Expected
  }

  It 'collects trimmed, ordered and case-insensitively unique strings without an unterminated tail' {
    $Block = [Text.Encoding]::Unicode.GetBytes(" First `0FIRST`0`0 `0Second`0unfinished") + [byte[]](0)
    $State = Get-TestStringState -Block $Block -Type NSIS3 -Unicode $true
    (@(& $Simulator { Get-NSISPlainStrings -State $args[0] } $State) -join '|') | Should -BeExactly 'First|Second'
  }

  It 'collects ANSI strings with the selected code page' {
    $State = Get-TestStringState -Block ([byte[]](0x82, 0xA0, 0, 0x41, 0, 0x61, 0, 0x82)) -Type NSIS2 -Unicode $false
    $State | Add-Member AnsiEncoding (& $Simulator { Get-NSISAnsiEncoding -CodePage 932 })
    (@(& $Simulator { Get-NSISPlainStrings -State $args[0] } $State) -join '|') | Should -BeExactly ([string][char]0x3042 + '|A')
  }
}
