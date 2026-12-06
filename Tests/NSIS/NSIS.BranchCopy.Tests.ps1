[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares the BeforeAll variable with each test.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseLiteralInitializerForHashtable', '', Justification = 'The comparer test needs a case-sensitive hashtable.')]
param()

. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS managed branch copying' -Tag Unit {
  BeforeAll {
    $simulation = Get-DumplingsInProcessTestModule NSIS NSISSimulation
  }

  It 'isolates nested writes, mutable handles and diagnostics from the source and sibling branches' {
    $copies = & $simulation {
      $inputState = [pscustomobject]@{
        Registry    = @{ HKCU = @{ Version = '1.0' } }
        FileHandles = @{ 7 = [pscustomobject]@{ Position = 2L; Bytes = [Collections.Generic.List[byte]]::new([byte[]](1, 2)) } }
        Metadata    = [ordered]@{ DisplayName = 'Original'; InstallType = 2 }
        Diagnostics = [Collections.Generic.List[object]]::new()
      }
      $inputState.Diagnostics.Add([pscustomobject]@{
          Id = 'NSIS.Test'; Evidence = [ordered]@{ Fields = [string[]]@('Path') }; Unresolved = $null
        })
      @{ Source = $inputState; First = Copy-NSISExecutionState $inputState; Second = Copy-NSISExecutionState $inputState }
    }

    $copies.First.Registry.HKCU.Version = '2.0'
    $copies.First.FileHandles[7].Position = 0
    $copies.First.FileHandles[7].Bytes[0] = 3
    $copies.First.Metadata['DISPLAYNAME'] = 'Changed'
    $copies.First.Diagnostics[0].Evidence.Fields[0] = 'Version'
    $copies.First.Diagnostics.Add('path-specific diagnostic')
    foreach ($state in $copies.Source, $copies.Second) {
      $state.Registry.HKCU.Version | Should -BeExactly '1.0'
      $state.FileHandles[7].Position | Should -Be 2L
      $state.FileHandles[7].Bytes[0] | Should -Be 1
      $state.Metadata.DisplayName | Should -BeExactly 'Original'
      $state.Diagnostics.Count | Should -Be 1
      $state.Diagnostics[0].Evidence.Fields | Should -Be @('Path')
    }
    $copies.First.FileHandles[7].Bytes.GetType() | Should -Be ([Collections.Generic.List[byte]])
    $copies.First.Metadata.GetType() | Should -Be ([Collections.Specialized.OrderedDictionary])
    @($copies.First.Metadata.Keys) | Should -Be @('DisplayName', 'InstallType')
    $copies.First.Diagnostics[0].Id | Should -BeExactly 'NSIS.Test'
    $copies.First.Diagnostics[0].PSObject.Properties['Unresolved'].Value | Should -BeNullOrEmpty
  }

  It 'preserves collection types, order, cardinality and the runtime comparers' {
    $copies = & $simulation {
      $table = [Collections.Hashtable]::new([StringComparer]::Ordinal)
      $table.Add('Key', 1)
      $table.Add('key', 2)
      $files = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      $null = $files.Add('file.exe')
      $reasons = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      $null = $reasons.Add('Case')
      $inputValue = [object[]]@($table, $files, $reasons, [int[]]@(7), [object[]]@($null), [string[]]@(),
        [Collections.Generic.List[string]]::new(), [Collections.Generic.HashSet[int]]::new())
      @{ Source = $inputValue; Copy = Copy-NSISBranchValue $inputValue }
    }
    $copy = $copies.Copy
    for ($i = 0; $i -lt $copies.Source.Length; $i++) {
      $copy[$i].GetType() | Should -Be $copies.Source[$i].GetType()
      [object]::ReferenceEquals($copy[$i], $copies.Source[$i]) | Should -BeFalse
    }
    $copy[0]['Key'] | Should -Be 1
    $copy[0]['key'] | Should -Be 2
    $copy[0].ContainsKey('KEY') | Should -BeFalse
    $copy[1].Contains('FILE.EXE') | Should -BeTrue
    $copy[2].Contains('case') | Should -BeFalse
    $copy[3].Length | Should -Be 1
    $copy[3][0] | Should -Be 7
    $copy[4].Length | Should -Be 1
    ($null -eq $copy[4][0]) | Should -BeTrue
    $copy[5].Length | Should -Be 0
    $copy[6].Count | Should -Be 0
    $copy[7].Count | Should -Be 0
  }

  It 'shares only the designated state fields and immutable buffers' {
    $copies = & $simulation {
      $inputState = [pscustomobject]@{
        Path = 'fixture'; Entries = @([pscustomobject]@{ Opcode = 1 }); StringsBlock = [byte[]](1, 2)
        LanguageTables = @([pscustomobject]@{ Id = 1033 }); LanguageTable = [pscustomobject]@{ Id = 1033 }
        VersionInfo = [pscustomobject]@{ Unicode = $true }; AnsiEncoding = [Text.Encoding]::UTF8
        FileSystem = @{ Content = [byte[]]@(42); Empty = [byte[]]@() }
      }
      @{ Source = $inputState; Copy = Copy-NSISExecutionState $inputState; Bytes = Copy-NSISBranchValue $inputState.StringsBlock }
    }

    foreach ($name in 'Path', 'Entries', 'StringsBlock', 'LanguageTables', 'VersionInfo', 'AnsiEncoding') {
      [object]::ReferenceEquals($copies.Source.$name, $copies.Copy.$name) | Should -BeTrue -Because "$name is shared"
    }
    [object]::ReferenceEquals($copies.Source.LanguageTable, $copies.Copy.LanguageTable) | Should -BeFalse
    [object]::ReferenceEquals($copies.Source.StringsBlock, $copies.Bytes) | Should -BeTrue
    foreach ($name in 'Content', 'Empty') {
      [object]::ReferenceEquals($copies.Source.FileSystem[$name], $copies.Copy.FileSystem[$name]) | Should -BeTrue
      $copies.Copy.FileSystem[$name].GetType() | Should -Be ([byte[]])
    }
  }
}
