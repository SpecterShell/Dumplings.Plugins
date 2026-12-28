. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS command simulation' -Tag Unit {
  It 'keeps the output directory independent of the saved register in <Route>' -ForEach @(
    @{ Route = 'current'; Register = 31 }
    @{ Route = 'legacy-225'; Register = 29 }
    # This layout has no private register. A script can use a custom variable instead.
    @{ Route = 'legacy-200'; Register = 29 }
  ) {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Paths = & $Module {
      param($Route, $Register)
      $Unicode = $Route -eq 'current'
      $Encoding = if ($Unicode) { [Text.Encoding]::Unicode } else { [Text.Encoding]::Latin1 }
      $Bytes = [Collections.Generic.List[byte]]::new()
      $Bytes.AddRange($Encoding.GetBytes([string][char]0))
      function Add-RegisterOperand([int]$Index, [string]$Suffix) {
        $Offset = $Bytes.Count / (1 + [int]$Unicode)
        if ($Unicode) { $Bytes.AddRange([byte[]](3, 0)) } else { $Bytes.Add(0xFD) }
        $Bytes.AddRange([byte[]]((0x80 -bor $Index), 0x80))
        $Bytes.AddRange($Encoding.GetBytes($Suffix + [char]0))
        return $Offset
      }
      function Invoke-DirectoryEntry([int]$Opcode, [int]$First, [int]$Second) {
        $Operands = [int[]]($Opcode, $First, $Second, 0, 0, 0, 0)
        $null = Invoke-NSISEntry -State $State -Entry ([pscustomobject]@{ Opcode = $Opcode; Values = $Operands; Raw = [uint32[]]$Operands })
      }
      $Active = $Script:NSIS_PREDEFINED_VAR_OUTDIR
      $Root = Add-RegisterOperand $Active ''
      $Left = Add-RegisterOperand $Register '\left'
      $Right = Add-RegisterOperand $Register '\right'
      $Saved = Add-RegisterOperand $Register ''
      $State = [pscustomobject]@{
        StringsBlock     = $Bytes.ToArray()
        VersionInfo      = [pscustomobject]@{ Unicode = $Unicode; IsV3 = $Unicode; Type = $(if ($Unicode) { 'NSIS3' } else { 'NSIS2' }); VariableRoute = $Route }
        Variables        = @{}
        UnknownVariables = [Collections.Generic.HashSet[int]]::new()
        LanguageTable    = $null
        Metadata         = @{ DefaultInstallLocation = $null }
      }
      Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR -Value 'base'
      Set-NSISVariableValue -State $State -Index $Register -Value 'unrelated'
      $State.Variables[$Active]
      Invoke-DirectoryEntry -Opcode $Script:NSIS_OPCODE_ASSIGN_VAR -First $Register -Second $Root
      foreach ($Operand in $Left, $Right, $Saved) {
        Invoke-DirectoryEntry -Opcode $Script:NSIS_OPCODE_CREATE_DIR -First $Operand -Second 1
        $State.Variables[$Active]
      }
    } $Route $Register
    $Paths | Should -Be @('base', 'base\left', 'base\right', 'base')
  }

  It 'Should simulate prior INI and registry writes and decode shortcut records' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $StringBytes = [System.Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-TestString([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-TestEntry([int]$Opcode, [uint32[]]$Operands) {
        $Raw = [uint32[]]@($Opcode) + $Operands
        $Values = [int[]]::new($Raw.Count)
        for ($Index = 0; $Index -lt $Raw.Count; $Index++) {
          $Values[$Index] = [BitConverter]::ToInt32([BitConverter]::GetBytes($Raw[$Index]), 0)
        }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Values }
      }

      $Section = Add-TestString 'Application'
      $Key = Add-TestString 'Mode'
      $Value = Add-TestString 'Quiet'
      $IniFile = Add-TestString '$INSTDIR\unit.ini'
      $RegistryKey = Add-TestString 'Software\Dumplings\Unit'
      $IndexZero = Add-TestString '0'
      $Shortcut = Add-TestString '$DESKTOP\Unit.lnk'
      $Target = Add-TestString '$INSTDIR\unit.exe'
      $Arguments = Add-TestString '--open'
      $Icon = Add-TestString '$INSTDIR\unit.exe'
      $Comment = Add-TestString 'Unit shortcut'
      $Hklm = [uint32]$Script:NSIS_REG_ROOT_HKLM
      $PackedShortcut = [uint32](7 -bor (3 -shl 12) -bor 0x8000 -bor (0x0241 -shl 16))

      $State = [pscustomobject]@{
        Path                  = 'unit.exe'
        StringsBlock          = $StringBytes.ToArray()
        LanguageTable         = $null
        VersionInfo           = [pscustomobject]@{ Unicode = $true; IsV3 = $true; Type = 'NSIS3'; VariableRoute = 'current' }
        Variables             = @{}
        Registry              = @{}
        IniFiles              = @{}
        IniWrites             = [System.Collections.Generic.List[object]]::new()
        CreatedShortcuts      = [System.Collections.Generic.List[object]]::new()
        HasUnknownControlFlow = $false
        ConditionalReasons    = [System.Collections.Generic.HashSet[string]]::new()
        ShellVarContext       = 'HKLM'
        TargetScope           = 'machine'
        Metadata              = [ordered]@{ DefaultInstallLocation = $null; RequestedExecutionLevel = 'requireAdministrator'; UnresolvedFields = [string[]]@() }
      }
      Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR -Value '$INSTDIR'
      Set-NSISRegistryValue -State $State -Root 'HKLM' -Key 'Software\Dumplings\Unit' -Name 'DisplayName' -Value 'Unit'
      Set-NSISRegistryValue -State $State -Root 'HKLM' -Key 'Software\Dumplings\Unit\Child' -Name 'Value' -Value '1'

      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_WRITE_INI ([uint32[]]@($Section, $Key, $Value, $IniFile, 1, 0)))
      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_READ_INI ([uint32[]]@(0, $Section, $Key, $IniFile, 0, 0)))
      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_ENUM_REG ([uint32[]]@(1, $Hklm, $RegistryKey, $IndexZero, 0, 0)))
      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_ENUM_REG ([uint32[]]@(2, $Hklm, $RegistryKey, $IndexZero, 1, 0)))
      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_CREATE_SHORTCUT ([uint32[]]@($Shortcut, $Target, $Arguments, $Icon, $PackedShortcut, $Comment)))

      [pscustomobject]@{
        IniValue        = $State.Variables[0]
        EnumeratedValue = $State.Variables[1]
        EnumeratedChild = $State.Variables[2]
        IniWrite        = $State.IniWrites[0]
        Shortcut        = $State.CreatedShortcuts[0]
      }
    }

    $Result.IniValue | Should -Be 'Quiet'
    $Result.EnumeratedValue | Should -Be 'DisplayName'
    $Result.EnumeratedChild | Should -Be 'Child'
    $Result.IniWrite.Action | Should -Be 'Write'
    $Result.IniWrite.File | Should -Be '$INSTDIR\unit.ini'
    $Result.Shortcut.Path | Should -Be '$DESKTOP\Unit.lnk'
    $Result.Shortcut.Target | Should -Be '$INSTDIR\unit.exe'
    $Result.Shortcut.Arguments | Should -Be '--open'
    $Result.Shortcut.IconIndex | Should -Be 7
    $Result.Shortcut.ShowCommand | Should -Be 3
    $Result.Shortcut.HotKey | Should -Be 0x0241
    $Result.Shortcut.NoWorkingDirectory | Should -BeTrue
    $Result.Shortcut.WorkingDirectory | Should -BeNullOrEmpty
    $Result.Shortcut.Comment | Should -Be 'Unit shortcut'
  }

  It 'Should project Registry plug-in writes into ARP evidence' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $State = [pscustomobject]@{
        Registry              = @{}
        RegistryWrites        = [System.Collections.Generic.List[object]]::new()
        Stack                 = [System.Collections.Generic.List[string]]::new()
        HasUnknownControlFlow = $false
        ConditionalReasons    = [System.Collections.Generic.HashSet[string]]::new()
        Metadata              = [ordered]@{
          ProductCode = $null; Scope = $null; RegistryValues = @{}; WritesAppsAndFeaturesEntry = $false
          DisplayName = $null; DisplayVersion = $null; Publisher = $null; DefaultInstallLocation = $null
          UninstallString = $null; QuietUninstallString = $null; DisplayIcon = $null; SystemComponent = $null
          UnresolvedFields = [string[]]@()
        }
      }

      # _Write pops path, name, data, and type in that order.
      foreach ($Value in 'REG_SZ', 'Unit App', 'DisplayName', 'HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\Unit.App') { $State.Stack.Add($Value) }
      $Handled = Invoke-NSISRegistryPluginCall -State $State -FunctionName '_Write'
      $ReturnCode = Pop-NSISStackValue -State $State

      # _Read pushes type followed by value, so the value is popped first.
      $State.Stack.Add('DisplayName')
      $State.Stack.Add('HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\Unit.App')
      $null = Invoke-NSISRegistryPluginCall -State $State -FunctionName '_Read'
      [pscustomobject]@{
        Handled    = $Handled
        ReturnCode = $ReturnCode
        Value      = Pop-NSISStackValue -State $State
        Type       = Pop-NSISStackValue -State $State
        Metadata   = $State.Metadata
        Write      = $State.RegistryWrites[0]
      }
    }

    $Result.Handled | Should -BeTrue
    $Result.ReturnCode | Should -Be '0'
    $Result.Value | Should -Be 'Unit App'
    $Result.Type | Should -Be 'REG_SZ'
    $Result.Metadata.ProductCode | Should -Be 'Unit.App'
    $Result.Metadata.Scope | Should -Be 'user'
    $Result.Metadata.DisplayName | Should -Be 'Unit App'
    $Result.Metadata.WritesAppsAndFeaturesEntry | Should -BeTrue
    $Result.Write.Source | Should -Be 'RegistryPlugin'
  }

  It 'Should model empty INI operands without PowerShell binding failures' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $State = [pscustomobject]@{ IniFiles = @{ '' = @{ '' = @{ '' = 'empty-key-value' } } } }
      Get-NSISIniValue -State $State -File '' -Section '' -Key ''
    }

    $Result | Should -Be 'empty-key-value'
  }

  It 'Should reproduce environment, registry, and INI read error contracts' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $StringBytes = [System.Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-TestString([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-TestEntry([int]$Opcode, [uint32[]]$Operands) {
        $Raw = [uint32[]]@($Opcode) + $Operands
        $Values = [int[]]::new($Raw.Count)
        for ($Index = 0; $Index -lt $Raw.Count; $Index++) { $Values[$Index] = [BitConverter]::ToInt32([BitConverter]::GetBytes($Raw[$Index]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Values }
      }

      $ReadEnv = Add-TestString '%TEMP%'
      $ExpandEnv = Add-TestString '%TEMP%\payload;%MISSING%'
      $RegistryKey = Add-TestString 'Software\Dumplings\Missing'
      $RegistryName = Add-TestString 'Value'
      $IniSection = Add-TestString 'Application'
      $IniKey = Add-TestString 'Mode'
      $IniFile = Add-TestString '$INSTDIR\missing.ini'
      $State = [pscustomobject]@{
        StringsBlock       = $StringBytes.ToArray()
        LanguageTable      = $null
        VersionInfo        = [pscustomobject]@{ Unicode = $true; IsV3 = $true; Type = 'NSIS3'; VariableRoute = 'current' }
        Variables          = @{}
        Environment        = @{ TEMP = '$TEMP' }
        UnknownEnvironment = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Registry           = @{}
        IniFiles           = @{}
        ExecFlags          = @{}
        UnknownExecFlags   = [System.Collections.Generic.HashSet[int]]::new()
        ShellVarContext    = 'HKLM'
      }

      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_READ_ENV ([uint32[]]@(0, $ReadEnv, 1, 0, 0, 0)))
      $ReadEnvValue = $State.Variables[0]
      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_READ_ENV ([uint32[]]@(1, $ExpandEnv, 0, 0, 0, 0)))
      $ExpandEnvValue = $State.Variables[1]
      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_READ_REG ([uint32[]]@(2, [uint32]$Script:NSIS_REG_ROOT_HKLM, $RegistryKey, $RegistryName, 0, 0)))
      $null = Invoke-NSISEntry -State $State -Entry (New-TestEntry $Script:NSIS_OPCODE_READ_INI ([uint32[]]@(3, $IniSection, $IniKey, $IniFile, 0, 0)))

      [pscustomobject]@{
        ReadEnv      = $ReadEnvValue
        ExpandEnv    = $ExpandEnvValue
        MissingNames = [string[]]$State.UnknownEnvironment
        MissingReg   = $State.Variables[2]
        MissingIni   = $State.Variables[3]
        ErrorCount   = $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR]
      }
    }

    $Result.ReadEnv | Should -Be '$TEMP'
    $Result.ExpandEnv | Should -Be '$TEMP\payload;%MISSING%'
    $Result.MissingNames | Should -Contain 'MISSING'
    $Result.MissingReg | Should -BeNullOrEmpty
    $Result.MissingIni | Should -BeNullOrEmpty
    $Result.ErrorCount | Should -Be 2
  }

  It 'Should keep target filesystem predicates independent from the parser host' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $State = [pscustomobject]@{
        FileSystem         = @{}
        FileSystemComplete = $false
        Directories        = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Files              = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      }
      $null = Set-NSISVirtualFileRecord -State $State -Path '%ProgramFiles%\Dumplings\present.dll' -Exists $true -FileVersion '1.2.3.4'
      $null = Set-NSISVirtualFileRecord -State $State -Path '%ProgramFiles%\Dumplings\absent.dll' -Exists $false

      [pscustomobject]@{
        Present  = Get-NSISPathExistence -State $State -Path '%ProgramFiles%\Dumplings\present.dll'
        Absent   = Get-NSISPathExistence -State $State -Path '%ProgramFiles%\Dumplings\absent.dll'
        Unknown  = Get-NSISPathExistence -State $State -Path '%SystemRoot%\host-dependent.dll'
        Wildcard = Get-NSISPathExistence -State $State -Path '%ProgramFiles%\Dumplings\*.dll'
      }
    }

    $Result.Present | Should -Be 'Present'
    $Result.Absent | Should -Be 'Absent'
    $Result.Unknown | Should -Be 'Unknown'
    $Result.Wildcard | Should -Be 'Present'
  }

  It 'Should fork unresolved file predicates and merge common registry effects' -Tag RealFixture {
    $Fixture = Get-InstallerFixture -Name 'alist-desktop_3.60.0_x64-setup.exe' `
      -Url 'https://github.com/AlistGo/desktop-release/releases/download/v3.60.0/alist-desktop_3.60.0_x64-setup.exe'
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      param($Fixture)
      $Initialized = Initialize-NSISState -FormatContext (Get-NSISFormatContext -Path $Fixture)
      $State = $Initialized.State
      $StringBytes = [Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-TestString([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-TestEntry([int]$Opcode, [uint32[]]$Operands) {
        $Raw = [uint32[]]@($Opcode) + $Operands
        $Values = [int[]]::new($Raw.Count)
        for ($Index = 0; $Index -lt $Raw.Count; $Index++) { $Values[$Index] = [BitConverter]::ToInt32([BitConverter]::GetBytes($Raw[$Index]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Values }
      }

      $Path = Add-TestString '%ProgramFiles%\Dumplings\existing.exe'
      $Key = Add-TestString 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Dumplings.Branch'
      $DisplayName = Add-TestString 'DisplayName'
      $PresentName = Add-TestString 'Present branch'
      $AbsentName = Add-TestString 'Absent branch'
      $Publisher = Add-TestString 'Publisher'
      $PublisherValue = Add-TestString 'Dumplings'
      $Hklm = [uint32]$Script:NSIS_REG_ROOT_HKLM
      $WriteType = [uint32]$Script:NSIS_REG_TYPE_STRING
      $State.StringsBlock = $StringBytes.ToArray()
      $State.Sections = @()
      $State.Entries = [object[]]@(
        (New-TestEntry $Script:NSIS_OPCODE_IF_FILE_EXISTS ([uint32[]]@($Path, 2, 6, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_IF_FILE_EXISTS ([uint32[]]@($Path, 3, 5, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_WRITE_REG ([uint32[]]@($Hklm, $Key, $DisplayName, $PresentName, $WriteType, $WriteType)))
        (New-TestEntry $Script:NSIS_OPCODE_JUMP ([uint32[]]@(10, 0, 0, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_RETURN ([uint32[]]@(0, 0, 0, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_IF_FILE_EXISTS ([uint32[]]@($Path, 5, 7, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_WRITE_REG ([uint32[]]@($Hklm, $Key, $DisplayName, $AbsentName, $WriteType, $WriteType)))
        (New-TestEntry $Script:NSIS_OPCODE_JUMP ([uint32[]]@(10, 0, 0, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_RETURN ([uint32[]]@(0, 0, 0, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_WRITE_REG ([uint32[]]@($Hklm, $Key, $Publisher, $PublisherValue, $WriteType, $WriteType)))
        (New-TestEntry $Script:NSIS_OPCODE_RETURN ([uint32[]]@(0, 0, 0, 0, 0, 0)))
      )

      $Outcome = Invoke-NSISCodeSegment -State $State -Position 0
      [pscustomobject]@{
        Outcome           = $Outcome
        DisplayWrites     = @($State.RegistryWrites | Where-Object Name -CEQ 'DisplayName')
        PublisherWrite    = @($State.RegistryWrites | Where-Object Name -CEQ 'Publisher')
        ProductCode       = $State.Metadata.ProductCode
        DisplayName       = $State.Metadata.DisplayName
        Publisher         = $State.Metadata.Publisher
        ExploredBranches  = $State.ExploredBranchCount
        TruncatedBranches = $State.TruncatedBranchCount
        Predicates        = [string[]]$State.BranchPredicates
      }
    } $Fixture

    $Result.Outcome | Should -Be 'Return'
    $Result.DisplayWrites | Should -HaveCount 2
    $Result.DisplayWrites.Conditional | Should -Not -Contain $false
    $Result.PublisherWrite | Should -HaveCount 1
    $Result.PublisherWrite.Conditional | Should -BeFalse
    $Result.ProductCode | Should -Be 'Dumplings.Branch'
    $Result.DisplayName | Should -BeNullOrEmpty
    $Result.Publisher | Should -Be 'Dumplings'
    $Result.ExploredBranches | Should -Be 1
    $Result.TruncatedBranches | Should -Be 0
    $Result.Predicates | Should -HaveCount 1
  }

  It 'Should preserve divergent branch variables as unknown values' -Tag RealFixture {
    $Fixture = Get-InstallerFixture -Name 'alist-desktop_3.60.0_x64-setup.exe' `
      -Url 'https://github.com/AlistGo/desktop-release/releases/download/v3.60.0/alist-desktop_3.60.0_x64-setup.exe'
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      param($Fixture)
      $State = (Initialize-NSISState -FormatContext (Get-NSISFormatContext -Path $Fixture)).State
      $Strings = [Collections.Generic.List[byte]]::new()
      $Strings.AddRange([byte[]](0, 0))
      function Add-TestString([string]$Text) {
        $Offset = [int]($Strings.Count / 2)
        $Strings.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-TestEntry([int]$Opcode, [uint32[]]$Operands) {
        $Raw = [uint32[]]@($Opcode) + $Operands
        $Values = [int[]]::new($Raw.Count)
        for ($Index = 0; $Index -lt $Raw.Count; $Index++) { $Values[$Index] = [BitConverter]::ToInt32([BitConverter]::GetBytes($Raw[$Index]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Values }
      }
      $TrueOffset = Add-TestString 'true'
      $FalseOffset = Add-TestString 'false'
      $State.StringsBlock = $Strings.ToArray()
      $State.Sections = @()
      $State.Entries = [object[]]@(
        (New-TestEntry $Script:NSIS_OPCODE_IF_FLAG ([uint32[]]@(2, 4, $Script:NSIS_EXEC_FLAG_ERROR, [uint32]::MaxValue, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_ASSIGN_VAR ([uint32[]]@(0, $TrueOffset, 0, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_RETURN ([uint32[]]@(0, 0, 0, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_ASSIGN_VAR ([uint32[]]@(0, $FalseOffset, 0, 0, 0, 0)))
        (New-TestEntry $Script:NSIS_OPCODE_RETURN ([uint32[]]@(0, 0, 0, 0, 0, 0)))
      )
      $null = $State.UnknownExecFlags.Add($Script:NSIS_EXEC_FLAG_ERROR)
      $Outcome = Invoke-NSISCodeSegment -State $State -Position 0
      [pscustomobject]@{
        Outcome     = $Outcome
        IsUnknown   = $State.UnknownVariables.Contains(0)
        Value       = Get-NSISVariableValue -State $State -Index 0
        Branches    = $State.ExploredBranchCount
        Diagnostics = [object[]]$State.Diagnostics
      }
    } $Fixture

    $Result.Outcome | Should -Be 'Return'
    $Result.IsUnknown | Should -BeTrue
    $Result.Value | Should -Be '$_NSIS_UNKNOWN_VAR_0_'
    $Result.Branches | Should -Be 1
    $Result.Diagnostics | Should -BeNullOrEmpty
  }

  It 'Should bound exponential branch exploration and retain truncation evidence' -Tag RealFixture {
    $Fixture = Get-InstallerFixture -Name 'alist-desktop_3.60.0_x64-setup.exe' `
      -Url 'https://github.com/AlistGo/desktop-release/releases/download/v3.60.0/alist-desktop_3.60.0_x64-setup.exe'
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      param($Fixture)
      $State = (Initialize-NSISState -FormatContext (Get-NSISFormatContext -Path $Fixture)).State
      $Strings = [Collections.Generic.List[byte]]::new()
      $Strings.AddRange([byte[]](0, 0))
      function Add-TestString([string]$Text) {
        $Offset = [int]($Strings.Count / 2)
        $Strings.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-TestEntry([int]$Opcode, [uint32[]]$Operands) {
        $Raw = [uint32[]]@($Opcode) + $Operands
        $Values = [int[]]::new($Raw.Count)
        for ($Index = 0; $Index -lt $Raw.Count; $Index++) { $Values[$Index] = [BitConverter]::ToInt32([BitConverter]::GetBytes($Raw[$Index]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Values }
      }

      $Entries = [Collections.Generic.List[object]]::new()
      for ($Level = 0; $Level -lt 5; $Level++) {
        $Path = Add-TestString "%ProgramFiles%\Dumplings\predicate-$Level.dat"
        $FirstBranchAddress = $Entries.Count + 2
        $SecondBranchAddress = $Entries.Count + 3
        $JoinAddress = $Entries.Count + 4
        $Entries.Add((New-TestEntry $Script:NSIS_OPCODE_IF_FILE_EXISTS ([uint32[]]@($Path, $FirstBranchAddress, $SecondBranchAddress, 0, 0, 0))))
        $Entries.Add((New-TestEntry $Script:NSIS_OPCODE_JUMP ([uint32[]]@($JoinAddress, 0, 0, 0, 0, 0))))
        $Entries.Add((New-TestEntry $Script:NSIS_OPCODE_JUMP ([uint32[]]@($JoinAddress, 0, 0, 0, 0, 0))))
      }
      $Entries.Add((New-TestEntry $Script:NSIS_OPCODE_RETURN ([uint32[]]@(0, 0, 0, 0, 0, 0))))
      $State.StringsBlock = $Strings.ToArray()
      $State.Sections = @()
      $State.Entries = $Entries.ToArray()

      $Outcome = Invoke-NSISCodeSegment -State $State -Position 0
      [pscustomobject]@{
        Outcome             = $Outcome
        ExploredPredicates  = $State.ExploredBranchCount
        TruncatedBranches   = $State.TruncatedBranchCount
        HasUnresolvedBranch = $State.Metadata.UnresolvedFields -contains 'ControlFlowBranches'
        Diagnostics         = [object[]]$State.Diagnostics
      }
    } $Fixture

    $Result.Outcome | Should -Be 'Return'
    $Result.ExploredPredicates | Should -Be 5
    $Result.TruncatedBranches | Should -Be 1
    $Result.HasUnresolvedBranch | Should -BeTrue
    $Result.Diagnostics | Should -BeNullOrEmpty
  }

  It 'Should parse command-line options and file versions with source-defined operand order' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $StringsBlock = [Text.Encoding]::ASCII.GetBytes("%TEMP%\app.exe`0")
      $State = [pscustomobject]@{
        Variables          = @{}
        StringsBlock       = $StringsBlock
        LanguageTable      = $null
        VersionInfo        = [pscustomobject]@{ Unicode = $false; IsV3 = $true; Type = 'NSIS3' }
        AnsiEncoding       = [Text.Encoding]::ASCII
        FileSystem         = @{}
        FileSystemComplete = $true
        Directories        = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Files              = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        ExecFlags          = @{}
        UnknownExecFlags   = [System.Collections.Generic.HashSet[int]]::new()
      }
      $null = Set-NSISVirtualFileRecord -State $State -Path '%TEMP%\app.exe' -FileVersion '1.2.3.4' -ProductVersion '5.6.7.8'
      $Entry = [pscustomobject]@{ Opcode = $Script:NSIS_OPCODE_GET_DLL_VERSION; Values = [int[]]@(43, 0, 1, 0, 0, 0, 0) }
      Set-NSISFileVersionResult -State $State -Entry $Entry

      [pscustomobject]@{
        Parameters  = Get-NSISCommandLineParameters -CommandLine '"C:\Program Files\App\setup.exe" /S /D="C:\App Dir"'
        InstallPath = Get-NSISCommandLineOption -Parameters '/S /D="C:\App Dir"' -Option '/D='
        HighWord    = $State.Variables[0]
        LowWord     = $State.Variables[1]
      }
    }

    $Result.Parameters | Should -Be '/S /D="C:\App Dir"'
    $Result.InstallPath | Should -Be 'C:\App Dir'
    $Result.HighWord | Should -Be '65538'
    $Result.LowWord | Should -Be '196612'
  }

  It 'Should emulate bounded virtual file handles and section mutation' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $StringsBlock = [Text.Encoding]::ASCII.GetBytes("%TEMP%\state.txt`0hello`05`0")
      $State = [pscustomobject]@{
        Variables          = @{}
        StringsBlock       = $StringsBlock
        LanguageTable      = $null
        VersionInfo        = [pscustomobject]@{ Unicode = $false; IsV3 = $true; Type = 'NSIS3' }
        AnsiEncoding       = [Text.Encoding]::ASCII
        FileSystem         = @{}
        FileSystemComplete = $true
        Directories        = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Files              = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        FileHandles        = @{}
        NextFileHandle     = 1
        FindHandles        = @{}
        NextFindHandle     = 1
        ExecFlags          = @{}
        UnknownExecFlags   = [System.Collections.Generic.HashSet[int]]::new()
        CurrentInstallType = 0
        InstallTypeNames   = @{}
        Sections           = @([pscustomobject]@{ Index = 0; NameOffset = 0; InstallTypes = 1; Flags = 0; CodeOffset = 0; CodeSize = 0; SizeKb = 1 })
      }
      $Open = [pscustomobject]@{ Opcode = $Script:NSIS_OPCODE_FILE_OPEN; Values = [int[]]@(55, 0, 0x40000000, 2, 0, 0, 0) }
      $Write = [pscustomobject]@{ Opcode = $Script:NSIS_OPCODE_FILE_WRITE; Values = [int[]]@(56, 0, 17, 0, 0, 0, 0) }
      $Close = [pscustomobject]@{ Opcode = $Script:NSIS_OPCODE_FILE_CLOSE; Values = [int[]]@(54, 0, 0, 0, 0, 0, 0) }
      Invoke-NSISFileOperation -State $State -Entry $Open
      Invoke-NSISFileOperation -State $State -Entry $Write
      Invoke-NSISFileOperation -State $State -Entry $Close

      $State.StringsBlock = [Text.Encoding]::ASCII.GetBytes("0`01`01`0")
      $SectionSet = [pscustomobject]@{ Opcode = $Script:NSIS_OPCODE_SECTION_SET; Values = [int[]]@(63, 0, 4, -3, 0, 0, 0) }
      Invoke-NSISSectionOperation -State $State -Entry $SectionSet
      $SetInstallTypeOne = [pscustomobject]@{ Opcode = $Script:NSIS_OPCODE_INSTALL_TYPE_SET; Values = [int[]]@(64, 2, 0, 1, 1, 0, 0) }
      $SetInstallTypeZero = [pscustomobject]@{ Opcode = $Script:NSIS_OPCODE_INSTALL_TYPE_SET; Values = [int[]]@(64, 0, 0, 1, 1, 0, 0) }
      Invoke-NSISSectionOperation -State $State -Entry $SetInstallTypeOne
      $SelectedForTypeOne = ($State.Sections[0].Flags -band $Script:NSIS_SECTION_FLAG_SELECTED) -ne 0
      Invoke-NSISSectionOperation -State $State -Entry $SetInstallTypeZero
      [pscustomobject]@{
        Content             = [Text.Encoding]::ASCII.GetString((Get-NSISVirtualFileRecord -State $State -Path '%TEMP%\state.txt').Content)
        Flags               = $State.Sections[0].Flags
        SelectedForTypeOne  = $SelectedForTypeOne
        SelectedForTypeZero = ($State.Sections[0].Flags -band $Script:NSIS_SECTION_FLAG_SELECTED) -ne 0
      }
    }

    $Result.Content | Should -Be 'hello'
    $Result.Flags | Should -Be 1
    $Result.SelectedForTypeOne | Should -BeFalse
    $Result.SelectedForTypeZero | Should -BeTrue
  }

  It 'Should apply source-defined silent MessageBox defaults and arithmetic errors' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $State = [pscustomobject]@{
        Variables        = @{}
        StringsBlock     = [Text.Encoding]::ASCII.GetBytes("10`00`0")
        LanguageTable    = $null
        VersionInfo      = [pscustomobject]@{ Unicode = $false; IsV3 = $true; Type = 'NSIS3' }
        AnsiEncoding     = [Text.Encoding]::ASCII
        ExecFlags        = @{ $Script:NSIS_EXEC_FLAG_SILENT = 1; $Script:NSIS_EXEC_FLAG_ERROR = 0 }
        LastExecFlags    = @{}
        UnknownExecFlags = [System.Collections.Generic.HashSet[int]]::new()
        Stack            = [System.Collections.Generic.List[string]]::new()
      }

      $MessageBox = [pscustomobject]@{
        Opcode = $Script:NSIS_OPCODE_MESSAGE_BOX
        Values = [int[]]@($Script:NSIS_OPCODE_MESSAGE_BOX, (6 -shl 21), 0, 6, 91, 7, 92)
      }
      $MessageResult = Invoke-NSISEntry -State $State -Entry $MessageBox

      $DivideByZero = [pscustomobject]@{
        Opcode = $Script:NSIS_OPCODE_INT_OP
        Values = [int[]]@($Script:NSIS_OPCODE_INT_OP, 0, 0, 3, 3, 0, 0)
      }
      $null = Invoke-NSISEntry -State $State -Entry $DivideByZero
      $IfErrors = [pscustomobject]@{
        Opcode = $Script:NSIS_OPCODE_IF_FLAG
        Values = [int[]]@($Script:NSIS_OPCODE_IF_FLAG, 71, 72, $Script:NSIS_EXEC_FLAG_ERROR, 0, 0, 0)
      }
      $ErrorResult = Invoke-NSISEntry -State $State -Entry $IfErrors

      [pscustomobject]@{
        MessageAddress = $MessageResult.Address
        DivisionResult = $State.Variables[0]
        ErrorAddress   = $ErrorResult.Address
        ErrorAfterTest = $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR]
      }
    }

    $Result.MessageAddress | Should -Be 91
    $Result.DivisionResult | Should -Be '0'
    $Result.ErrorAddress | Should -Be 71
    $Result.ErrorAfterTest | Should -Be 0
  }

  It 'Should model the source-backed x64.nsh System plug-in architecture probes' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $Values = [ordered]@{}
      foreach ($Architecture in @('x86', 'x64', 'arm64')) {
        $State = [pscustomobject]@{
          TargetArchitecture = $Architecture
          Stack              = [System.Collections.Generic.List[string]]::new()
        }

        $State.Stack.Add('kernel32::GetCurrentProcess()p.s')
        $null = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Call'
        $State.Stack.Add('kernel32::IsWow64Process2(ps,*i0s,*i)')
        $null = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Call'
        $State.Stack.Add('|')
        $State.Stack.Add('kernel32::IsWow64Process(p-1,*i0s)')
        $null = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Call'
        $null = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Int64Op'
        $Values[$Architecture] = Pop-NSISStackValue -State $State
      }
      $Values
    }

    $Result.x86 | Should -Be '0'
    [int]$Result.x64 | Should -BeGreaterThan 0
    [int]$Result.arm64 | Should -BeGreaterThan 0
  }

  It 'Should model System plug-in allocation and drive-enumeration buffer outputs' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $State = [pscustomobject]@{
        Variables = @{}
        Stack     = [System.Collections.Generic.List[string]]::new()
      }

      $State.Stack.Add('1024')
      $Allocated = Invoke-NSISSystemPluginCall -State $State -FunctionName 'StrAlloc'
      $Pointer = Pop-NSISStackValue -State $State
      Set-NSISVariableValue -State $State -Index 2 -Value $Pointer

      $State.Stack.Add('kernel32::GetLogicalDriveStrings(i,i) i(1024, r2)')
      $Enumerated = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Call'
      $State.Stack.Add('kernel32::lstrlen(t) i(i r2) .r4')
      $Measured = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Call'
      $State.Stack.Add('kernel32::GetDriveType(t) i(i r2) .r5')
      $Typed = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Call'

      $State.Stack.Add($Pointer)
      $Freed = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Free'
      [pscustomobject]@{
        Allocated  = $Allocated
        Enumerated = $Enumerated
        Measured   = $Measured
        Typed      = $Typed
        Freed      = $Freed
        Buffer     = $State.Variables[2]
        Length     = $State.Variables[4]
        DriveType  = $State.Variables[5]
        StackCount = $State.Stack.Count
      }
    }

    $Result.Allocated | Should -BeTrue
    $Result.Enumerated | Should -BeTrue
    $Result.Measured | Should -BeTrue
    $Result.Typed | Should -BeTrue
    $Result.Freed | Should -BeTrue
    $Result.Buffer | Should -Be ''
    $Result.Length | Should -Be '0'
    $Result.DriveType | Should -Be '0'
    $Result.StackCount | Should -Be 0
  }

  It 'Should model the nsProcess fresh-install stack contract' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $State = [pscustomobject]@{
        Stack                    = [System.Collections.Generic.List[string]]::new()
        UnknownProcessPredicates = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      }
      $State.Stack.Add('example.exe')
      $Handled = Invoke-NSISProcessPluginCall -State $State -FunctionName '_FindProcess'
      [pscustomobject]@{
        Handled = $Handled
        Result  = Pop-NSISStackValue -State $State
        Process = @($State.UnknownProcessPredicates)[0]
      }
    }

    $Result.Handled | Should -BeTrue
    $Result.Result | Should -Be '603'
    $Result.Process | Should -Be 'example.exe'
  }

  It 'Should model electron-builder System plug-in known-folder register outputs' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $State = [pscustomobject]@{
        Variables = @{}
        Stack     = [System.Collections.Generic.List[string]]::new()
        Metadata  = [ordered]@{ DefaultInstallLocation = $null }
      }

      # multiUser.nsh receives both SHGetKnownFolderPath outputs in direct NSIS
      # registers, then copies the returned pointer string into $0.
      $State.Stack.Add('SHELL32::SHGetKnownFolderPath(g "{5CD7AEE2-2219-4A67-B85D-6C9CE15660CB}", i 0, p 0, *p .r2)i.r1')
      $KnownFolderHandled = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Call'
      $State.Stack.Add('KERNEL32::lstrcpynW(w .r0, p r2, i 1024)')
      $CopyHandled = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Call'

      [pscustomobject]@{
        KnownFolderHandled = $KnownFolderHandled
        CopyHandled        = $CopyHandled
        Result             = $State.Variables[1]
        Pointer            = $State.Variables[2]
        Destination        = $State.Variables[0]
        StackCount         = $State.Stack.Count
      }
    }

    $ExpectedPath = '%LocalAppData%\Programs'
    $Result.KnownFolderHandled | Should -BeTrue
    $Result.CopyHandled | Should -BeTrue
    $Result.Result | Should -Be '0'
    $Result.Pointer | Should -Be $ExpectedPath
    $Result.Destination | Should -Be $ExpectedPath
    $Result.StackCount | Should -Be 0
  }

  It 'Should model the source-backed NSIS 3 GetKnownFolderPath opcode' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $FolderId = '{5CD7AEE2-2219-4A67-B85D-6C9CE15660CB}'
      $StringsBlock = [Text.Encoding]::ASCII.GetBytes("x`0$FolderId`0")
      $State = [pscustomobject]@{
        Variables     = @{}
        StringsBlock  = $StringsBlock
        LanguageTable = $null
        VersionInfo   = [pscustomobject]@{ Unicode = $false; IsV3 = $true; Type = 3 }
        Metadata      = [ordered]@{ DefaultInstallLocation = $null }
      }
      $Entry = [pscustomobject]@{
        Opcode = $Script:NSIS_OPCODE_GET_OS_INFO
        Raw    = [uint32[]](65, 0, 21, 2, 0, 0, 0)
        Values = [int[]](65, 0, 21, 2, 0, 0, 0)
      }

      $null = Invoke-NSISEntry -State $State -Entry $Entry
      $State.Variables[21]
    }

    $Result | Should -Be '%LocalAppData%\Programs'
  }

  It 'Should resolve stable installer-related Windows known folders' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $WindowsDirectory = '%SystemRoot%'
    $SystemDirectory = '%SystemRoot%\System32'
    $SystemX86Directory = '%SystemRoot%\SysWOW64'
    $ProgramFiles64 = '%ProgramFiles%'
    $ProgramFilesX86 = '%ProgramFiles(x86)%'
    $CommonProgramFiles64 = '%ProgramFiles%\Common Files'
    $CommonProgramFilesX86 = '%ProgramFiles(x86)%\Common Files'
    $UserStartMenu = '%AppData%\Microsoft\Windows\Start Menu'
    $CommonStartMenu = '%ProgramData%\Microsoft\Windows\Start Menu'
    $Cases = [ordered]@{
      '{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}' = '%LocalAppData%'
      '{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}' = '%AppData%'
      '{A520A1A4-1780-4FF6-BD18-167343C5AF16}' = '%UserProfile%\AppData\LocalLow'
      '{62AB5D82-FDC1-4DC3-A9DD-070D1D495D97}' = '%ProgramData%'
      '{5E6C858F-0E22-4760-9AFE-EA3317B67173}' = '%UserProfile%'
      '{F38BF404-1D43-42F2-9305-67DE0B28FC23}' = $WindowsDirectory
      '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}' = $SystemDirectory
      '{D65231B0-B2F1-4857-A4CE-A8E7C6EA7D27}' = $SystemX86Directory
      '{FD228CB7-AE11-4AE3-864C-16F3910AB8FE}' = Join-Path $WindowsDirectory 'Fonts'
      '{905E63B6-C1BF-494E-B29C-65B732D3D21A}' = $ProgramFiles64
      '{7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E}' = $ProgramFilesX86
      '{6D809377-6AF0-444B-8957-A3773F02200E}' = $ProgramFiles64
      '{F7F1ED05-9F6D-47A2-AAAE-29D317C6F066}' = $CommonProgramFiles64
      '{DE974D24-D9C6-4D3E-BF91-F4455120B917}' = $CommonProgramFilesX86
      '{6365D5A7-0F0D-45E5-87F6-0DA56B6A4F7D}' = $CommonProgramFiles64
      '{5CD7AEE2-2219-4A67-B85D-6C9CE15660CB}' = '%LocalAppData%\Programs'
      '{BCBD3057-CA5C-4622-B42D-BC56DB0AE516}' = '%LocalAppData%\Programs\Common'
      '{625B53C3-AB48-4EC1-BA1F-A1EF4146FC19}' = $UserStartMenu
      '{A77F5D77-2E2B-44C3-A6A2-ABA601054A51}' = Join-Path $UserStartMenu 'Programs'
      '{B97D20BB-F46A-4C97-BA10-5E3608430854}' = Join-Path $UserStartMenu 'Programs\Startup'
      '{724EF170-A42D-4FEF-9F26-B60E846FBA4F}' = Join-Path $UserStartMenu 'Programs\Administrative Tools'
      '{A4115719-D62E-491D-AA7C-E74B8BE3B067}' = $CommonStartMenu
      '{0139D44E-6AFE-49F2-8690-3DAFCAE6FFB8}' = Join-Path $CommonStartMenu 'Programs'
      '{82A5EA35-D9CD-47C5-9629-E15D2F714E6E}' = Join-Path $CommonStartMenu 'Programs\Startup'
      '{D0384E7D-BAC3-4797-8F14-CBA229B392B5}' = Join-Path $CommonStartMenu 'Programs\Administrative Tools'
    }

    $Result = & $Module {
      param($Cases)
      $Resolved = [ordered]@{}
      foreach ($Case in $Cases.GetEnumerator()) {
        $Resolved[$Case.Key] = Resolve-NSISKnownFolderPath -FolderId $Case.Key.ToLowerInvariant().Trim('{', '}')
      }
      $Resolved['Unknown'] = Resolve-NSISKnownFolderPath -FolderId '{00000000-0000-0000-0000-000000000000}'
      $Resolved['Invalid'] = Resolve-NSISKnownFolderPath -FolderId 'not-a-guid'
      $Resolved
    } $Cases

    foreach ($Case in $Cases.GetEnumerator()) {
      $Result[$Case.Key] | Should -Be $Case.Value
    }
    $Result.Unknown | Should -BeNullOrEmpty
    $Result.Invalid | Should -BeNullOrEmpty
  }

  It 'Should normalize known-folder profile paths without retaining the host user name' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      [pscustomobject]@{
        Profile  = ConvertTo-NSISManifestPath -Path (Resolve-NSISKnownFolderPath '{5E6C858F-0E22-4760-9AFE-EA3317B67173}')
        LocalLow = ConvertTo-NSISManifestPath -Path (Resolve-NSISKnownFolderPath '{A520A1A4-1780-4FF6-BD18-167343C5AF16}')
      }
    }

    $Result.Profile | Should -Be '%UserProfile%'
    $Result.LocalLow | Should -Be '%UserProfile%\AppData\LocalLow'
  }

  It 'Should preserve temporary NSIS registers through source-backed System Store calls' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $State = [pscustomobject]@{
        Variables           = @{ 0 = 'original'; 11 = 'original-r1' }
        Stack               = [System.Collections.Generic.List[string]]::new()
        SystemVariableStack = [System.Collections.Generic.List[object]]::new()
      }

      $State.Stack.Add('S')
      $null = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Store'
      $State.Variables[0] = 'temporary'
      $State.Variables[11] = 'temporary-r1'
      $State.Stack.Add('L')
      $null = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Store'

      $State.Variables[2] = 'general-2'
      $State.Variables[12] = 'high-general-2'
      $State.Stack.Add('p2P2r3R3')
      $null = Invoke-NSISSystemPluginCall -State $State -FunctionName 'Store'

      [pscustomobject]@{
        Register0        = $State.Variables[0]
        RegisterR1       = $State.Variables[11]
        GeneralRegister3 = $State.Variables[3]
        HighRegister3    = $State.Variables[13]
        PrivateStackSize = $State.SystemVariableStack.Count
        PublicStackSize  = $State.Stack.Count
      }
    }

    $Result.Register0 | Should -Be 'original'
    $Result.RegisterR1 | Should -Be 'original-r1'
    $Result.GeneralRegister3 | Should -Be 'high-general-2'
    $Result.HighRegister3 | Should -Be 'general-2'
    $Result.PrivateStackSize | Should -Be 0
    $Result.PublicStackSize | Should -Be 0
  }

  It 'Should classify standard Tauri command-line switches by purpose' -Tag RealFixture {
    $Fixture = Get-InstallerFixture -Name 'Yaak_2026.4.0_x64-setup.exe' -Url 'https://github.com/mountain-loop/yaak/releases/download/v2026.4.0/Yaak_2026.4.0_x64-setup.exe' -Sha256 '026DC0753F4880313B93BBFF848A9CD09A114F87111AAAEF5E4E698C52C8B561'
    $Info = Get-NSISInstallerSwitchInfo -Path $Fixture

    $Info.IsTauri | Should -BeTrue
    $Info.TauriInstallerMode | Should -Be 'currentUser'
    $Info.TauriSwitches.Switch | Should -Contain '/P'
    $Info.TauriSwitches.Switch | Should -Contain '/NS'
    $Info.TauriSwitches.Switch | Should -Contain '/UPDATE'
    $Info.TauriSwitches.Switch | Should -Contain '/R'
    $Info.TauriSwitches.Switch | Should -Contain '/ARGS'
    ($Info.TauriSwitches | Where-Object Switch -EQ '/P').Purpose | Should -Be 'Passive installation with progress'
    ($Info.TauriSwitches | Where-Object Switch -EQ '/R').Purpose | Should -Be 'Run the application after silent or passive installation'
  }

  It 'Should resolve the compiled Tauri current-user process branch without PE execution-level evidence' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Info = & $Module {
      $Strings = @('nsis_tauri_utils.dll', 'MainBinaryName', 'placeholder\', 'FindProcessCurrentUser', 'KillProcessCurrentUser') -join "`0"
      $State = [pscustomobject]@{
        VersionInfo  = [pscustomobject]@{ Unicode = $true }
        StringsBlock = [Text.Encoding]::Unicode.GetBytes("$Strings`0")
        Metadata     = [pscustomobject]@{
          Scope                   = 'user'
          SupportedScopes         = [string[]]@('user')
          RequestedExecutionLevel = $null
        }
      }
      Get-NSISTauriInstallerInfo -State $State
    }

    $Info.IsTauri | Should -BeTrue
    $Info.InstallerMode | Should -Be 'currentUser'
    $Info.Evidence | Should -Contain 'CompiledCurrentUserCall:FindProcessCurrentUser'
  }

  It 'Should resolve legacy Tauri perMachine installers with highestAvailable and ignore prefixed switch literals' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      function New-TauriState([string[]]$Literals, [string]$ExecLevel = 'highestAvailable', [string]$Scope = 'machine') {
        $StringBytes = [System.Collections.Generic.List[byte]]::new()
        $StringBytes.AddRange([byte[]](0, 0))
        foreach ($Literal in $Literals) {
          $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Literal + [char]0))
        }
        return [pscustomobject]@{
          VersionInfo                     = [pscustomobject]@{ Unicode = $true }
          StringsBlock                    = $StringBytes.ToArray()
          TargetScope                     = ''
          Diagnostics                     = [System.Collections.Generic.List[object]]::new()
          InformationalDiagnosticMessages = [System.Collections.Generic.List[string]]::new()
          RegistryWrites                  = [System.Collections.Generic.List[object]]::new()
          IniWrites                       = [System.Collections.Generic.List[object]]::new()
          CreatedShortcuts                = [System.Collections.Generic.List[object]]::new()
          ExecutedPayloads                = [System.Collections.Generic.List[object]]::new()
          Files                           = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          LanguageTable                   = $null
          LanguageTables                  = @()
          Metadata                        = [ordered]@{
            Scope                   = $Scope
            SupportedScopes         = [string[]]@()
            RequestedExecutionLevel = $ExecLevel
            HasScopeRuntimeCheck    = $false
            HasArchitectureRuntimeCheck = $false
            IsPortable              = $false
            DefaultInstallLocation  = '%ProgramFiles%\LegacyTauri'
            DisplayName             = 'LegacyTauri'
            DisplayVersion          = '1.0.0'
            ProductCode             = 'LegacyTauri'
            SystemComponent         = $null
            RegistryValues          = @{}
            WritesAppsAndFeaturesEntry = $true
            Diagnostics             = @()
          }
        }
      }

      $LegacyPlain = New-TauriState @('nsis_tauri_utils.dll', 'MainBinaryName', 'placeholder\', 'FindProcess', 'KillProcess')
      $LegacyPlainInfo = Get-NSISTauriInstallerInfo -State $LegacyPlain

      $PrefixedSwitches = New-TauriState @('nsis_tauri_utils.dll', 'MainBinaryName', 'placeholder\', '/AllUsers', '/CurrentUser')
      $PrefixedInfo = Get-NSISTauriInstallerInfo -State $PrefixedSwitches

      $StandaloneBoth = New-TauriState @('nsis_tauri_utils.dll', 'MainBinaryName', 'placeholder\', 'AllUsers', 'CurrentUser')
      $StandaloneInfo = Get-NSISTauriInstallerInfo -State $StandaloneBoth

      # Late standalone match after >128 decoy prefixed strings in both UTF-16 and ANSI
      $Decoys = @(1..150 | ForEach-Object { "/AllUsers$_" })
      $LateUtf16 = New-TauriState (@('nsis_tauri_utils.dll', 'MainBinaryName', 'placeholder\') + $Decoys + @('AllUsers', 'CurrentUser'))
      $LateUtf16Info = Get-NSISTauriInstallerInfo -State $LateUtf16

      $AnsiBytes = [System.Collections.Generic.List[byte]]::new()
      $AnsiBytes.Add(0)
      foreach ($Lit in (@('nsis_tauri_utils.dll', 'MainBinaryName', 'placeholder\') + $Decoys + @('AllUsers', 'CurrentUser'))) {
        $AnsiBytes.AddRange([Text.Encoding]::Default.GetBytes($Lit + [char]0))
      }
      $LateAnsi = New-TauriState @()
      $LateAnsi.VersionInfo = [pscustomobject]@{ Unicode = $false }
      $LateAnsi.StringsBlock = $AnsiBytes.ToArray()
      $LateAnsiInfo = Get-NSISTauriInstallerInfo -State $LateAnsi

      [pscustomobject]@{
        LegacyMode     = $LegacyPlainInfo.InstallerMode
        PrefixedMode   = $PrefixedInfo.InstallerMode
        StandaloneMode = $StandaloneInfo.InstallerMode
        LateUtf16Mode  = $LateUtf16Info.InstallerMode
        LateAnsiMode   = $LateAnsiInfo.InstallerMode
      }
    }

    $Result.LegacyMode | Should -Be 'perMachine'
    $Result.PrefixedMode | Should -Be 'perMachine'
    $Result.StandaloneMode | Should -BeNullOrEmpty
    $Result.LateUtf16Mode | Should -BeNullOrEmpty
    $Result.LateAnsiMode | Should -BeNullOrEmpty
  }

  It 'Should emulate UAC::_ 3s/2s/0 dispatch and track path-sensitive vs OR-merged shell context flags' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Result = & $Module {
      $StringBytes = [System.Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-Str([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-Op([int]$Opcode, [int[]]$Operands = @()) {
        $Full = [int[]]@($Opcode) + $Operands
        while ($Full.Count -lt 7) { $Full += 0 }
        $Raw = [uint32[]]::new(7)
        for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
      }

      $UacDll = Add-Str '$PLUGINSDIR\UAC.dll'
      $FnDispatch = Add-Str '_'
      $Arg3s = Add-Str '3s'
      $Arg2s = Add-Str '2s'
      $Arg0 = Add-Str '0'
      $Sentinel = Add-Str 'keep-sentinel'
      $Zero = Add-Str '0'
      $One = Add-Str '1'

      $Entries = @(
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($Arg3s, 0, 0)
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($UacDll, $FnDispatch, 0)
        New-Op $Script:NSIS_OPCODE_PUSH_POP @(4, 1, 0) # $4 = IsInnerInstance ("0")
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($Arg2s, 0, 0)
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($UacDll, $FnDispatch, 0)
        New-Op $Script:NSIS_OPCODE_PUSH_POP @(5, 1, 0) # $5 = IsAdmin ("1" for target machine)
        New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $One, 0)
        New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $Zero, 0)
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($Sentinel, 0, 0)
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($Arg0, 0, 0)
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($UacDll, $FnDispatch, 0)
        New-Op $Script:NSIS_OPCODE_RETURN @()
      )

      $State = [pscustomobject]@{
        Path                              = 'uac-unit.exe'
        StringsBlock                      = $StringBytes.ToArray()
        LanguageTable                     = $null
        LanguageTables                    = @()
        VersionInfo                       = [pscustomobject]@{ Unicode = $true; IsV3 = $true; Type = 'NSIS3'; VariableRoute = 'current' }
        AnsiEncoding                      = [Text.Encoding]::Latin1
        Entries                           = $Entries
        Sections                          = @()
        Variables                         = @{}
        UnknownVariables                  = [System.Collections.Generic.HashSet[int]]::new()
        Registry                          = @{}
        RegistryWrites                    = [System.Collections.Generic.List[object]]::new()
        IniFiles                          = @{}
        IniWrites                         = [System.Collections.Generic.List[object]]::new()
        CreatedShortcuts                  = [System.Collections.Generic.List[object]]::new()
        ExecutedPayloads                  = [System.Collections.Generic.List[object]]::new()
        ConditionalExtractedFiles         = [System.Collections.Generic.List[object]]::new()
        Diagnostics                       = [System.Collections.Generic.List[object]]::new()
        InformationalDiagnosticMessages   = [System.Collections.Generic.List[string]]::new()
        Stack                             = [System.Collections.Generic.List[string]]::new()
        SystemVariableStack               = [System.Collections.Generic.List[object]]::new()
        Directories                       = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Files                             = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        FileSystem                        = @{}
        FileSystemComplete                = $false
        UnknownFileSystemPredicates       = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        UnknownProcessPredicates          = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        FileHandles                       = @{}
        NextFileHandle                    = 1
        NextTempFile                      = 1
        FindHandles                       = @{}
        NextFindHandle                    = 1
        ExecFlags                         = @{}
        LastExecFlags                     = @{}
        UnknownExecFlags                  = [System.Collections.Generic.HashSet[int]]::new()
        CurrentInstallType                = 0
        InstallTypeNames                  = @{}
        StatusUpdateFlag                  = 0
        ShellVarContext                   = $null
        SawMachineToUserContextTransition = $false
        SawUserToMachineContextTransition = $false
        SawShellVarContextMachine         = $false
        SawShellVarContextUser            = $false
        SawUacElevateCall                 = $false
        IsUacElevated                     = $false
        IsUacInnerInstance                = $false
        HasUnknownControlFlow             = $false
        ConditionalReasons                = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        UnsupportedOpcodes                = [System.Collections.Generic.HashSet[int]]::new()
        UnknownEnvironment                = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        BranchPredicates                  = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        ExploredBranchCount               = 0
        TruncatedBranchCount              = 0
        TargetArchitecture                = ''
        TargetScope                       = 'machine'
        RegistryPluginScopeVariables      = [int[]]@()
        Environment                       = @{}
        CommandLine                       = '"uac-unit.exe"'
        Metadata                          = [ordered]@{ RequestedExecutionLevel = 'asInvoker' }
      }
      $null = Invoke-NSISCodeSegment -State $State -Position 0
      [pscustomobject]@{
        IsInner    = $State.Variables[4]
        IsAdmin    = $State.Variables[5]
        Reg0       = $State.Variables[0]
        Reg1       = $State.Variables[1]
        Reg2       = $State.Variables[2]
        Reg3       = $State.Variables[3]
        StackTop   = if ($State.Stack.Count -gt 0) { $State.Stack[$State.Stack.Count - 1] } else { $null }
        StackCount = $State.Stack.Count
        ErrFlag    = $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR]
        ErrLevel   = $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR_LEVEL]
        FinalCtx   = $State.ShellVarContext
        M2U        = $State.SawMachineToUserContextTransition
        U2M        = $State.SawUserToMachineContextTransition
        SawMachine = $State.SawShellVarContextMachine
        SawUser    = $State.SawShellVarContextUser
        SawElev    = $State.SawUacElevateCall
        UacElev    = $State.IsUacElevated
        UacInner   = $State.IsUacInnerInstance
      }
    }

    $Result.IsInner | Should -Be '0'
    $Result.IsAdmin | Should -Be '1'
    $Result.Reg0 | Should -Be '0'
    $Result.Reg1 | Should -Be '2'
    $Result.Reg2 | Should -Be '1223'
    $Result.Reg3 | Should -Be '1'
    $Result.StackCount | Should -Be 1
    $Result.StackTop | Should -Be 'keep-sentinel'
    $Result.ErrFlag | Should -Be 0
    $Result.ErrLevel | Should -Be 1223
    $Result.FinalCtx | Should -Be 'HKCU'
    $Result.M2U | Should -BeTrue
    $Result.U2M | Should -BeFalse
    $Result.SawMachine | Should -BeTrue
    $Result.SawUser | Should -BeTrue
    $Result.SawElev | Should -BeTrue
    $Result.UacElev | Should -BeTrue
    $Result.UacInner | Should -BeFalse
  }

  It 'Should detect overridden dual-scope .onInit only when no reachable page selector remains' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Outcomes = & $Module {
      function Build-SyntheticDualScopeFixture {
        param(
          [ValidateSet('GenuineDual', 'OverriddenMachineToUser', 'OverriddenUserToMachine', 'ReachablePageAfterOverride', 'PageSwitchesBeforeAbort', 'PageElevatesBeforeAbort', 'InteractiveOnlyDual', 'SharedShowTwoPages', 'AbortedOnInit', 'UnexecutedHelperAfterOnInit', 'GuardedSectionSetter', 'ReachableSectionSetter', 'TwoSectionsFirstSetsGuard', 'SharedHelperOnInitAndReachableLeave', 'AbortBeforeSectionSetter', 'GuardedSectionAbortAfterBypass')]
          [string]$Scenario
        )

        $StringBytes = [System.Collections.Generic.List[byte]]::new()
        $StringBytes.AddRange([byte[]](0, 0))
        function Add-Str([string]$Text) {
          $Offset = [int]($StringBytes.Count / 2)
          $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
          return $Offset
        }
        function Add-VarRef([int]$VarIdx) {
          $Offset = [int]($StringBytes.Count / 2)
          $StringBytes.AddRange([byte[]](3, 0, (0x80 -bor $VarIdx), 0x80, 0, 0))
          return $Offset
        }
        function New-Op([int]$Opcode, [int[]]$Operands = @()) {
          $Full = [int[]]@($Opcode) + $Operands
          while ($Full.Count -lt 7) { $Full += 0 }
          $Raw = [uint32[]]::new(7)
          for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
          [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
        }

        $SAll = Add-Str 'all'
        $SCurrentUser = Add-Str 'CurrentUser'
        $SZero = Add-Str '0'
        $SOne = Add-Str '1'
        $SUserDir = Add-Str '%LocalAppData%\Programs\SynthApp'
        $SMachineDir = Add-Str '%ProgramFiles%\SynthApp'
        $SUacDll = Add-Str '$PLUGINSDIR\UAC.dll'
        $SFnDispatch = Add-Str '_'
        $S3s = Add-Str '3s'
        $S0 = Add-Str '0'
        $SCmdAll = Add-Str '"synth.exe" /S /AllUsers'
        $SCmdUser = Add-Str '"synth.exe" /S /CurrentUser'
        $VarCmdLineRef = Add-VarRef $Script:NSIS_PREDEFINED_VAR_CMDLINE
        $Var0Ref = Add-VarRef 0
        $SUninstKey = Add-Str 'Software\Microsoft\Windows\CurrentVersion\Uninstall\SynthApp'
        $SDisplayNameKey = Add-Str 'DisplayName'
        $SDisplayNameVal = Add-Str 'SynthApp'
        $SDisplayVerKey = Add-Str 'DisplayVersion'
        $SDisplayVerVal = Add-Str '1.0.0'
        $SUninstStrKey = Add-Str 'UninstallString'
        $SUninstStrVal = Add-Str '"%LocalAppData%\Programs\SynthApp\Uninstall.exe" /currentuser'
        $null = Add-Str 'make this software available to all users'
        $null = Add-Str 'app-64.7z'

        $Entries = [System.Collections.Generic.List[object]]::new()
        $PageDefs = [System.Collections.Generic.List[object]]::new()
        $SectionBodyOps = [System.Collections.Generic.List[object]]::new()
        $SecondSectionOps = [System.Collections.Generic.List[object]]::new()

        # .onInit starts at 0
        $CodeOnInit = 0
        switch ($Scenario) {
          'GenuineDual' {
            # 0: if $CMDLINE == '"synth.exe" /S /AllUsers' -> 1 else -> 5
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
          }
          'OverriddenMachineToUser' {
            # .onInit (0..8): if /S /AllUsers -> set HKLM + ProgramFiles, then unconditionally fall into override (5..8) -> HKCU + LocalAppData
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PagePre = $Entries.Count
            $Entries.Add((New-Op $Script:NSIS_OPCODE_PUSH_POP @($S3s, 0, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUacDll, $SFnDispatch, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_PUSH_POP @(0, 1, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($Var0Ref, $SZero, 17, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
            $PageDefs.Add([pscustomobject]@{ Pre = $PagePre; Show = -1; Leave = -1 })
          }
          'OverriddenUserToMachine' {
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdUser, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
          }
          'ReachablePageAfterOverride' {
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PagePre = $Entries.Count
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PageDefs.Add([pscustomobject]@{ Pre = $PagePre; Show = -1; Leave = -1 })
          }
          'PageSwitchesBeforeAbort' {
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PagePre = $Entries.Count
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
            $PageDefs.Add([pscustomobject]@{ Pre = $PagePre; Show = -1; Leave = -1 })
          }
          'PageElevatesBeforeAbort' {
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PagePre = $Entries.Count
            $Entries.Add((New-Op $Script:NSIS_OPCODE_PUSH_POP @($S0, 0, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUacDll, $SFnDispatch, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PageDefs.Add([pscustomobject]@{ Pre = $PagePre; Show = -1; Leave = -1 })
          }
          'InteractiveOnlyDual' {
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PagePre = $Entries.Count
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PageDefs.Add([pscustomobject]@{ Pre = $PagePre; Show = -1; Leave = -1 })
          }
          'SharedShowTwoPages' {
            # Two pages share the same ShowFunc containing a machine setter: Page 0 Pre aborts, Page 1 Pre returns!
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $Pre0 = $Entries.Count; $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
            $Pre1 = $Entries.Count; $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $SharedShow = $Entries.Count
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PageDefs.Add([pscustomobject]@{ Pre = $Pre0; Show = $SharedShow; Leave = -1 })
            $PageDefs.Add([pscustomobject]@{ Pre = $Pre1; Show = $SharedShow; Leave = -1 })
          }
          'AbortedOnInit' {
            # .onInit sets HKLM -> HKCU then Aborts instead of returning -> must NOT suppress scope
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
          }
          'UnexecutedHelperAfterOnInit' {
            # .onInit returns at 8, then an unexecuted helper sits at 9..11 before Section 0 -> must NOT be exempted as .onInit
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
          }
          'GuardedSectionSetter' {
            # .onInit sets $0="0" and overrides HKLM -> HKCU; Section 0 guards a machine setter on $0=="1" (LibTV pattern)
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $SecBase = $Entries.Count
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($Var0Ref, $SOne, 0, ($SecBase + 4)))) # 1-based skip past 2-op setter
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
          }
          'ReachableSectionSetter' {
            # .onInit overrides HKLM -> HKCU, but Section 0 unconditionally switches back to HKLM -> must NOT suppress!
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
          }
          'TwoSectionsFirstSetsGuard' {
            # .onInit clears $0="0" and overrides HKLM -> HKCU; Section 0 sets $0="1"; Section 1 enters HKLM when $0=="1" -> must NOT suppress!
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $SOne, 0)))
            # Second section runs after Section 0 (which has 1 body op + 3 WriteReg + 1 Return = 5 ops)
            $Sec1Base = $Entries.Count + 5
            $SecondSectionOps.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($Var0Ref, $SOne, 0, ($Sec1Base + 4))))
            $SecondSectionOps.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $SecondSectionOps.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $SecondSectionOps.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
          }
          'SharedHelperOnInitAndReachableLeave' {
            # .onInit calls shared helper at 7..9 (which sets HKLM), then restores HKCU; reachable Page 0 Leave also calls helper 7 -> must NOT suppress!
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 3)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_CALL @(8))) # 1-based -> index 7
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            # Helper (7..9)
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            # Reachable Page 0 Leave (10..11) calling helper 7
            $LeaveStart = $Entries.Count
            $Entries.Add((New-Op $Script:NSIS_OPCODE_CALL @(8)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $PageDefs.Add([pscustomobject]@{ Pre = -1; Show = -1; Leave = $LeaveStart })
          }
          'AbortBeforeSectionSetter' {
            # Section 0 aborts BEFORE reaching the HKLM setter -> unsuccessful path must NOT prove override!
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
          }
          'GuardedSectionAbortAfterBypass' {
            # .onInit clears $0="0" and overrides HKLM -> HKCU; Section 0 cleanly jumps past the setter then Aborts later (LibTV pattern) -> MUST detect override!
            $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $SecBase = $Entries.Count
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($Var0Ref, $SOne, 0, ($SecBase + 4)))) # 1-based -> skip past setter to Abort
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
            $SectionBodyOps.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
          }
        }

        # Section 0: optional preamble + ARP writes under SHCTX
        $SectionStart = $Entries.Count
        foreach ($OpItem in $SectionBodyOps) { $Entries.Add($OpItem) }
        $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @(0, $SUninstKey, $SDisplayNameKey, $SDisplayNameVal, 1, 1)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @(0, $SUninstKey, $SDisplayVerKey, $SDisplayVerVal, 1, 1)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @(0, $SUninstKey, $SUninstStrKey, $SUninstStrVal, 1, 1)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
        $SectionSize = $Entries.Count - $SectionStart

        $SectionList = [System.Collections.Generic.List[object]]::new()
        $SectionList.Add([pscustomobject]@{ Index = 0; NameOffset = 0; InstallTypes = 0; Flags = 1; CodeOffset = $SectionStart; CodeSize = $SectionSize; SizeKb = 0 })
        if ($SecondSectionOps.Count -gt 0) {
          $Sec1Start = $Entries.Count
          foreach ($OpItem in $SecondSectionOps) { $Entries.Add($OpItem) }
          $SectionList.Add([pscustomobject]@{ Index = 1; NameOffset = 0; InstallTypes = 0; Flags = 1; CodeOffset = $Sec1Start; CodeSize = ($Entries.Count - $Sec1Start); SizeKb = 0 })
        }

        # Build minimal logical header + BlockHeaders with Pages block (index 0) and Strings block (index 3)
        $PageBytesList = [System.Collections.Generic.List[byte]]::new()
        foreach ($PDef in $PageDefs) {
          $Buf = [byte[]]::new(20)
          [BitConverter]::GetBytes([int]101).CopyTo($Buf, 0)
          [BitConverter]::GetBytes([int]0).CopyTo($Buf, 4)
          [BitConverter]::GetBytes([int]$PDef.Pre).CopyTo($Buf, 8)
          [BitConverter]::GetBytes([int]$PDef.Show).CopyTo($Buf, 12)
          [BitConverter]::GetBytes([int]$PDef.Leave).CopyTo($Buf, 16)
          $PageBytesList.AddRange($Buf)
        }
        $PageBytes = $PageBytesList.ToArray()
        $PagesCount = $PageDefs.Count
        $StrBytesArr = $StringBytes.ToArray()
        $HeaderBytes = [byte[]]::new($PageBytes.Length + $StrBytesArr.Length)
        if ($PageBytes.Length -gt 0) { [Array]::Copy($PageBytes, 0, $HeaderBytes, 0, $PageBytes.Length) }
        [Array]::Copy($StrBytesArr, 0, $HeaderBytes, $PageBytes.Length, $StrBytesArr.Length)

        $BlockHeaders = @(
          [pscustomobject]@{ Offset = 0; Count = $PagesCount }
          [pscustomobject]@{ Offset = $PageBytes.Length; Count = 0 }
          [pscustomobject]@{ Offset = $PageBytes.Length; Count = 0 }
          [pscustomobject]@{ Offset = $PageBytes.Length; Count = $StrBytesArr.Length }
        )

        $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries.ToArray(), $false)
        $Layout = [pscustomobject]@{
          CodeOnInit                 = $CodeOnInit
          CodeOnInstSuccess          = -1
          HeaderOffset               = 0
          InstallDirectoryAutoAppend = $false
          InstallDirectoryPointer    = 0
          LanguageTableSize          = 0
        }
        $VersionInfo = [pscustomobject]@{
          Unicode              = $true
          IsV3                 = $true
          IsNsisBi             = $false
          Type                 = 'NSIS3'
          StringRoute          = 'nsis3-unicode'
          VariableRoute        = 'current'
          CatalogProfileId     = 'nsis3-standard'
          Profile              = [pscustomobject]@{ Supported = $true }
          BadCommandCount      = 0
          HasSemanticAmbiguity = $false
        }
        $FormatContext = [pscustomobject]@{
          HeaderData              = [pscustomobject]@{
            Path                    = 'synth.exe'
            HeaderBytes             = $HeaderBytes
            BlockHeaders            = $BlockHeaders
            RequestedExecutionLevel = 'asInvoker'
          }
          HeaderBytes             = $HeaderBytes
          BlockHeaders            = $BlockHeaders
          HeaderLayout            = $Layout
          Layout                  = $Layout
          VersionInfo             = $VersionInfo
          CatalogProfile          = [pscustomobject]@{ Id = 'nsis3-standard'; IsSupported = $true }
          SelectionDiagnostics    = @()
          CommandTable            = $Table
          StringsBlock            = $StrBytesArr
          LanguageTable           = $null
          LanguageTables          = @()
          Sections                = @($SectionList.ToArray())
        }
        return $FormatContext
      }

      function Invoke-SyntheticSim([pscustomobject]$FormatContext, [string]$Scope = '', [string]$Mode = 'Full') {
        $InitArgs = @{ FormatContext = $FormatContext }
        if ($Scope) { $InitArgs.Scope = $Scope }
        $State = (Initialize-NSISState @InitArgs).State
        $State.Sections = $FormatContext.Sections
        $State.CommandTable = $FormatContext.CommandTable
        $ScopeStarts = [ordered]@{
          user    = Get-NSISScopeSelectionStart -State $State -Scope user
          machine = Get-NSISScopeSelectionStart -State $State -Scope machine
        }
        return [pscustomobject]@{
          FormatContext = $FormatContext
          ScopeStarts   = $ScopeStarts
          Override      = Test-NSISInitScopeOverride -FormatContext $FormatContext -Layout $FormatContext.Layout -BaseState $State
        }
      }

      $Results = @{}
      foreach ($Name in 'GenuineDual', 'OverriddenMachineToUser', 'OverriddenUserToMachine', 'ReachablePageAfterOverride', 'PageSwitchesBeforeAbort', 'PageElevatesBeforeAbort', 'InteractiveOnlyDual', 'SharedShowTwoPages', 'AbortedOnInit', 'UnexecutedHelperAfterOnInit', 'GuardedSectionSetter', 'ReachableSectionSetter', 'TwoSectionsFirstSetsGuard', 'SharedHelperOnInitAndReachableLeave', 'AbortBeforeSectionSetter', 'GuardedSectionAbortAfterBypass') {
        $Ctx = Build-SyntheticDualScopeFixture -Scenario $Name
        $Results[$Name] = Invoke-SyntheticSim -FormatContext $Ctx
      }
      return $Results
    }

    $Outcomes['GenuineDual'].Override | Should -BeNullOrEmpty
    $Outcomes['OverriddenMachineToUser'].Override | Should -Not -BeNullOrEmpty
    $Outcomes['OverriddenMachineToUser'].Override.OverriddenScope | Should -Be 'machine'
    $Outcomes['OverriddenMachineToUser'].Override.EffectiveScope | Should -Be 'user'
    $Outcomes['OverriddenUserToMachine'].Override | Should -Not -BeNullOrEmpty
    $Outcomes['OverriddenUserToMachine'].Override.OverriddenScope | Should -Be 'user'
    $Outcomes['OverriddenUserToMachine'].Override.EffectiveScope | Should -Be 'machine'
    $Outcomes['ReachablePageAfterOverride'].Override | Should -BeNullOrEmpty
    $Outcomes['PageSwitchesBeforeAbort'].Override | Should -BeNullOrEmpty
    $Outcomes['PageElevatesBeforeAbort'].Override | Should -BeNullOrEmpty
    $Outcomes['InteractiveOnlyDual'].Override | Should -BeNullOrEmpty
    $Outcomes['SharedShowTwoPages'].Override | Should -BeNullOrEmpty
    $Outcomes['AbortedOnInit'].Override | Should -BeNullOrEmpty
    $Outcomes['UnexecutedHelperAfterOnInit'].Override | Should -BeNullOrEmpty
    $Outcomes['GuardedSectionSetter'].Override | Should -Not -BeNullOrEmpty
    $Outcomes['GuardedSectionSetter'].Override.OverriddenScope | Should -Be 'machine'
    $Outcomes['GuardedSectionSetter'].Override.EffectiveScope | Should -Be 'user'
    $Outcomes['ReachableSectionSetter'].Override | Should -BeNullOrEmpty
    $Outcomes['TwoSectionsFirstSetsGuard'].Override | Should -BeNullOrEmpty
    $Outcomes['SharedHelperOnInitAndReachableLeave'].Override | Should -BeNullOrEmpty
    $Outcomes['AbortBeforeSectionSetter'].Override | Should -BeNullOrEmpty
    $Outcomes['GuardedSectionAbortAfterBypass'].Override | Should -Not -BeNullOrEmpty
    $Outcomes['GuardedSectionAbortAfterBypass'].Override.OverriddenScope | Should -Be 'machine'
    $Outcomes['GuardedSectionAbortAfterBypass'].Override.EffectiveScope | Should -Be 'user'
  }

  It 'Should surface override and mismatch diagnostics properly across untargeted, targeted, Fast, and ElectronBuilder paths' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $SyntheticPath = Join-Path $TestDrive 'synth-override.exe'
    [IO.File]::WriteAllBytes($SyntheticPath, [byte[]](0x4D, 0x5A))
    $Summary = & $Module {
      param([string]$SyntheticPath)
      $StringBytes = [System.Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-Str([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function Add-VarRef([int]$VarIdx) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([byte[]](3, 0, (0x80 -bor $VarIdx), 0x80, 0, 0))
        return $Offset
      }
      function New-Op([int]$Opcode, [int[]]$Operands = @()) {
        $Full = [int[]]@($Opcode) + $Operands
        while ($Full.Count -lt 7) { $Full += 0 }
        $Raw = [uint32[]]::new(7)
        for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
      }

      $SAll = Add-Str 'all'
      $SCurrentUser = Add-Str 'CurrentUser'
      $SZero = Add-Str '0'
      $SOne = Add-Str '1'
      $SUserDir = Add-Str '%LocalAppData%\Programs\SynthEB'
      $SMachineDir = Add-Str '%ProgramFiles%\SynthEB'
      $SUacDll = Add-Str '$PLUGINSDIR\UAC.dll'
      $SFnDispatch = Add-Str '_'
      $S3s = Add-Str '3s'
      $SCmdAll = Add-Str "`"$SyntheticPath`" /S /AllUsers"
      $VarCmdLineRef = Add-VarRef $Script:NSIS_PREDEFINED_VAR_CMDLINE
      $Var0Ref = Add-VarRef 0
      $SUninstKey = Add-Str 'Software\Microsoft\Windows\CurrentVersion\Uninstall\SynthEB'
      $SDisplayNameKey = Add-Str 'DisplayName'
      $SDisplayNameVal = Add-Str 'SynthEB'
      $SDisplayVerKey = Add-Str 'DisplayVersion'
      $SDisplayVerVal = Add-Str '2.0.0'
      $SUninstStrKey = Add-Str 'UninstallString'
      $SUninstStrVal = Add-Str '"%LocalAppData%\Programs\SynthEB\Uninstall.exe" /currentuser'
      $null = Add-Str 'make this software available to all users'
      $null = Add-Str 'app-64.7z'

      $Entries = [System.Collections.Generic.List[object]]::new()
      # .onInit (0..8)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 5)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_JUMP @(6)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
      # Page 0 Pre (9..18)
      $PagePre = $Entries.Count
      $Entries.Add((New-Op $Script:NSIS_OPCODE_PUSH_POP @($S3s, 0, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUacDll, $SFnDispatch, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_PUSH_POP @(0, 1, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($Var0Ref, $SZero, 17, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SAll, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(50, $SCurrentUser, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
      # Section 0
      $SectionStart = $Entries.Count
      $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @(0, $SUninstKey, $SDisplayNameKey, $SDisplayNameVal, 1, 1)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @(0, $SUninstKey, $SDisplayVerKey, $SDisplayVerVal, 1, 1)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @(0, $SUninstKey, $SUninstStrKey, $SUninstStrVal, 1, 1)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))

      $PageBytes = [byte[]]::new(20)
      [BitConverter]::GetBytes([int]101).CopyTo($PageBytes, 0)
      [BitConverter]::GetBytes([int]0).CopyTo($PageBytes, 4)
      [BitConverter]::GetBytes([int]$PagePre).CopyTo($PageBytes, 8)
      [BitConverter]::GetBytes([int]-1).CopyTo($PageBytes, 12)
      [BitConverter]::GetBytes([int]-1).CopyTo($PageBytes, 16)
      $StrBytesArr = $StringBytes.ToArray()
      $HeaderBytes = [byte[]]::new($PageBytes.Length + $StrBytesArr.Length)
      [Array]::Copy($PageBytes, 0, $HeaderBytes, 0, $PageBytes.Length)
      [Array]::Copy($StrBytesArr, 0, $HeaderBytes, $PageBytes.Length, $StrBytesArr.Length)
      $BlockHeaders = @(
        [pscustomobject]@{ Offset = 0; Count = 1 }
        [pscustomobject]@{ Offset = $PageBytes.Length; Count = 0 }
        [pscustomobject]@{ Offset = $PageBytes.Length; Count = 0 }
        [pscustomobject]@{ Offset = $PageBytes.Length; Count = $StrBytesArr.Length }
      )
      $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries.ToArray(), $false)
      $FormatContext = [pscustomobject]@{
        HeaderData = [pscustomobject]@{
          Path                    = $SyntheticPath
          HeaderBytes             = $HeaderBytes
          BlockHeaders            = $BlockHeaders
          RequestedExecutionLevel = 'asInvoker'
        }
        HeaderBytes          = $HeaderBytes
        BlockHeaders         = $BlockHeaders
        HeaderLayout         = [pscustomobject]@{ CodeOnInit = 0; CodeOnInstSuccess = -1; HeaderOffset = 0; InstallDirectoryAutoAppend = $false; InstallDirectoryPointer = 0; LanguageTableSize = 0 }
        Layout               = [pscustomobject]@{ CodeOnInit = 0; CodeOnInstSuccess = -1; HeaderOffset = 0; InstallDirectoryAutoAppend = $false; InstallDirectoryPointer = 0; LanguageTableSize = 0 }
        VersionInfo          = [pscustomobject]@{
          Unicode              = $true
          IsV3                 = $true
          IsNsisBi             = $false
          Type                 = 'NSIS3'
          StringRoute          = 'nsis3-unicode'
          VariableRoute        = 'current'
          CatalogProfileId     = 'nsis3-standard'
          Profile              = [pscustomobject]@{ Supported = $true }
          BadCommandCount      = 0
          HasSemanticAmbiguity = $false
        }
        CommandTable         = $Table
        StringsBlock         = $StrBytesArr
        LanguageTable        = $null
        LanguageTables       = @()
        Sections             = @([pscustomobject]@{ Index = 0; NameOffset = 0; InstallTypes = 0; Flags = 1; CodeOffset = $SectionStart; CodeSize = 4; SizeKb = 0 })
      }
      return $FormatContext
    } $SyntheticPath

    $SynthCtx = $Summary
    Mock Get-NSISFormatContext -ModuleName NSISSimulation { $SynthCtx }
    $Summary = & $Module {
      param([string]$SyntheticPath)
      $Untargeted = Invoke-NSISStaticSimulation -Path $SyntheticPath
      $MachineTargeted = Invoke-NSISStaticSimulation -Path $SyntheticPath -Scope machine
      $FastMode = Invoke-NSISStaticSimulation -Path $SyntheticPath -Scope machine -Mode Fast
      $EbInfo = Get-ElectronBuilderNSISInfo -Path $SyntheticPath
      return [pscustomobject]@{
        Untargeted      = $Untargeted.Metadata
        MachineTargeted = $MachineTargeted.Metadata
        FastMode        = $FastMode
        EbInfo          = $EbInfo
      }
    } $SyntheticPath

    $Summary.Untargeted.Scope | Should -Be 'user'
    $Summary.Untargeted.SupportedScopes | Should -Be @('user')
    $Summary.Untargeted.HasScopeRuntimeCheck | Should -BeFalse
    $Summary.Untargeted.MachineScopeSwitch | Should -BeNullOrEmpty
    $Summary.Untargeted.UninstallString | Should -Be '"%LocalAppData%\Programs\SynthEB\Uninstall.exe" /currentuser'
    @($Summary.Untargeted.RegistryWrites | Where-Object { $_.IsUninstallKey -and $_.Root -eq 'HKLM' }).Count | Should -Be 0
    @($Summary.Untargeted.Diagnostics | Where-Object Id -EQ 'NSIS.Scope.OverriddenInInit').Count | Should -Be 1
    @($Summary.Untargeted.Diagnostics | Where-Object { $_.Message -like '*did not resolve to matching uninstall registry evidence*' }).Count | Should -Be 0

    $Summary.MachineTargeted.Scope | Should -Be 'user'
    $Summary.MachineTargeted.UninstallString | Should -Be '"%LocalAppData%\Programs\SynthEB\Uninstall.exe" /currentuser'
    @($Summary.MachineTargeted.RegistryWrites | Where-Object { $_.IsUninstallKey -and $_.Root -eq 'HKLM' }).Count | Should -Be 0
    @($Summary.MachineTargeted.Diagnostics | Where-Object Id -EQ 'NSIS.Scope.OverriddenInInit').Count | Should -Be 1
    @($Summary.MachineTargeted.Diagnostics | Where-Object { $_.Message -like "*requested 'machine' scope did not resolve*" }).Count | Should -Be 1

    $Summary.FastMode.IsEarlyExit | Should -BeTrue
    $Summary.FastMode.Metadata.Scope | Should -Be 'user'
    $Summary.FastMode.Metadata.UninstallString | Should -Be '"%LocalAppData%\Programs\SynthEB\Uninstall.exe" /currentuser'
    @($Summary.FastMode.Metadata.RegistryWrites | Where-Object { $_.IsUninstallKey -and $_.Root -eq 'HKLM' }).Count | Should -Be 0

    $Summary.EbInfo.IsElectronBuilder | Should -BeTrue
    $Summary.EbInfo.SupportedScopes | Should -Be @('user')
    $Summary.EbInfo.SupportsDualScope | Should -BeFalse
    $Summary.EbInfo.SupportsMachineScope | Should -BeFalse
    $Summary.EbInfo.Evidence.HasDualScopeUi | Should -BeFalse
    @($Summary.EbInfo.Diagnostics | Where-Object Id -EQ 'NSIS.Scope.OverriddenInInit').Count | Should -Be 1
  }

  It 'bounds managed NsisVm ANSI skip tokens, exact/over-limit strings, fan-out expansion, and recursion' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $SyntheticPath = Join-Path $TestDrive 'nsis-vm-string-bounds.exe'
    [IO.File]::WriteAllBytes($SyntheticPath, [byte[]](0x4D, 0x5A))

    $Result = & $Module {
      param([string]$SyntheticPath)

      function New-TestOp([int]$Opcode, [int[]]$Operands = @()) {
        $Full = [int[]]@($Opcode) + $Operands
        while ($Full.Count -lt 7) { $Full += 0 }
        $Raw = [uint32[]]::new(7)
        for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
      }

      function Invoke-ManagedStringCase {
        param(
          [byte[]]$StringsBlock,
          [int]$TargetStringOffset,
          [bool]$Unicode = $true,
          [int[]]$LanguageOffsets = @()
        )
        Import-NSISManagedEngine
        $Entries = @(
          (New-TestOp $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $TargetStringOffset, 0)),
          (New-TestOp $Script:NSIS_OPCODE_RETURN @())
        )
        $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries, $false)
        $LangTable = if ($LanguageOffsets.Count -gt 0) {
          [pscustomobject]@{ StringOffsets = $LanguageOffsets }
        } else { $null }
        $State = [pscustomobject]@{
          Path                  = $SyntheticPath
          StringsBlock          = $StringsBlock
          LanguageTable         = $LangTable
          VersionInfo           = [pscustomobject]@{
            Unicode = $Unicode; IsV3 = $true; IsNsisBi = $false
            Type = $(if ($Unicode) { 'NSIS3' } else { 'NSIS2' })
            StringRoute = $(if ($Unicode) { 'nsis3-unicode' } else { 'nsis3-ansi' })
            VariableRoute = 'current'; CatalogProfileId = 'nsis3-standard'
          }
          CommandTable          = $Table
          Variables             = @{}
          UnknownVariables      = [Collections.Generic.HashSet[int]]::new()
          Registry              = @{}
          IniFiles              = @{}
          IniWrites             = [Collections.Generic.List[object]]::new()
          CreatedShortcuts      = [Collections.Generic.List[object]]::new()
          HasUnknownControlFlow = $false
          ConditionalReasons    = [Collections.Generic.HashSet[string]]::new()
          ShellVarContext       = 'HKLM'
          TargetScope           = 'machine'
          Metadata              = @{ DefaultInstallLocation = $null }
          Diagnostics           = [Collections.Generic.List[string]]::new()
        }
        $null = [Dumplings.InstallerParsers.NSIS.NsisVm]::ExecuteCodeSegment($State, $Table, 0, 2, 1000, $false, $false)
        return [pscustomobject]@{
          Value       = $State.Variables[0]
          Diagnostics = @($State.Diagnostics)
        }
      }

      # 1. ANSI string with 50,000 escaped Skip tokens (control 0x04 in NSIS3 ANSI -> kind 0) must not stack overflow.
      $AnsiBytes = [Collections.Generic.List[byte]]::new(100010)
      $AnsiBytes.Add(0)
      $AnsiOff = $AnsiBytes.Count
      for ($i = 0; $i -lt 50000; $i++) { $AnsiBytes.Add(0x04); $AnsiBytes.Add(0x41) }
      $AnsiBytes.Add(0)
      $AnsiRes = Invoke-ManagedStringCase -StringsBlock $AnsiBytes.ToArray() -TargetStringOffset $AnsiOff -Unicode $false

      # 2. Exact 65536-char Unicode literal -> 0 budget diagnostics; 70000-char literal -> clamped to 65536 + 1 diagnostic.
      $ExactBytes = [Collections.Generic.List[byte]]::new(131080)
      $ExactBytes.AddRange([byte[]](0, 0))
      $ExactOff = [int]($ExactBytes.Count / 2)
      $ExactBytes.AddRange([Text.Encoding]::Unicode.GetBytes(('B' * 65536) + [char]0))
      $ExactRes = Invoke-ManagedStringCase -StringsBlock $ExactBytes.ToArray() -TargetStringOffset $ExactOff -Unicode $true

      $OverBytes = [Collections.Generic.List[byte]]::new(140010)
      $OverBytes.AddRange([byte[]](0, 0))
      $OverOff = [int]($OverBytes.Count / 2)
      $OverBytes.AddRange([Text.Encoding]::Unicode.GetBytes(('C' * 70000) + [char]0))
      $OverRes = Invoke-ManagedStringCase -StringsBlock $OverBytes.ToArray() -TargetStringOffset $OverOff -Unicode $true

      # 3. Exponential language-string fan-out (11 levels * 2 refs * 100 chars > 65536) -> bounded + 1 diagnostic.
      $FanBytes = [Collections.Generic.List[byte]]::new()
      $FanBytes.AddRange([byte[]](0, 0))
      $FanLangOffsets = [int[]]::new(11)
      $FanLangOffsets[0] = [int]($FanBytes.Count / 2)
      $FanBytes.AddRange([Text.Encoding]::Unicode.GetBytes(('X' * 100) + [char]0))
      for ($lvl = 1; $lvl -lt 11; $lvl++) {
        $FanLangOffsets[$lvl] = [int]($FanBytes.Count / 2)
        $Prev = [uint16]($lvl - 1)
        # NSIS3 Unicode control 0x0001 = Lang (kind 3), contiguous payload = 0x8000 | langIdx
        $EncodedIdx = [uint16](0x8000 -bor $Prev)
        $FanBytes.AddRange([BitConverter]::GetBytes([uint16]1))
        $FanBytes.AddRange([BitConverter]::GetBytes($EncodedIdx))
        $FanBytes.AddRange([BitConverter]::GetBytes([uint16]1))
        $FanBytes.AddRange([BitConverter]::GetBytes($EncodedIdx))
        $FanBytes.AddRange([byte[]](0, 0))
      }
      $FanRes = Invoke-ManagedStringCase -StringsBlock $FanBytes.ToArray() -TargetStringOffset $FanLangOffsets[10] -Unicode $true -LanguageOffsets $FanLangOffsets

      # 4. Empty-string exponential fan-out (14 levels -> 16384 expansions > 4096 step cap) -> stops cleanly + 1 diagnostic.
      $EmptyFanBytes = [Collections.Generic.List[byte]]::new()
      $EmptyFanBytes.AddRange([byte[]](0, 0))
      $EmptyOffsets = [int[]]::new(15)
      $EmptyOffsets[0] = [int]($EmptyFanBytes.Count / 2)
      $EmptyFanBytes.AddRange([byte[]](0, 0))
      for ($lvl = 1; $lvl -lt 15; $lvl++) {
        $EmptyOffsets[$lvl] = [int]($EmptyFanBytes.Count / 2)
        $EncodedIdx = [uint16](0x8000 -bor ($lvl - 1))
        $EmptyFanBytes.AddRange([BitConverter]::GetBytes([uint16]1))
        $EmptyFanBytes.AddRange([BitConverter]::GetBytes($EncodedIdx))
        $EmptyFanBytes.AddRange([BitConverter]::GetBytes([uint16]1))
        $EmptyFanBytes.AddRange([BitConverter]::GetBytes($EncodedIdx))
        $EmptyFanBytes.AddRange([byte[]](0, 0))
      }
      $EmptyFanRes = Invoke-ManagedStringCase -StringsBlock $EmptyFanBytes.ToArray() -TargetStringOffset $EmptyOffsets[14] -Unicode $true -LanguageOffsets $EmptyOffsets

      # 5. Direct cycle triggers depth >= 16 recursion sentinel.
      $CycleBytes = [Collections.Generic.List[byte]]::new()
      $CycleBytes.AddRange([byte[]](0, 0))
      $CycleOff = [int]($CycleBytes.Count / 2)
      $CycleBytes.AddRange([BitConverter]::GetBytes([uint16]1))
      $CycleBytes.AddRange([BitConverter]::GetBytes([uint16]0x8000))
      $CycleBytes.AddRange([byte[]](0, 0))
      $CycleRes = Invoke-ManagedStringCase -StringsBlock $CycleBytes.ToArray() -TargetStringOffset $CycleOff -Unicode $true -LanguageOffsets @($CycleOff)

      # 6. Multibyte ANSI (CP932) string: 40,000 2-byte chars (80,000 bytes) fits within 65,536-char limit without truncation;
      #    70,000 2-byte chars (140,000 bytes) truncates cleanly at 65,536 characters with 1 diagnostic.
      [Text.Encoding]::RegisterProvider([Text.CodePagesEncodingProvider]::Instance)
      $Cp932 = [Text.Encoding]::GetEncoding(932)
      $JCharBytes = $Cp932.GetBytes([string][char]0x3042) # 2 bytes in CP932 (0x82, 0xA0)
      function Invoke-Cp932LiteralCase([int]$CharCount) {
        $Buf = [byte[]]::new(1 + ($CharCount * 2) + 1)
        for ($i = 0; $i -lt $CharCount; $i++) {
          $Buf[1 + ($i * 2)] = $JCharBytes[0]
          $Buf[2 + ($i * 2)] = $JCharBytes[1]
        }
        $Entries = @(
          (New-TestOp $Script:NSIS_OPCODE_ASSIGN_VAR @(0, 1, 0)),
          (New-TestOp $Script:NSIS_OPCODE_RETURN @())
        )
        $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries, $false)
        $State = [pscustomobject]@{
          Path = $SyntheticPath; StringsBlock = $Buf; AnsiEncoding = $Cp932; LanguageTable = [pscustomobject]@{ LanguageId = 1041; StringOffsets = @() }
          VersionInfo = [pscustomobject]@{ Unicode = $false; IsV3 = $true; IsNsisBi = $false; Type = 'NSIS2'; StringRoute = 'nsis3-ansi'; VariableRoute = 'current'; CatalogProfileId = 'nsis3-standard' }
          CommandTable = $Table; Variables = @{}; UnknownVariables = [Collections.Generic.HashSet[int]]::new()
          Registry = @{}; IniFiles = @{}; IniWrites = [Collections.Generic.List[object]]::new(); CreatedShortcuts = [Collections.Generic.List[object]]::new()
          HasUnknownControlFlow = $false; ConditionalReasons = [Collections.Generic.HashSet[string]]::new()
          ShellVarContext = 'HKLM'; TargetScope = 'machine'; Metadata = @{ DefaultInstallLocation = $null }; Diagnostics = [Collections.Generic.List[string]]::new()
        }
        Import-NSISManagedEngine
        $null = [Dumplings.InstallerParsers.NSIS.NsisVm]::ExecuteCodeSegment($State, $Table, 0, 2, 1000, $false, $false)
        [pscustomobject]@{ Value = $State.Variables[0]; Diagnostics = @($State.Diagnostics) }
      }
      $MbUnder = Invoke-Cp932LiteralCase 40000
      $MbOver = Invoke-Cp932LiteralCase 70000

      [pscustomobject]@{
        Ansi     = $AnsiRes
        Exact    = $ExactRes
        Over     = $OverRes
        Fan      = $FanRes
        EmptyFan = $EmptyFanRes
        Cycle    = $CycleRes
        MbUnder  = $MbUnder
        MbOver   = $MbOver
      }
    } $SyntheticPath

    $Result.Ansi.Value.Length | Should -Be 50000
    $Result.Ansi.Value.Substring(0, 4) | Should -BeExactly 'AAAA'
    @($Result.Ansi.Diagnostics | Where-Object { $_ -like '*expansion budget*' }).Count | Should -Be 0

    $Result.Exact.Value.Length | Should -Be 65536
    @($Result.Exact.Diagnostics | Where-Object { $_ -like '*expansion budget*' }).Count | Should -Be 0

    $Result.Over.Value.Length | Should -Be 65536
    @($Result.Over.Diagnostics | Where-Object { $_ -like '*expansion budget*' }).Count | Should -Be 1

    $Result.Fan.Value.Length | Should -Be 65536
    @($Result.Fan.Diagnostics | Where-Object { $_ -like '*expansion budget*' }).Count | Should -Be 1

    $Result.EmptyFan.Value | Should -BeExactly ''
    @($Result.EmptyFan.Diagnostics | Where-Object { $_ -like '*expansion budget*' }).Count | Should -Be 1

    $Result.Cycle.Value | Should -BeExactly '$_ERROR_STRING_RECURSION_'
    @($Result.Cycle.Diagnostics | Where-Object { $_ -like '*supported depth*' }).Count | Should -Be 1

    $Result.MbUnder.Value.Length | Should -Be 40000
    $Result.MbUnder.Value[0] | Should -Be ([char]0x3042)
    @($Result.MbUnder.Diagnostics | Where-Object { $_ -like '*expansion budget*' }).Count | Should -Be 0

    $Result.MbOver.Value.Length | Should -Be 65536
    $Result.MbOver.Value[65535] | Should -Be ([char]0x3042)
    @($Result.MbOver.Diagnostics | Where-Object { $_ -like '*expansion budget*' }).Count | Should -Be 1
  }

  It 'Should maintain PowerShell and C# VM stack parity for UserInfo.dll on elevated and machine-scope routes' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $Matrix = & $Module {
      Import-NSISManagedEngine
      $StringBytes = [Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-Str([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-Op([int]$Opcode, [int[]]$Operands = @()) {
        $Full = [int[]]@($Opcode) + $Operands
        while ($Full.Count -lt 7) { $Full += 0 }
        $Raw = [uint32[]]::new(7)
        for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
      }

      $SLib = Add-Str '$PLUGINSDIR\UserInfo.dll'
      $FnOffsets = @{
        GetAccountType         = Add-Str 'GetAccountType'
        GetOriginalAccountType = Add-Str 'GetOriginalAccountType'
        GetName                = Add-Str 'GetName'
      }
      $StrBytesArr = $StringBytes.ToArray()
      $Out = [Collections.Generic.List[object]]::new()

      foreach ($Level in @('requireAdministrator', 'highestAvailable', 'asInvoker')) {
        foreach ($Scope in @('machine', 'user', '')) {
          foreach ($Fn in @('GetAccountType', 'GetOriginalAccountType', 'GetName')) {
            # PowerShell handler parity check with sentinel
            $PsStack = [Collections.Generic.List[string]]::new()
            $PsStack.Add('__sentinel__')
            $PsState = [pscustomobject]@{
              TargetScope = $Scope
              Stack       = $PsStack
              Metadata    = [ordered]@{ RequestedExecutionLevel = $Level }
            }
            $PsHandled = Invoke-NSISUserInfoPluginCall -State $PsState -FunctionName $Fn

            # C# VM parity check with sentinel
            $VmEntries = @(
              (New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SLib, $FnOffsets[$Fn], 0, 0, 1, 0))
              (New-Op $Script:NSIS_OPCODE_RETURN @())
            )
            $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$VmEntries, $false)
            $VmStack = [Collections.Generic.List[string]]::new()
            $VmStack.Add('__sentinel__')
            $VmState = [pscustomobject]@{
              Path                       = 'synth-userinfo.exe'
              StringsBlock               = $StrBytesArr
              AnsiEncoding               = [Text.Encoding]::ASCII
              LanguageTable              = $null
              VersionInfo                = [pscustomobject]@{
                Unicode = $true; IsV3 = $true; IsNsisBi = $false; Type = 'NSIS3'
                StringRoute = 'nsis3-unicode'; VariableRoute = 'current'; CatalogProfileId = 'nsis3-standard'
              }
              CommandTable               = $Table
              Variables                  = @{}
              UnknownVariables           = [Collections.Generic.HashSet[int]]::new()
              ExecFlags                  = @{}
              Stack                      = $VmStack
              Metadata                   = [ordered]@{ RequestedExecutionLevel = $Level; DefaultInstallLocation = $null; UnresolvedFields = @() }
              TargetScope                = $Scope
              TargetArchitecture         = ''
              RegistryWrites             = [Collections.Generic.List[object]]::new()
              IniFiles                   = @{}
              IniWrites                  = [Collections.Generic.List[object]]::new()
              CreatedShortcuts           = [Collections.Generic.List[object]]::new()
              Files                      = [Collections.Generic.List[string]]::new()
              ExecutedPayloads           = [Collections.Generic.List[object]]::new()
              Diagnostics                = [Collections.Generic.List[string]]::new()
              ConditionalReasons         = [Collections.Generic.HashSet[string]]::new()
              FileSystem                 = @{}
              Environment                = @{}
              Registry                   = @{}
              FileSystemComplete         = $true
              ShellVarContext            = 'HKCU'
              CommandLine                = ''
              HasUnknownControlFlow      = $false
            }
            $null = [Dumplings.InstallerParsers.NSIS.NsisVm]::ExecuteCodeSegment($VmState, $Table, 0, 100, 1000, $false, $false)

            $Out.Add([pscustomobject]@{
                Level     = $Level
                Scope     = $Scope
                Fn        = $Fn
                PsHandled = $PsHandled
                PsStack   = @($PsState.Stack)
                VmStack   = @($VmState.Stack)
              })
          }
        }
      }
      $Out.ToArray()
    }

    foreach ($Row in $Matrix) {
      $ExpectElevated = ($Row.Level -ceq 'requireAdministrator') -or ($Row.Scope -ceq 'machine')
      $ExpectedValue = if ($Row.Fn -ceq 'GetName') { '<current-user>' } else { 'Admin' }
      $ExpectedStack = if ($ExpectElevated) { @('__sentinel__', $ExpectedValue) } else { @('__sentinel__') }
      $Row.PsHandled | Should -Be $ExpectElevated -Because "$($Row.Level)/$($Row.Scope)/$($Row.Fn)"
      $Row.PsStack | Should -Be $ExpectedStack -Because "PS stack for $($Row.Level)/$($Row.Scope)/$($Row.Fn)"
      $Row.VmStack | Should -Be $ExpectedStack -Because "C# VM stack for $($Row.Level)/$($Row.Scope)/$($Row.Fn)"
    }
  }

  It 'Should resolve MultiUser.nsh highestAvailable installers using UserInfo::GetAccountType for both user and machine scopes without false InitOverrideProbe warnings' {
    $Module = Get-DumplingsInProcessTestModule NSIS
    $SyntheticPath = Join-Path $TestDrive 'synth-kde-multiuser.exe'
    [IO.File]::WriteAllBytes($SyntheticPath, [byte[]](0x4D, 0x5A))
    Mock Get-PERequestedExecutionLevel -ModuleName NSISSimulation { 'highestAvailable' }

    $Result = & $Module {
      param([string]$SyntheticPath)
      Import-NSISManagedEngine
      $StringBytes = [Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-Str([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function Add-VarRef([int]$VarIdx) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([byte[]](3, 0, (0x80 -bor $VarIdx), 0x80, 0, 0))
        return $Offset
      }
      function New-Op([int]$Opcode, [int[]]$Operands = @()) {
        $Full = [int[]]@($Opcode) + $Operands
        while ($Full.Count -lt 7) { $Full += 0 }
        $Raw = [uint32[]]::new(7)
        for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
      }

      $SLibUserInfo = Add-Str '$PLUGINSDIR\UserInfo.dll'
      $SGetAcct = Add-Str 'GetAccountType'
      $SAdmin = Add-Str 'Admin'
      $SPower = Add-Str 'Power'
      $SAllUsers = Add-Str 'AllUsers'
      $SCurrentUser = Add-Str 'CurrentUser'
      $SCmdAll = Add-Str "`"$SyntheticPath`" /S /AllUsers"
      $SCmdUser = Add-Str "`"$SyntheticPath`" /S /CurrentUser"
      $SZero = Add-Str '0'
      $SOne = Add-Str '1'
      $SMachineDir = Add-Str '%ProgramFiles%\CraftApp'
      $SUserDir = Add-Str '%LocalAppData%\Programs\CraftApp'
      $SUninstKey = Add-Str 'Software\Microsoft\Windows\CurrentVersion\Uninstall\CraftApp'
      $SDisplayNameKey = Add-Str 'DisplayName'
      $SDisplayNameVal = Add-Str 'CraftApp'
      $SDisplayVerKey = Add-Str 'DisplayVersion'
      $SDisplayVerVal = Add-Str '27.03.70'
      $SUninstStrKey = Add-Str 'UninstallString'
      $SUninstStrVal = Add-Str '"$INSTDIR\uninstall.exe"'

      # Var 45 = $MultiUser.Privileges, Var 46 = $MultiUser.InstallMode
      $VarPrivRef = Add-VarRef 45
      $VarCmdLineRef = Add-VarRef $Script:NSIS_PREDEFINED_VAR_CMDLINE

      $Entries = [Collections.Generic.List[object]]::new()
      # 0..3: AllUsers setter (AssignVar 46='AllUsers', SetShellVarContext all, INSTDIR=%ProgramFiles%\CraftApp, Return)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(46, $SAllUsers)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
      # 4..7: CurrentUser setter (AssignVar 46='CurrentUser', SetShellVarContext current, INSTDIR=%LocalAppData%\Programs\CraftApp, Return)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(46, $SCurrentUser)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
      # 8..18: .onInit (MultiUser.nsh pattern: UserInfo::GetAccountType -> pop var 45; check /CurrentUser or /AllUsers -> gate /AllUsers on Admin/Power else Quit)
      $OnInitStart = $Entries.Count # 8
      $Entries.Add((New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SLibUserInfo, $SGetAcct, 0, 0, 1, 0))) # 8
      $Entries.Add((New-Op $Script:NSIS_OPCODE_PUSH_POP @(45, 1, 0)))                                 # 9: Pop $MultiUser.Privileges
      $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdUser, 0, 13)))          # 10: if != /CurrentUser jump to 12 (1-based 13)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_CALL @(5)))                                            # 11: Call CurrentUser setter (index 4, 1-based 5)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarCmdLineRef, $SCmdAll, 0, 19)))           # 12: if != /AllUsers jump to 18 (1-based 19)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarPrivRef, $SAdmin, 16, 0)))               # 13: if == Admin jump to 15 (1-based 16)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarPrivRef, $SPower, 16, 18)))              # 14: if == Power jump to 15 else Quit at 17 (1-based 18)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_CALL @(1)))                                            # 15: Call AllUsers setter (index 0, 1-based 1)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))                                           # 16
      $Entries.Add((New-Op $Script:NSIS_OPCODE_QUIT @()))                                             # 17: Quit on insufficient privileges
      $Entries.Add((New-Op $Script:NSIS_OPCODE_CALL @(5)))                                            # 18: Default CurrentUser
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))                                           # 19
      # 20..23: Section 0 uninstall writes under SHCTX
      $SecStart = $Entries.Count # 20
      $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SDisplayNameKey, $SDisplayNameVal, 1, 1)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SDisplayVerKey, $SDisplayVerVal, 1, 1)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SUninstStrKey, $SUninstStrVal, 1, 1)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))

      $StrBytesArr = $StringBytes.ToArray()
      $BlockHeaders = @(
        [pscustomobject]@{ Offset = 0; Count = 0 }
        [pscustomobject]@{ Offset = 0; Count = 0 }
        [pscustomobject]@{ Offset = 0; Count = 0 }
        [pscustomobject]@{ Offset = 0; Count = $StrBytesArr.Length }
      )
      $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries.ToArray(), $false)
      $LayoutObj = [pscustomobject]@{ CodeOnInit = $OnInitStart; CodeOnInstSuccess = -1; HeaderOffset = 0; InstallDirectoryAutoAppend = $false; InstallDirectoryPointer = 0; LanguageTableSize = 0 }
      $FormatContext = [pscustomobject]@{
        HeaderData     = [pscustomobject]@{
          Path                    = $SyntheticPath
          HeaderBytes             = $StrBytesArr
          BlockHeaders            = $BlockHeaders
          RequestedExecutionLevel = 'highestAvailable'
        }
        HeaderBytes    = $StrBytesArr
        BlockHeaders   = $BlockHeaders
        HeaderLayout   = $LayoutObj
        Layout         = $LayoutObj
        VersionInfo    = [pscustomobject]@{
          Unicode = $true; IsV3 = $true; IsNsisBi = $false; Type = 'NSIS3'
          StringRoute = 'nsis3-unicode'; VariableRoute = 'current'; CatalogProfileId = 'nsis3-standard'
          Profile = [pscustomobject]@{ Supported = $true }; BadCommandCount = 0; HasSemanticAmbiguity = $false
        }
        CommandTable   = $Table
        StringsBlock   = $StrBytesArr
        LanguageTable  = $null
        LanguageTables = @()
        Sections       = @([pscustomobject]@{ Index = 0; NameOffset = 0; InstallTypes = 0; Flags = 1; CodeOffset = $SecStart; CodeSize = 4; SizeKb = 0 })
      }

      [pscustomobject]@{
        Untargeted = (Invoke-NSISStaticSimulation -FormatContext $FormatContext -FileSystemComplete).Metadata
        User       = (Invoke-NSISStaticSimulation -FormatContext $FormatContext -Scope user -FileSystemComplete).Metadata
        Machine    = (Invoke-NSISStaticSimulation -FormatContext $FormatContext -Scope machine -FileSystemComplete).Metadata
      }
    } $SyntheticPath

    $Result.Untargeted.RequestedExecutionLevel | Should -BeExactly 'highestAvailable'
    $Result.Untargeted.SupportedScopes | Should -Be @('user', 'machine')
    $Result.Untargeted.UserScopeSwitch | Should -BeExactly '/CurrentUser'
    $Result.Untargeted.MachineScopeSwitch | Should -BeExactly '/AllUsers'
    @($Result.Untargeted.Diagnostics | Where-Object { $_.Id -like 'NSIS.Scope.InitOverrideProbe*' }) | Should -BeNullOrEmpty

    $Result.User.RequestedExecutionLevel | Should -BeExactly 'highestAvailable'
    $Result.User.Scope | Should -BeExactly 'user'
    $Result.User.SupportedScopes | Should -Be @('user', 'machine')
    $Result.User.DefaultInstallLocation | Should -BeExactly '%LocalAppData%\Programs\CraftApp'
    @($Result.User.RegistryWrites | Where-Object IsUninstallKey).Root | Select-Object -Unique | Should -Be @('HKCU')
    @($Result.User.Diagnostics | Where-Object { $_.Id -like 'NSIS.Scope.InitOverrideProbe*' }) | Should -BeNullOrEmpty

    $Result.Machine.RequestedExecutionLevel | Should -BeExactly 'highestAvailable'
    $Result.Machine.Scope | Should -BeExactly 'machine'
    $Result.Machine.SupportedScopes | Should -Be @('user', 'machine')
    $Result.Machine.DefaultInstallLocation | Should -BeExactly '%ProgramFiles%\CraftApp'
    @($Result.Machine.RegistryWrites | Where-Object IsUninstallKey).Root | Select-Object -Unique | Should -Be @('HKLM')
    @($Result.Machine.Diagnostics | Where-Object { $_.Id -like 'NSIS.Scope.InitOverrideProbe*' }) | Should -BeNullOrEmpty
    @($Result.Machine.Diagnostics | Where-Object { $_.Message -like '*did not resolve to matching uninstall registry evidence*' }) | Should -BeNullOrEmpty
  }

  It 'Should maintain exact PowerShell and C# VM parity for UAC::_ 0 and UAC::RunElevated including post-elevation queries' {
    $Rows = InModuleScope NSISSimulation {
      Import-NSISManagedEngine
      $StringBytes = [System.Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-Str([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-Op([int]$Opcode, [int[]]$Operands = @()) {
        $Full = [int[]]@($Opcode) + $Operands
        while ($Full.Count -lt 7) { $Full += 0 }
        $Raw = [uint32[]]::new(7)
        for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
      }

      $SUac = Add-Str '$PLUGINSDIR\UAC.dll'
      $SUserInfo = Add-Str '$PLUGINSDIR\UserInfo.dll'
      $SFnDisp = Add-Str '_'
      $SFnRunElev = Add-Str 'RunElevated'
      $SFnIsAdmin = Add-Str 'IsAdmin'
      $SFnGetAcct = Add-Str 'GetAccountType'
      $S0 = Add-Str '0'
      $S2s = Add-Str '2s'
      $S3s = Add-Str '3s'
      $StrBytes = $StringBytes.ToArray()

      $Cases = @(
        @{ ExecLevel = 'requireAdministrator'; Scope = 'machine'; RegVars = [int[]]@(); ExpectElevate = $true; ExpectInner = $false }
        @{ ExecLevel = 'requireAdministrator'; Scope = 'user'; RegVars = [int[]]@(); ExpectElevate = $true; ExpectInner = $false }
        @{ ExecLevel = 'requireAdministrator'; Scope = ''; RegVars = [int[]]@(); ExpectElevate = $true; ExpectInner = $false }
        @{ ExecLevel = 'asInvoker'; Scope = 'machine'; RegVars = [int[]]@(); ExpectElevate = $true; ExpectInner = $false }
        @{ ExecLevel = 'asInvoker'; Scope = 'user'; RegVars = [int[]]@(); ExpectElevate = $false; ExpectInner = $false }
        @{ ExecLevel = 'asInvoker'; Scope = 'user'; RegVars = [int[]]@(50); ExpectElevate = $true; ExpectInner = $false }
        @{ ExecLevel = 'asInvoker'; Scope = ''; RegVars = [int[]]@(); ExpectElevate = $true; ExpectInner = $true }
      )

      function New-CleanState([string]$ExecLevel, [string]$Scope, [int[]]$RegVars, [object[]]$Entries, [int]$InitialErrFlag) {
        $St = [pscustomobject]@{
          Path                              = 'uac-parity.exe'
          StringsBlock                      = $StrBytes
          LanguageTable                     = $null
          LanguageTables                    = @()
          VersionInfo                       = [pscustomobject]@{ Unicode = $true; IsV3 = $true; Type = 'NSIS3'; VariableRoute = 'current' }
          AnsiEncoding                      = [Text.Encoding]::Latin1
          Entries                           = $Entries
          Sections                          = @()
          Variables                         = @{ 2 = 'seed-2' }
          UnknownVariables                  = [System.Collections.Generic.HashSet[int]]::new()
          Registry                          = @{}
          RegistryWrites                    = [System.Collections.Generic.List[object]]::new()
          IniFiles                          = @{}
          IniWrites                         = [System.Collections.Generic.List[object]]::new()
          CreatedShortcuts                  = [System.Collections.Generic.List[object]]::new()
          ExecutedPayloads                  = [System.Collections.Generic.List[object]]::new()
          ConditionalExtractedFiles         = [System.Collections.Generic.List[object]]::new()
          Diagnostics                       = [System.Collections.Generic.List[object]]::new()
          InformationalDiagnosticMessages   = [System.Collections.Generic.List[string]]::new()
          Stack                             = [System.Collections.Generic.List[string]]::new()
          SystemVariableStack               = [System.Collections.Generic.List[object]]::new()
          Directories                       = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          Files                             = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          FileSystem                        = @{}
          FileSystemComplete                = $false
          UnknownFileSystemPredicates       = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          UnknownProcessPredicates          = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          FileHandles                       = @{}
          NextFileHandle                    = 1
          NextTempFile                      = 1
          FindHandles                       = @{}
          NextFindHandle                    = 1
          ExecFlags                         = @{ $Script:NSIS_EXEC_FLAG_ERROR = $InitialErrFlag }
          LastExecFlags                     = @{}
          UnknownExecFlags                  = [System.Collections.Generic.HashSet[int]]::new()
          CurrentInstallType                = 0
          InstallTypeNames                  = @{}
          StatusUpdateFlag                  = 0
          ShellVarContext                   = $null
          SawMachineToUserContextTransition = $false
          SawUserToMachineContextTransition = $false
          SawShellVarContextMachine         = $false
          SawShellVarContextUser            = $false
          SawUacElevateCall                 = $false
          IsUacElevated                     = $false
          IsUacInnerInstance                = $false
          ExecutedShellVarContextIndices    = [System.Collections.Generic.HashSet[int]]::new()
          HasUnknownControlFlow             = $false
          ConditionalReasons                = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
          UnsupportedOpcodes                = [System.Collections.Generic.HashSet[int]]::new()
          UnknownEnvironment                = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          BranchPredicates                  = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
          ExploredBranchCount               = 0
          TruncatedBranchCount              = 0
          TargetArchitecture                = ''
          TargetScope                       = $Scope
          RegistryPluginScopeVariables      = $RegVars
          Environment                       = @{}
          CommandLine                       = '"uac-parity.exe"'
          Metadata                          = [ordered]@{ RequestedExecutionLevel = $ExecLevel }
        }
        $St.Stack.Add('sentinel-below')
        return $St
      }

      foreach ($Variant in @('Dispatch0', 'LegacyRunElevated')) {
        foreach ($InitErr in @(0, 1)) {
          foreach ($C in $Cases) {
            # 1. Direct PowerShell runtime handler + post-elevation queries
            $PsState = New-CleanState $C.ExecLevel $C.Scope $C.RegVars @() $InitErr
            if ($Variant -eq 'Dispatch0') {
              $PsState.Stack.Add('0')
              $null = Invoke-NSISUacPluginCall -State $PsState -FunctionName '_'
            } else {
              $null = Invoke-NSISUacPluginCall -State $PsState -FunctionName 'RunElevated'
            }
            $PsR0 = [string]$PsState.Variables[0]
            $PsR1 = [string]$PsState.Variables[1]
            $PsR2 = [string]$PsState.Variables[2]
            $PsR3 = [string]$PsState.Variables[3]
            $PsErr = [int]$PsState.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR]
            $PsErrLvl = if ($PsState.ExecFlags.ContainsKey($Script:NSIS_EXEC_FLAG_ERROR_LEVEL)) { [int]$PsState.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR_LEVEL] } else { -1 }
            $PsStackAfter = $PsState.Stack -join ','

            $PsState.Stack.Add('2s'); $null = Invoke-NSISUacPluginCall -State $PsState -FunctionName '_'; $PsPost2s = $PsState.Stack[$PsState.Stack.Count - 1]; $PsState.Stack.RemoveAt($PsState.Stack.Count - 1)
            $PsPost2sErr = [int]$PsState.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR]
            $PsState.Stack.Add('3s'); $null = Invoke-NSISUacPluginCall -State $PsState -FunctionName '_'; $PsPost3s = $PsState.Stack[$PsState.Stack.Count - 1]; $PsState.Stack.RemoveAt($PsState.Stack.Count - 1)
            $PsPost3sErr = [int]$PsState.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR]
            $null = Invoke-NSISUacPluginCall -State $PsState -FunctionName 'IsAdmin'; $PsPostIsAdmin = [string]$PsState.Variables[0]
            $CountBeforeUi = $PsState.Stack.Count
            $null = Invoke-NSISUserInfoPluginCall -State $PsState -FunctionName 'GetAccountType'
            $PsPostUi = if ($PsState.Stack.Count -gt $CountBeforeUi) { $PsState.Stack[$PsState.Stack.Count - 1] } else { '<noop>' }

            # 2. C# VM execution of the exact same sequence
            $VmEntries = [Collections.Generic.List[object]]::new()
            if ($Variant -eq 'Dispatch0') {
              $VmEntries.Add((New-Op $Script:NSIS_OPCODE_PUSH_POP @($S0, 0, 0)))
              $VmEntries.Add((New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnDisp, 0)))
            } else {
              $VmEntries.Add((New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnRunElev, 0)))
            }
            $VmEntries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $VmState = New-CleanState $C.ExecLevel $C.Scope $C.RegVars $VmEntries.ToArray() $InitErr
            $null = Invoke-NSISCodeSegment -State $VmState -Position 0
            $VmR0 = [string]$VmState.Variables[0]
            $VmR1 = [string]$VmState.Variables[1]
            $VmR2 = [string]$VmState.Variables[2]
            $VmR3 = [string]$VmState.Variables[3]
            $VmErr = [int]$VmState.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR]
            $VmErrLvl = if ($VmState.ExecFlags.ContainsKey($Script:NSIS_EXEC_FLAG_ERROR_LEVEL)) { [int]$VmState.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR_LEVEL] } else { -1 }
            $VmStackAfter = $VmState.Stack -join ','

            # Post-elevation queries in C# VM (preserving IsUacElevated/IsUacInnerInstance across segment re-entry)
            $PostEntries = @(
              New-Op $Script:NSIS_OPCODE_PUSH_POP @($S2s, 0, 0)
              New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnDisp, 0)
              New-Op $Script:NSIS_OPCODE_PUSH_POP @(10, 1, 0) # $R0 = post 2s
              New-Op $Script:NSIS_OPCODE_PUSH_POP @($S3s, 0, 0)
              New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnDisp, 0)
              New-Op $Script:NSIS_OPCODE_PUSH_POP @(11, 1, 0) # $R1 = post 3s
              New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnIsAdmin, 0)
              New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUserInfo, $SFnGetAcct, 0)
              New-Op $Script:NSIS_OPCODE_RETURN @()
            )
            $VmState.Entries = $PostEntries
            $VmCountBeforeUi = $VmState.Stack.Count
            $null = Invoke-NSISCodeSegment -State $VmState -Position 0
            $VmPostUi = if ($VmState.Stack.Count -gt $VmCountBeforeUi) { $VmState.Stack[$VmState.Stack.Count - 1] } else { '<noop>' }
            $VmPostErr = [int]$VmState.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR]

            [pscustomobject]@{
              Label         = "$Variant/InitErr=$InitErr/$($C.ExecLevel)/$($C.Scope)/Indep=$($C.RegVars.Count)"
              Variant       = $Variant
              InitErr       = $InitErr
              ExpectElevate = $C.ExpectElevate
              ExpectInner   = $C.ExpectInner
              PsSig         = "$PsR0|$PsR1|$PsR2|$PsR3|$PsErr|$PsErrLvl|$PsStackAfter|$($PsState.SawUacElevateCall)|$($PsState.IsUacElevated)|$($PsState.IsUacInnerInstance)|$PsPost2s|$PsPost2sErr|$PsPost3s|$PsPost3sErr|$PsPostIsAdmin|$PsPostUi"
              VmSig         = "$VmR0|$VmR1|$VmR2|$VmR3|$VmErr|$VmErrLvl|$VmStackAfter|$($VmState.SawUacElevateCall)|$($VmState.IsUacElevated)|$($VmState.IsUacInnerInstance)|$([string]$VmState.Variables[10])|0|$([string]$VmState.Variables[11])|$VmPostErr|$([string]$VmState.Variables[0])|$VmPostUi"
            }
          }
        }
      }
    }

    foreach ($Row in $Rows) {
      $Row.PsSig | Should -BeExactly $Row.VmSig -Because "PS and C# VM must match for $($Row.Label)"
      $Exp0 = if ($Row.ExpectElevate) { '0' } else { '1223' }
      $Exp1 = if ($Row.ExpectElevate) { '2' } elseif ($Row.Variant -eq 'Dispatch0') { '0' } else { '1' }
      $Exp2 = if ($Row.Variant -eq 'Dispatch0') { '1223' } else { 'seed-2' }
      $Exp3 = if ($Row.ExpectElevate) { '1' } else { '0' }
      $ExpErr = if ($Row.Variant -eq 'Dispatch0') { if ($Row.ExpectElevate) { 0 } else { 1 } } else { $Row.InitErr }
      $ExpErrLvl = if ($Row.Variant -eq 'Dispatch0') { 1223 } else { -1 }
      $Exp2s = if ($Row.ExpectElevate) { '1' } else { '0' }
      $Exp3s = if ($Row.ExpectInner) { '1' } else { '0' }
      $ExpUi = if ($Row.ExpectElevate) { 'Admin' } else { '<noop>' }
      $Expected = "$Exp0|$Exp1|$Exp2|$Exp3|$ExpErr|$ExpErrLvl|sentinel-below|True|$($Row.ExpectElevate)|$($Row.ExpectInner)|$Exp2s|0|$Exp3s|0|$Exp2s|$ExpUi"
      $Row.VmSig | Should -BeExactly $Expected -Because "Contract mismatch for $($Row.Label)"
    }
  }

  It 'Should preserve privilege uncertainty across mixed conditional-elevation branch joins in both VMs' {
    $Result = InModuleScope NSISSimulation {
      Import-NSISManagedEngine
      $StringBytes = [System.Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-Str([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function Add-VarRef([int]$VarIndex) {
        $Offset = [int]($StringBytes.Count / 2)
        $Encoded = 0x8000 -bor $VarIndex
        $StringBytes.AddRange([byte[]]@(0x03, 0x00, [byte]($Encoded -band 0xFF), [byte](($Encoded -shr 8) -band 0xFF), 0x00, 0x00))
        return $Offset
      }
      function New-Op([int]$Opcode, [int[]]$Operands = @()) {
        $Full = [int[]]@($Opcode) + $Operands
        while ($Full.Count -lt 7) { $Full += 0 }
        $Raw = [uint32[]]::new(7)
        for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
      }

      $SProbe = Add-Str 'C:\unknown-elev-gate.flag'
      $SUac = Add-Str '$PLUGINSDIR\UAC.dll'
      $SUserInfo = Add-Str '$PLUGINSDIR\UserInfo.dll'
      $SSysDll = Add-Str '$PLUGINSDIR\System.dll'
      $SFnDisp = Add-Str '_'
      $SFnIsAdmin = Add-Str 'IsAdmin'
      $SFnGetAcct = Add-Str 'GetAccountType'
      $SFnStore = Add-Str 'Store'
      $SR5 = Add-Str 'r5'
      $S0 = Add-Str '0'
      $S1 = Add-Str '1'
      $S2s = Add-Str '2s'
      $S3s = Add-Str '3s'
      $SSentinel = Add-Str 'below-userinfo'
      $SRegKey = Add-Str 'Software\JoinTest'
      $SRegName = Add-Str 'Branch'
      $SElevVal = Add-Str 'Elevated'
      $SStdVal = Add-Str 'Standard'
      $SSysElevVal = Add-Str 'SysElevated'
      $SSysStdVal = Add-Str 'SysStandard'
      $Var4Ref = Add-VarRef 4
      $Var5Ref = Add-VarRef 5
      $StrBytes = $StringBytes.ToArray()

      # Segment 1: IfFileExists forks: Present -> skip UAC (index 3), Absent -> UAC::_('0') (index 1..2) -> Return (index 3)
      $Seg1 = @(
        New-Op $Script:NSIS_OPCODE_IF_FILE_EXISTS @($SProbe, 4, 0) # 1-based 4 -> index 3 (skip elevation)
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($S0, 0, 0)
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnDisp, 0)
        New-Op $Script:NSIS_OPCODE_RETURN @()
      )
      $HklmInt = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$Script:NSIS_REG_ROOT_HKLM), 0)
      $HkcuInt = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$Script:NSIS_REG_ROOT_HKCU), 0)
      # Segment 2: 2s -> Pop $4 -> StrCmp $4 "1", 2s -> System::Store "r5" -> StrCmp $5 "1" (both branches!), plus 3s, IsAdmin, and sentinel + UserInfo::GetAccountType -> Pop $12
      $Seg2 = @(
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($S2s, 0, 0)                                          # 0
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnDisp, 0)                              # 1
        New-Op $Script:NSIS_OPCODE_PUSH_POP @(4, 1, 0)                                             # 2: Pop $4 (unknown!)
        New-Op $Script:NSIS_OPCODE_STR_CMP @($Var4Ref, $S1, 5, 7)                                  # 3: == "1" -> 4 (1-based 5), != -> 6 (1-based 7)
        New-Op $Script:NSIS_OPCODE_WRITE_REG @($HklmInt, $SRegKey, $SRegName, $SElevVal, 1, 1)     # 4: Elevated branch
        New-Op $Script:NSIS_OPCODE_JUMP @(8)                                                       # 5: -> 7 (1-based 8)
        New-Op $Script:NSIS_OPCODE_WRITE_REG @($HkcuInt, $SRegKey, $SRegName, $SStdVal, 1, 1)      # 6: Standard branch
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($S2s, 0, 0)                                          # 7
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnDisp, 0)                              # 8
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($SR5, 0, 0)                                          # 9: push "r5"
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SSysDll, $SFnStore, 0)                          # 10: System::Store "r5" -> $5 unknown!
        New-Op $Script:NSIS_OPCODE_STR_CMP @($Var5Ref, $S1, 13, 15)                                # 11: == "1" -> 12 (1-based 13), != -> 14 (1-based 15)
        New-Op $Script:NSIS_OPCODE_WRITE_REG @($HklmInt, $SRegKey, $SRegName, $SSysElevVal, 1, 1)  # 12: SysElevated branch
        New-Op $Script:NSIS_OPCODE_JUMP @(16)                                                      # 13: -> 15 (1-based 16)
        New-Op $Script:NSIS_OPCODE_WRITE_REG @($HkcuInt, $SRegKey, $SRegName, $SSysStdVal, 1, 1)   # 14: SysStandard branch
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($S3s, 0, 0)                                          # 15
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnDisp, 0)                              # 16
        New-Op $Script:NSIS_OPCODE_PUSH_POP @(11, 1, 0)                                            # 17: Pop $R1 (3s unknown!)
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUac, $SFnIsAdmin, 0)                           # 18: $0 unknown!
        New-Op $Script:NSIS_OPCODE_PUSH_POP @($SSentinel, 0, 0)                                    # 19: push sentinel below UserInfo
        New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUserInfo, $SFnGetAcct, 0)                      # 20: pushes unknown ($null)
        New-Op $Script:NSIS_OPCODE_PUSH_POP @(12, 1, 0)                                            # 21: Pop $R2 (unknown; sentinel remains!)
        New-Op $Script:NSIS_OPCODE_RETURN @()                                                      # 22
      )

      function New-JoinVmState([object[]]$Entries) {
        [pscustomobject]@{
          Path                              = 'uac-join.exe'
          StringsBlock                      = $StrBytes
          LanguageTable                     = $null
          LanguageTables                    = @()
          VersionInfo                       = [pscustomobject]@{ Unicode = $true; IsV3 = $true; Type = 'NSIS3'; VariableRoute = 'current' }
          AnsiEncoding                      = [Text.Encoding]::Latin1
          Entries                           = $Entries
          Sections                          = @()
          Variables                         = @{}
          UnknownVariables                  = [System.Collections.Generic.HashSet[int]]::new()
          Registry                          = @{}
          RegistryWrites                    = [System.Collections.Generic.List[object]]::new()
          IniFiles                          = @{}
          IniWrites                         = [System.Collections.Generic.List[object]]::new()
          CreatedShortcuts                  = [System.Collections.Generic.List[object]]::new()
          ExecutedPayloads                  = [System.Collections.Generic.List[object]]::new()
          ConditionalExtractedFiles         = [System.Collections.Generic.List[object]]::new()
          Diagnostics                       = [System.Collections.Generic.List[object]]::new()
          InformationalDiagnosticMessages   = [System.Collections.Generic.List[string]]::new()
          Stack                             = [System.Collections.Generic.List[string]]::new()
          SystemVariableStack               = [System.Collections.Generic.List[object]]::new()
          Directories                       = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          Files                             = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          FileSystem                        = @{}
          FileSystemComplete                = $false
          UnknownFileSystemPredicates       = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          UnknownProcessPredicates          = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          FileHandles                       = @{}
          NextFileHandle                    = 1
          NextTempFile                      = 1
          FindHandles                       = @{}
          NextFindHandle                    = 1
          ExecFlags                         = @{}
          LastExecFlags                     = @{}
          UnknownExecFlags                  = [System.Collections.Generic.HashSet[int]]::new()
          CurrentInstallType                = 0
          InstallTypeNames                  = @{}
          StatusUpdateFlag                  = 0
          ShellVarContext                   = $null
          SawMachineToUserContextTransition = $false
          SawUserToMachineContextTransition = $false
          SawShellVarContextMachine         = $false
          SawShellVarContextUser            = $false
          SawUacElevateCall                 = $false
          IsUacElevated                     = $false
          IsUacInnerInstance                = $false
          ExecutedShellVarContextIndices    = [System.Collections.Generic.HashSet[int]]::new()
          HasUnknownControlFlow             = $false
          ConditionalReasons                = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
          UnsupportedOpcodes                = [System.Collections.Generic.HashSet[int]]::new()
          UnknownEnvironment                = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          BranchPredicates                  = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
          ExploredBranchCount               = 0
          TruncatedBranchCount              = 0
          TargetArchitecture                = ''
          TargetScope                       = ''
          RegistryPluginScopeVariables      = [int[]]@()
          Environment                       = @{}
          CommandLine                       = '"uac-join.exe"'
          Metadata                          = [ordered]@{ RequestedExecutionLevel = 'asInvoker' }
        }
      }

      $VmState = New-JoinVmState $Seg1
      $null = Invoke-NSISCodeSegment -State $VmState -Position 0
      $AfterJoinElev = $VmState.IsUacElevated
      $AfterJoinInner = $VmState.IsUacInnerInstance
      $AfterJoinSaw = $VmState.SawUacElevateCall

      # Reset HasUnknownControlFlow to prove Segment 2 queries propagate uncertainty & fork StrCmp
      $VmState.HasUnknownControlFlow = $false
      $VmState.ConditionalReasons.Clear()
      $VmState.Entries = $Seg2
      $null = Invoke-NSISCodeSegment -State $VmState -Position 0

      # Exercise PowerShell Merge-NSISExecutionStates directly on elevated vs non-elevated states
      $PsBranchElev = New-JoinVmState @()
      $PsBranchElev.Stack.Add('0')
      $null = Invoke-NSISUacPluginCall -State $PsBranchElev -FunctionName '_'
      $PsBranchPlain = New-JoinVmState @()
      $PsMerged = New-JoinVmState @()
      Merge-NSISExecutionStates -Target $PsMerged -State @($PsBranchElev, $PsBranchPlain)

      $PsMergedElev = $PsMerged.IsUacElevated
      $PsMergedInner = $PsMerged.IsUacInnerInstance
      $PsMerged.Stack.Add('2s'); $null = Invoke-NSISUacPluginCall -State $PsMerged -FunctionName '_'
      $null = Invoke-NSISEntry -State $PsMerged -Entry (New-Op $Script:NSIS_OPCODE_PUSH_POP @(4, 1, 0))
      $PsMerged.Stack.Add('3s'); $null = Invoke-NSISUacPluginCall -State $PsMerged -FunctionName '_'
      $PsMerged.Stack.Add('r5'); $null = Invoke-NSISSystemPluginCall -State $PsMerged -FunctionName 'Store'
      $null = Invoke-NSISUacPluginCall -State $PsMerged -FunctionName 'IsAdmin'
      $PsMerged.Stack.Add('below-userinfo')
      $null = Invoke-NSISUserInfoPluginCall -State $PsMerged -FunctionName 'GetAccountType'
      $null = Invoke-NSISEntry -State $PsMerged -Entry (New-Op $Script:NSIS_OPCODE_PUSH_POP @(12, 1, 0))
      $PsSentinelAfter = $PsMerged.Stack[$PsMerged.Stack.Count - 1]

      [pscustomobject]@{
        AfterJoinElev    = $AfterJoinElev
        AfterJoinInner   = $AfterJoinInner
        AfterJoinSaw     = $AfterJoinSaw
        VmBranchValues   = @($VmState.RegistryWrites | ForEach-Object { "$($_.Root):$($_.Value)" } | Sort-Object -Unique)
        VmVar4Unknown    = $VmState.UnknownVariables.Contains(4)
        VmVar5Unknown    = $VmState.UnknownVariables.Contains(5)
        VmVar11Unknown   = $VmState.UnknownVariables.Contains(11)
        VmVar0Unknown    = $VmState.UnknownVariables.Contains(0)
        VmVar12Unknown   = $VmState.UnknownVariables.Contains(12)
        VmStackTop       = if ($VmState.Stack.Count -gt 0) { $VmState.Stack[$VmState.Stack.Count - 1] } else { $null }
        VmUnknownFlow    = $VmState.HasUnknownControlFlow
        PsMergedElev     = $PsMergedElev
        PsMergedInner    = $PsMergedInner
        PsVar4Unknown    = $PsMerged.UnknownVariables.Contains(4)
        PsVar5Unknown    = $PsMerged.UnknownVariables.Contains(5)
        PsVar12Unknown   = $PsMerged.UnknownVariables.Contains(12)
        PsSentinelAfter  = $PsSentinelAfter
        PsVar0Unknown    = $PsMerged.UnknownVariables.Contains(0)
        PsUnknownFlow    = $PsMerged.HasUnknownControlFlow
      }
    }

    $Result.AfterJoinElev | Should -BeNullOrEmpty
    $Result.AfterJoinInner | Should -BeNullOrEmpty
    $Result.AfterJoinSaw | Should -BeTrue
    $Result.VmBranchValues | Should -Be @('HKCU:Standard', 'HKCU:SysStandard', 'HKLM:Elevated', 'HKLM:SysElevated')
    $Result.VmVar4Unknown | Should -BeTrue
    $Result.VmVar5Unknown | Should -BeTrue
    $Result.VmVar11Unknown | Should -BeTrue
    $Result.VmVar0Unknown | Should -BeTrue
    $Result.VmVar12Unknown | Should -BeTrue
    $Result.VmStackTop | Should -BeExactly 'below-userinfo'
    $Result.VmUnknownFlow | Should -BeTrue

    $Result.PsMergedElev | Should -BeNullOrEmpty
    $Result.PsMergedInner | Should -BeNullOrEmpty
    $Result.PsVar4Unknown | Should -BeTrue
    $Result.PsVar5Unknown | Should -BeTrue
    $Result.PsVar12Unknown | Should -BeTrue
    $Result.PsSentinelAfter | Should -BeExactly 'below-userinfo'
    $Result.PsVar0Unknown | Should -BeTrue
    $Result.PsUnknownFlow | Should -BeTrue
  }

  It 'Should resolve JetBrains-style large-table asInvoker UAC_RunElevated .onInit across machine, user, and untargeted scopes' {
    $SyntheticPath = Join-Path $TestDrive 'synth-rider-uac.exe'
    [IO.File]::WriteAllBytes($SyntheticPath, [byte[]]@(0x4D, 0x5A, 0x90, 0x00))

    $Result = InModuleScope NSISSimulation -Parameters @{ SyntheticPath = $SyntheticPath } {
      Import-NSISManagedEngine
      Mock Get-PERequestedExecutionLevel -ModuleName NSISSimulation { 'asInvoker' }
      $SavedLimit = $Script:NSIS_MAX_FULL_SIMULATION_ENTRY_COUNT
      $Script:NSIS_MAX_FULL_SIMULATION_ENTRY_COUNT = 10
      try {
        $StringBytes = [System.Collections.Generic.List[byte]]::new()
        $StringBytes.AddRange([byte[]](0, 0))
        function Add-Str([string]$Text) {
          $Offset = [int]($StringBytes.Count / 2)
          $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
          return $Offset
        }
        function Add-VarRef([int]$VarIndex) {
          $Offset = [int]($StringBytes.Count / 2)
          $Encoded = 0x8000 -bor $VarIndex
          $StringBytes.AddRange([byte[]]@(0x03, 0x00, [byte]($Encoded -band 0xFF), [byte](($Encoded -shr 8) -band 0xFF), 0x00, 0x00))
          return $Offset
        }
        function New-Op([int]$Opcode, [int[]]$Operands = @()) {
          $Full = [int[]]@($Opcode) + $Operands
          while ($Full.Count -lt 7) { $Full += 0 }
          $Raw = [uint32[]]::new(7)
          for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
          [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
        }

        $SUacDll = Add-Str '$PLUGINSDIR\UAC.dll'
        $SFnDisp = Add-Str '_'
        $SZero = Add-Str '0'
        $SOne = Add-Str '1'
        $S1223 = Add-Str '1223'
        $SMachineDir = Add-Str '%ProgramFiles%\JetBrains\RiderSynth 2026.3'
        $SUserDir = Add-Str '%LocalAppData%\Programs\RiderSynth 2026.3'
        $SUninstKey = Add-Str 'Software\Microsoft\Windows\CurrentVersion\Uninstall\RiderSynth 2026.3'
        $SDisplayNameKey = Add-Str 'DisplayName'
        $SDisplayNameVal = Add-Str 'RiderSynth 2026.3'
        $SDisplayVerKey = Add-Str 'DisplayVersion'
        $SDisplayVerVal = Add-Str '263.9005.134'
        $SUninstStrKey = Add-Str 'UninstallString'
        $SUninstStrVal = Add-Str '"$INSTDIR\bin\Uninstall.exe"'

        $Var0Ref = Add-VarRef 0
        $Var1Ref = Add-VarRef 1
        $Var3Ref = Add-VarRef 3
        $VarInstDirRef = Add-VarRef $Script:NSIS_PREDEFINED_VAR_INSTDIR

        $Entries = [Collections.Generic.List[object]]::new()
        # 0..15: Rider-style .onInit (total entries > limit 10 to exercise LargeCommandTable early exit)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SMachineDir))) # 0
        $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero)))    # 1: current (HKCU)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(20, $SOne)))                                         # 2: $_20_ = 1 (HKCU)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_PUSH_POP @($SZero, 0, 0)))                                        # 3: Push "0"
        $Entries.Add((New-Op $Script:NSIS_OPCODE_REGISTER_DLL @($SUacDll, $SFnDisp, 0, 0, 1, 0)))                  # 4: UAC::_("0")
        $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($S1223, $Var0Ref, 14, 0)))                              # 5: if $0 == 1223 -> 13 (1-based 14)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($SZero, $Var0Ref, 0, 9)))                               # 6: if $0 != 0 -> 8 (Abort, 1-based 9)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($SOne, $Var1Ref, 0, 10)))                               # 7: if $1 != 1 -> 9 (1-based 10)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))                                                       # 8: Abort
        $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($SOne, $Var3Ref, 11, 9)))                               # 9: if $3 == 1 -> 10 (1-based 11) else Abort
        $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne)))     # 10: all (HKLM)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(20, $SZero)))                                        # 11: $_20_ = 0 (HKLM)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))                                                      # 12: Return (machine)
        $Entries.Add((New-Op $Script:NSIS_OPCODE_STR_CMP @($VarInstDirRef, $SMachineDir, 0, 16)))                  # 13: user fallback if INSTDIR==ProgramFiles
        $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @($Script:NSIS_PREDEFINED_VAR_INSTDIR, $SUserDir)))    # 14: INSTDIR=%LocalAppData%
        $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))                                                      # 15: Return (user)
        # 16..19: Section 0 uninstall writes under SHCTX
        $SecStart = $Entries.Count
        $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SDisplayNameKey, $SDisplayNameVal, 1, 1)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SDisplayVerKey, $SDisplayVerVal, 1, 1)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SUninstStrKey, $SUninstStrVal, 1, 1)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))

        $StrBytesArr = $StringBytes.ToArray()
        $BlockHeaders = @(
          [pscustomobject]@{ Offset = 0; Count = 0 }
          [pscustomobject]@{ Offset = 0; Count = 0 }
          [pscustomobject]@{ Offset = 0; Count = 0 }
          [pscustomobject]@{ Offset = 0; Count = $StrBytesArr.Length }
        )
        $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries.ToArray(), $false)
        $LayoutObj = [pscustomobject]@{ CodeOnInit = 0; CodeOnInstSuccess = -1; HeaderOffset = 0; InstallDirectoryAutoAppend = $false; InstallDirectoryPointer = 0; LanguageTableSize = 0 }
        $FormatContext = [pscustomobject]@{
          HeaderData     = [pscustomobject]@{
            Path                    = $SyntheticPath
            HeaderBytes             = $StrBytesArr
            BlockHeaders            = $BlockHeaders
            RequestedExecutionLevel = 'asInvoker'
          }
          HeaderBytes    = $StrBytesArr
          BlockHeaders   = $BlockHeaders
          HeaderLayout   = $LayoutObj
          Layout         = $LayoutObj
          VersionInfo    = [pscustomobject]@{
            Unicode = $true; IsV3 = $true; IsNsisBi = $false; Type = 'NSIS3'
            StringRoute = 'nsis3-unicode'; VariableRoute = 'current'; CatalogProfileId = 'nsis3-standard'
            Profile = [pscustomobject]@{ Supported = $true }; BadCommandCount = 0; HasSemanticAmbiguity = $false
          }
          CommandTable   = $Table
          StringsBlock   = $StrBytesArr
          LanguageTable  = $null
          LanguageTables = @()
          Sections       = @([pscustomobject]@{ Index = 0; NameOffset = 0; InstallTypes = 0; Flags = 1; CodeOffset = $SecStart; CodeSize = 4; SizeKb = 0 })
        }

        [pscustomobject]@{
          Machine    = Invoke-NSISStaticSimulation -FormatContext $FormatContext -Scope machine -FileSystemComplete
          User       = Invoke-NSISStaticSimulation -FormatContext $FormatContext -Scope user -FileSystemComplete
          Untargeted = Invoke-NSISStaticSimulation -FormatContext $FormatContext -FileSystemComplete
        }
      } finally {
        $Script:NSIS_MAX_FULL_SIMULATION_ENTRY_COUNT = $SavedLimit
      }
    }

    $Result.Machine.EarlyExitReason | Should -BeExactly 'LargeCommandTable'
    $Result.Machine.State.ShellVarContext | Should -BeExactly 'HKLM'
    $Result.Machine.Metadata.Scope | Should -BeExactly 'machine'
    $Result.Machine.Metadata.DefaultInstallLocation | Should -BeExactly '%ProgramFiles%\JetBrains\RiderSynth 2026.3'
    $Result.Machine.Metadata.UnresolvedFields | Should -Not -Contain 'Scope'
    $Result.Machine.Metadata.Diagnostics.Id | Should -Not -Contain 'NSIS.Simulation.LargeTableScopeUnresolved'

    $Result.User.EarlyExitReason | Should -BeExactly 'LargeCommandTable'
    $Result.User.State.ShellVarContext | Should -BeExactly 'HKCU'
    $Result.User.Metadata.Scope | Should -BeExactly 'user'
    $Result.User.Metadata.DefaultInstallLocation | Should -BeExactly '%LocalAppData%\Programs\RiderSynth 2026.3'
    $Result.User.Metadata.UnresolvedFields | Should -Not -Contain 'Scope'
    $Result.User.Metadata.Diagnostics.Id | Should -Not -Contain 'NSIS.Simulation.LargeTableScopeUnresolved'

    $Result.Untargeted.EarlyExitReason | Should -BeExactly 'LargeCommandTable'
    $Result.Untargeted.State.ShellVarContext | Should -BeExactly 'HKLM'
    $Result.Untargeted.Metadata.Scope | Should -BeExactly 'machine'
    $Result.Untargeted.Metadata.DefaultInstallLocation | Should -BeExactly '%ProgramFiles%\JetBrains\RiderSynth 2026.3'
    $Result.Untargeted.Metadata.UnresolvedFields | Should -Not -Contain 'Scope'
    $Result.Untargeted.Metadata.Diagnostics.Id | Should -Not -Contain 'NSIS.Simulation.LargeTableScopeUnresolved'
  }
}
