# SPDX-License-Identifier: GPL-3.0-or-later

function Pop-NSISStackValue {
  <#
  .SYNOPSIS
    Remove and return the value at the top of the simulated NSIS stack
  .PARAMETER State
    The mutable NSIS execution state that owns the stack
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State
  )

  if ($State.Stack.Count -eq 0) { return '' }
  $Index = $State.Stack.Count - 1
  $Value = [string]$State.Stack[$Index]
  $State.Stack.RemoveAt($Index)
  return $Value
}

function Get-NSISNativeMachineValue {
  <#
  .SYNOPSIS
    Convert a WinGet architecture into the IMAGE_FILE_MACHINE value returned by Windows
  .PARAMETER Architecture
    The target Windows architecture
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The target Windows architecture')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  switch ($Architecture) {
    'x86' { return $Script:NSIS_IMAGE_FILE_MACHINE_I386 }
    'x64' { return $Script:NSIS_IMAGE_FILE_MACHINE_AMD64 }
    'arm64' { return $Script:NSIS_IMAGE_FILE_MACHINE_ARM64 }
  }
}

function Resolve-NSISKnownFolderPath {
  <#
  .SYNOPSIS
    Resolve a compiled Windows known-folder identifier without querying the parser host shell
  .DESCRIPTION
    NSIS 3 GetKnownFolderPath and older System plug-in macros carry the same
    canonical GUID. Only installer-related folders derived from stable Windows
    environment roots are resolved. Redirectable content folders such as
    Desktop, Documents, and Downloads remain unresolved because synthesizing
    them below the parser host's profile would contradict the target machine's
    SHGetKnownFolderPath result. Unknown identifiers return an empty string,
    matching the NSIS runtime's failed-call destination.
  .PARAMETER FolderId
    The brace-delimited known-folder GUID compiled into the NSIS string table
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The brace-delimited Windows known-folder GUID')]
    [string]$FolderId
  )

  $ParsedFolderId = [guid]::Empty
  if (-not [guid]::TryParse($FolderId, [ref]$ParsedFolderId)) { return '' }
  $CanonicalFolderId = $ParsedFolderId.ToString('B').ToUpperInvariant()

  # Resolve to stable target tokens. Neither the parser process environment nor
  # SHGetKnownFolderPath describes the endpoint where the installer will run.
  $WindowsDirectory = $Script:NSIS_WINDOWS_DIRECTORY
  $SystemDirectory = $Script:NSIS_SYSTEM_DIRECTORY
  $SystemX86Directory = '%SystemRoot%\SysWOW64'
  $ProgramFiles64 = '%ProgramFiles%'
  $ProgramFilesX86 = '%ProgramFiles(x86)%'
  $CommonProgramFiles64 = '%ProgramFiles%\Common Files'
  $CommonProgramFilesX86 = '%ProgramFiles(x86)%\Common Files'
  $UserStartMenu = '%AppData%\Microsoft\Windows\Start Menu'
  $CommonStartMenu = '%ProgramData%\Microsoft\Windows\Start Menu'

  switch ($CanonicalFolderId) {
    # Application-data and machine-data roots.
    '{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}' { return '%LocalAppData%' } # FOLDERID_LocalAppData
    '{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}' { return '%AppData%' } # FOLDERID_RoamingAppData
    '{A520A1A4-1780-4FF6-BD18-167343C5AF16}' { return '%UserProfile%\AppData\LocalLow' } # FOLDERID_LocalAppDataLow
    '{62AB5D82-FDC1-4DC3-A9DD-070D1D495D97}' { return '%ProgramData%' } # FOLDERID_ProgramData
    '{5E6C858F-0E22-4760-9AFE-EA3317B67173}' { return '%UserProfile%' } # FOLDERID_Profile

    # Windows and system roots.
    '{F38BF404-1D43-42F2-9305-67DE0B28FC23}' { return $WindowsDirectory } # FOLDERID_Windows
    '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}' { return $SystemDirectory } # FOLDERID_System
    '{D65231B0-B2F1-4857-A4CE-A8E7C6EA7D27}' { return $SystemX86Directory } # FOLDERID_SystemX86
    '{FD228CB7-AE11-4AE3-864C-16F3910AB8FE}' { return Join-Path $WindowsDirectory 'Fonts' } # FOLDERID_Fonts

    # Program Files and Common Files variants. Generic IDs use the native
    # Program Files roots, while explicit X86/X64 IDs retain their bitness.
    '{905E63B6-C1BF-494E-B29C-65B732D3D21A}' { return [string]$ProgramFiles64 } # FOLDERID_ProgramFiles
    '{7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E}' { return [string]$ProgramFilesX86 } # FOLDERID_ProgramFilesX86
    '{6D809377-6AF0-444B-8957-A3773F02200E}' { return [string]$ProgramFiles64 } # FOLDERID_ProgramFilesX64
    '{F7F1ED05-9F6D-47A2-AAAE-29D317C6F066}' { return [string]$CommonProgramFiles64 } # FOLDERID_ProgramFilesCommon
    '{DE974D24-D9C6-4D3E-BF91-F4455120B917}' { return [string]$CommonProgramFilesX86 } # FOLDERID_ProgramFilesCommonX86
    '{6365D5A7-0F0D-45E5-87F6-0DA56B6A4F7D}' { return [string]$CommonProgramFiles64 } # FOLDERID_ProgramFilesCommonX64
    $Script:NSIS_FOLDER_ID_USER_PROGRAM_FILES { return '%LocalAppData%\Programs' }
    '{BCBD3057-CA5C-4622-B42D-BC56DB0AE516}' { return '%LocalAppData%\Programs\Common' } # FOLDERID_UserProgramFilesCommon

    # Per-user Start Menu folders.
    '{625B53C3-AB48-4EC1-BA1F-A1EF4146FC19}' { return [string]$UserStartMenu } # FOLDERID_StartMenu
    '{A77F5D77-2E2B-44C3-A6A2-ABA601054A51}' { return "$UserStartMenu\Programs" } # FOLDERID_Programs
    '{B97D20BB-F46A-4C97-BA10-5E3608430854}' { return "$UserStartMenu\Programs\Startup" } # FOLDERID_Startup
    '{724EF170-A42D-4FEF-9F26-B60E846FBA4F}' { return "$UserStartMenu\Programs\Administrative Tools" } # FOLDERID_AdminTools

    # All-users Start Menu folders.
    '{A4115719-D62E-491D-AA7C-E74B8BE3B067}' { return [string]$CommonStartMenu } # FOLDERID_CommonStartMenu
    '{0139D44E-6AFE-49F2-8690-3DAFCAE6FFB8}' { return "$CommonStartMenu\Programs" } # FOLDERID_CommonPrograms
    '{82A5EA35-D9CD-47C5-9629-E15D2F714E6E}' { return "$CommonStartMenu\Programs\Startup" } # FOLDERID_CommonStartup
    '{D0384E7D-BAC3-4797-8F14-CBA229B392B5}' { return "$CommonStartMenu\Programs\Administrative Tools" } # FOLDERID_CommonAdminTools
    default { return '' }
  }
}

function Get-NSISOsInfoMemoryValue {
  <#
  .SYNOPSIS
    Resolve source-generated GetWinVer reads from the NSIS runtime ABI block
  .DESCRIPTION
    NSIS compiles GetWinVer to EW_GETOSINFO/READMEMORY against an eight-byte
    osinfo record following fourteen 32-bit execution flags. Dumplings models
    the Windows 10 1809 baseline supported by WinGet instead of leaking the
    parser host's OS version into static installer control flow. Arbitrary
    ReadMemory addresses and unrecognized byte ranges remain unresolved.
  .PARAMETER Address
    The compiled source address; zero is NSIS ABI_OSINFOADDRESS
  .PARAMETER Specification
    Packed byte count in bits 0..7 and osinfo byte offset in bits 24..31
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The compiled memory address')]
    [long]$Address,

    [Parameter(Mandatory, HelpMessage = 'The packed byte-count and osinfo offset')]
    [uint32]$Specification
  )

  if ($Address -ne 0) { return $null }
  $ByteCount = [int]($Specification -band 0xFF)
  $FieldOffset = [int]($Specification -shr 24) - $Script:NSIS_ABI_OS_INFO_OFFSET

  # This mirrors little-endian mini_memcpy from NSIS exec.c. The two-byte
  # major/minor form starts at WVMin, so major occupies the high byte.
  switch ("$FieldOffset`:$ByteCount") {
    '0:4' { return [string]$Script:NSIS_TARGET_WINDOWS_BUILD }
    '4:1' { return [string]$Script:NSIS_TARGET_WINDOWS_PRODUCT }
    '5:1' { return [string]$Script:NSIS_TARGET_WINDOWS_SERVICE_PACK }
    '6:1' { return [string]$Script:NSIS_TARGET_WINDOWS_MINOR }
    '7:1' { return [string]$Script:NSIS_TARGET_WINDOWS_MAJOR }
    '6:2' { return [string](($Script:NSIS_TARGET_WINDOWS_MAJOR -shl 8) -bor $Script:NSIS_TARGET_WINDOWS_MINOR) }
    default { return $null }
  }
}

function Resolve-NSISRegistryPluginPath {
  <#
  .SYNOPSIS
    Split an Instructor Registry plug-in path into a canonical hive and key.
  .DESCRIPTION
    The plug-in accepts long and abbreviated Windows hive names followed by a
    backslash and key. Invalid or dynamically unresolved roots return null so
    static simulation never invents a target hive.
  .PARAMETER Path
    Full registry path popped from the NSIS plug-in stack.
  #>
  [OutputType([pscustomobject])]
  param ([AllowEmptyString()][string]$Path)

  $Value = $Path.Trim().TrimEnd('\')
  if ($Value -notmatch '^(?<Root>HK(?:CR|CU|LM|U|PD|CC|DD)|HKEY_(?:CLASSES_ROOT|CURRENT_USER|LOCAL_MACHINE|USERS|PERFORMANCE_DATA|CURRENT_CONFIG|DYN_DATA))\\(?<Key>.*)$') { return $null }
  # Capture both fields before the following regex switch replaces PowerShell's
  # automatic $Matches dictionary with the hive-alias match.
  $RootText = $Matches.Root
  $Key = $Matches.Key
  $Root = switch -Regex ($RootText) {
    '^(?:HKCR|HKEY_CLASSES_ROOT)$' { 'HKCR'; break }
    '^(?:HKCU|HKEY_CURRENT_USER)$' { 'HKCU'; break }
    '^(?:HKLM|HKEY_LOCAL_MACHINE)$' { 'HKLM'; break }
    '^(?:HKU|HKEY_USERS)$' { 'HKU'; break }
    '^(?:HKPD|HKEY_PERFORMANCE_DATA)$' { 'HKPD'; break }
    '^(?:HKCC|HKEY_CURRENT_CONFIG)$' { 'HKCC'; break }
    '^(?:HKDD|HKEY_DYN_DATA)$' { 'HKDD'; break }
  }
  if (-not $Root) { return $null }
  return [pscustomobject]@{ Root = $Root; Key = $Key.TrimStart('\') }
}

function Add-NSISRegistryPluginWrite {
  <#
  .SYNOPSIS
    Project one source-backed Registry::_Write call into virtual registry evidence.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Path
    Full registry path containing the hive and key.
  .PARAMETER Name
    Registry value name.
  .PARAMETER Value
    Registry value data.
  .PARAMETER Type
    Registry plug-in type name such as REG_SZ or REG_DWORD.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [AllowEmptyString()][string]$Path,
    [AllowEmptyString()][string]$Name,
    [AllowEmptyString()][string]$Value,
    [AllowEmptyString()][string]$Type
  )

  $Target = Resolve-NSISRegistryPluginPath -Path $Path
  $RegistryType = $Type.Trim().ToUpperInvariant()
  if (-not $Target -or $RegistryType -notmatch '^REG_(?:BINARY|DWORD|DWORD_BIG_ENDIAN|EXPAND_SZ|MULTI_SZ|NONE|SZ|LINK|RESOURCE_LIST|FULL_RESOURCE_DESCRIPTOR|RESOURCE_REQUIREMENTS_LIST|QWORD)$') { return $false }

  $Write = [pscustomobject]@{
    Root           = $Target.Root
    Key            = $Target.Key
    Name           = $Name
    Value          = $Value
    Type           = $RegistryType
    RawType        = $RegistryType
    RegistryType   = $RegistryType
    IsUninstallKey = $Target.Key -match $Script:NSIS_UNINSTALL_KEY_PATTERN
    Opcode         = $Script:NSIS_OPCODE_REGISTER_DLL
    RawOpcode      = $Script:NSIS_OPCODE_REGISTER_DLL
    Conditional    = [bool]$State.HasUnknownControlFlow
    Provenance     = [string[]]@($State.ConditionalReasons)
    Source         = 'RegistryPlugin'
  }
  $State.RegistryWrites.Add($Write)
  if ($Write.Conditional) {
    $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + @('RegistryWrites', 'AppsAndFeaturesEntries') | Select-Object -Unique)
  }
  Set-NSISRegistryValue -State $State -Root $Target.Root -Key $Target.Key -Name $Name -Value $Value
  return $true
}

function Invoke-NSISRegistryPluginCall {
  <#
  .SYNOPSIS
    Simulate deterministic Instructor Registry plug-in stack operations.
  .DESCRIPTION
    Implements the published v4.2 plug-in contracts used for ARP registration
    without loading the extracted DLL or consulting the parser host registry.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER FunctionName
    Export invoked by the compiled EW_REGISTERDLL command.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][string]$FunctionName
  )

  switch ($FunctionName.ToLowerInvariant()) {
    '_write' {
      $Path = Pop-NSISStackValue -State $State
      $Name = Pop-NSISStackValue -State $State
      $Value = Pop-NSISStackValue -State $State
      $Type = Pop-NSISStackValue -State $State
      $Succeeded = Add-NSISRegistryPluginWrite -State $State -Path $Path -Name $Name -Value $Value -Type $Type
      $State.Stack.Add($Succeeded ? '0' : '-1')
      return $true
    }
    '_read' {
      $Path = Pop-NSISStackValue -State $State
      $Name = Pop-NSISStackValue -State $State
      $Target = Resolve-NSISRegistryPluginPath -Path $Path
      $Exists = $Target -and $State.Registry.ContainsKey($Target.Root) -and $State.Registry[$Target.Root].ContainsKey($Target.Key) -and $State.Registry[$Target.Root][$Target.Key].ContainsKey($Name)
      $Type = ''
      $Value = ''
      if ($Exists) {
        $Value = Get-NSISRegistryValue -State $State -Root $Target.Root -Key $Target.Key -Name $Name
        for ($Index = $State.RegistryWrites.Count - 1; $Index -ge 0; $Index--) {
          $Write = $State.RegistryWrites[$Index]
          if ($Write.Root -ieq $Target.Root -and $Write.Key -ieq $Target.Key -and $Write.Name -ieq $Name) { $Type = [string]$Write.Type; break }
        }
        if (-not $Type) { $Type = 'REG_SZ' }
      }
      # registry.c pushes type first and value second, making value the first
      # result consumed by the macro's following Pop instruction.
      $State.Stack.Add($Type)
      $State.Stack.Add($Value)
      return $true
    }
    '_keyexists' {
      $Target = Resolve-NSISRegistryPluginPath -Path (Pop-NSISStackValue -State $State)
      $Exists = $Target -and $State.Registry.ContainsKey($Target.Root) -and $State.Registry[$Target.Root].ContainsKey($Target.Key)
      $State.Stack.Add($Exists ? '0' : '-1')
      return $true
    }
    '_createkey' {
      $Target = Resolve-NSISRegistryPluginPath -Path (Pop-NSISStackValue -State $State)
      if (-not $Target) { $State.Stack.Add('-1'); return $true }
      if (-not $State.Registry.ContainsKey($Target.Root)) { $State.Registry[$Target.Root] = @{} }
      $Existed = $State.Registry[$Target.Root].ContainsKey($Target.Key)
      if (-not $Existed) { $State.Registry[$Target.Root][$Target.Key] = @{} }
      $State.Stack.Add($Existed ? '1' : '0')
      return $true
    }
    '_deletevalue' {
      $Path = Pop-NSISStackValue -State $State
      $Name = Pop-NSISStackValue -State $State
      $Target = Resolve-NSISRegistryPluginPath -Path $Path
      if ($Target) { Remove-NSISRegistryValue -State $State -Root $Target.Root -Key $Target.Key -Name $Name }
      $State.Stack.Add($Target ? '0' : '-1')
      return $true
    }
    { $_ -in @('_deletekey', '_deletekeyempty') } {
      $Target = Resolve-NSISRegistryPluginPath -Path (Pop-NSISStackValue -State $State)
      if ($Target) { Remove-NSISRegistryValue -State $State -Root $Target.Root -Key $Target.Key -Name '' }
      $State.Stack.Add($Target ? '0' : '-1')
      return $true
    }
    '_unload' { return $true }
    default { return $false }
  }
}

function Get-NSISRegistryPluginScopeVariable {
  <#
  .SYNOPSIS
    Locate variables that select HKCU or HKLM for Registry plug-in ARP writes.
  .DESCRIPTION
    Some dual-scope installers build the complete uninstall path on the stack
    and call Registry::_Write instead of using SetShellVarContext and
    EW_WRITEREG. A variable is accepted only when it is referenced by the path
    immediately pushed before a validated _Write call and has explicit HKCU and
    HKLM assignments in the compiled command table.
  .PARAMETER State
    Mutable NSIS simulation state containing normalized commands and strings.
  #>
  [OutputType([int[]])]
  param ([Parameter(Mandatory)][pscustomobject]$State)

  Import-NSISManagedEngine
  $Table = Get-NSISStateCommandTable -State $State
  return [int[]]([Dumplings.InstallerParsers.NSIS.NsisVm]::FindRegistryPluginScopeVariables($State, $Table))
}

function Set-NSISRegistryPluginScope {
  <#
  .SYNOPSIS
    Select the explicit Registry plug-in root for a caller-requested scope.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER VariableIndex
    Variables proven by Get-NSISRegistryPluginScopeVariable to select both
    supported uninstall hives.
  .PARAMETER Scope
    Requested user or machine installation route.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][int[]]$VariableIndex,
    [Parameter(Mandatory)][ValidateSet('user', 'machine')][string]$Scope
  )

  $Root = if ($Scope -eq 'machine') { 'HKLM' } else { 'HKCU' }
  foreach ($Index in $VariableIndex) { Set-NSISVariableValue -State $State -Index $Index -Value $Root }
  $ContextValue = if ($Scope -eq 'machine') { 1 } else { 0 }
  $State.ExecFlags[$Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT] = $ContextValue
  $State.ShellVarContext = $Root
}

function Invoke-NSISSystemPluginCall {
  <#
  .SYNOPSIS
    Simulate deterministic NSIS System plug-in operations used by installer scripts
  .DESCRIPTION
    NSIS compiles System::Call arguments as stack pushes followed by EW_REGISTERDLL.
    This helper consumes those arguments where the plug-in would and models the
    known-folder and Windows architecture APIs used by electron-builder and
    x64.nsh. System::Store is also modeled because electron-builder protects
    its temporary registers around the legacy Windows 7 known-folder path.
    Other calls receive empty outputs rather than values derived from the
    parser host.
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER FunctionName
    The exported System plug-in function invoked by EW_REGISTERDLL
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The exported System plug-in function')]
    [string]$FunctionName
  )

  if ($FunctionName -in @('Alloc', 'StrAlloc')) {
    # Buffers.c pops a size and pushes a zero-filled GlobalAlloc pointer. The
    # simulator represents the pointer with a stable nonzero scalar; APIs that
    # receive it below project their written text back into the referenced NSIS
    # register instead of exposing parser-host memory.
    $Size = 0L
    $null = [long]::TryParse((Pop-NSISStackValue -State $State), [ref]$Size)
    $State.Stack.Add($(if ($Size -gt 0) { '65536' } else { '0' }))
    return $true
  }

  if ($FunctionName -ieq 'Free') {
    # System::Free consumes one pointer and has no script-visible output.
    $null = Pop-NSISStackValue -State $State
    return $true
  }

  if ($FunctionName -ieq 'Int64Op') {
    # System::Int64Op pops ARG1, OP, and ARG2, then pushes one result. x64.nsh
    # uses bitwise OR to combine IsWow64Process2 with its legacy fallback.
    $LeftText = Pop-NSISStackValue -State $State
    $Operator = Pop-NSISStackValue -State $State
    $RightText = if ($Operator -in @('~', '!')) { '0' } else { Pop-NSISStackValue -State $State }
    $Left = 0L
    $Right = 0L
    $null = [long]::TryParse($LeftText, [ref]$Left)
    $null = [long]::TryParse($RightText, [ref]$Right)
    $Result = switch ($Operator) {
      '|' { $Left -bor $Right }
      '||' { [long]($Left -ne 0 -or $Right -ne 0) }
      default { 0L }
    }
    $State.Stack.Add([string]$Result)
    return $true
  }

  if ($FunctionName -ieq 'Store') {
    # System::Store consumes a compact operation string. S/L save and restore
    # all general registers on the plug-in's private stack; p/r transfer one
    # numbered register through the ordinary NSIS stack. This follows
    # Contrib/System/Source/Buffers.c instead of treating Store as a no-op.
    $Command = Pop-NSISStackValue -State $State
    if (-not $State.PSObject.Properties['SystemVariableStack']) {
      $State | Add-Member -NotePropertyName SystemVariableStack -NotePropertyValue ([System.Collections.Generic.List[object]]::new())
    }

    for ($Index = 0; $Index -lt $Command.Length; $Index++) {
      switch -CaseSensitive ($Command[$Index]) {
        { $_ -in @('s', 'S') } {
          $Snapshot = [string[]]::new(20)
          for ($RegisterIndex = 0; $RegisterIndex -lt $Snapshot.Length; $RegisterIndex++) {
            $Snapshot[$RegisterIndex] = Get-NSISVariableValue -State $State -Index $RegisterIndex
          }
          $State.SystemVariableStack.Add($Snapshot)
        }
        { $_ -in @('l', 'L') } {
          if ($State.SystemVariableStack.Count -eq 0) { continue }
          $SnapshotIndex = $State.SystemVariableStack.Count - 1
          $Snapshot = $State.SystemVariableStack[$SnapshotIndex]
          $State.SystemVariableStack.RemoveAt($SnapshotIndex)
          for ($RegisterIndex = 0; $RegisterIndex -lt 20; $RegisterIndex++) {
            # These indexes are exactly $0-$9 and $R0-$R9, so restoring them
            # cannot alter predefined paths such as $INSTDIR or $OUTDIR.
            $State.Variables[$RegisterIndex] = [string]$Snapshot[$RegisterIndex]
          }
        }
        { $_ -in @('p', 'P') } {
          if ($Index + 1 -ge $Command.Length -or -not [char]::IsDigit($Command[$Index + 1])) { continue }
          $RegisterIndex = [int][char]::GetNumericValue($Command[++$Index])
          if ($_ -ceq 'P') { $RegisterIndex += 10 }
          $State.Stack.Add((Get-NSISVariableValue -State $State -Index $RegisterIndex))
        }
        { $_ -in @('r', 'R') } {
          if ($Index + 1 -ge $Command.Length -or -not [char]::IsDigit($Command[$Index + 1])) { continue }
          $RegisterIndex = [int][char]::GetNumericValue($Command[++$Index])
          if ($_ -ceq 'R') { $RegisterIndex += 10 }
          if ($State.Stack.Count -gt 0) {
            $LastIdx = $State.Stack.Count - 1
            $RawVal = $State.Stack[$LastIdx]
            $State.Stack.RemoveAt($LastIdx)
            if ($null -eq $RawVal) {
              $null = $State.Variables.Remove($RegisterIndex)
              $null = $State.UnknownVariables.Add($RegisterIndex)
            } else {
              Set-NSISVariableValue -State $State -Index $RegisterIndex -Value ([string]$RawVal)
            }
          } else {
            Set-NSISVariableValue -State $State -Index $RegisterIndex -Value ''
          }
        }
      }
    }
    return $true
  }

  if ($FunctionName -ine 'Call') { return $false }
  $Command = Pop-NSISStackValue -State $State
  if ([string]::IsNullOrWhiteSpace($Command)) { return $true }

  if ($Command -match '(?i)SHELL32::SHGetKnownFolderPath\(g\s+"?(?<FolderId>\{[0-9A-F-]{36}\})"?.*\*p\s+\.r(?<PathRegister>\d+)\)i\.r(?<ResultRegister>\d+)') {
    # electron-builder resolves FOLDERID_UserProgramFiles and copies the
    # allocated result into its per-user installation root. The System plug-in
    # writes both values directly to NSIS variables; neither value is pushed.
    $KnownFolderPath = Resolve-NSISKnownFolderPath -FolderId $Matches.FolderId
    Set-NSISVariableValue -State $State -Index ([int]$Matches.PathRegister) -Value $KnownFolderPath
    Set-NSISVariableValue -State $State -Index ([int]$Matches.ResultRegister) -Value $(if ($KnownFolderPath) { '0' } else { '-2147024894' })
    return $true
  }

  if ($Command -match '(?i)KERNEL32::lstrcpynW\(w\s+\.r(?<DestinationRegister>\d+)\s*,\s*p\s+r(?<SourceRegister>\d+)') {
    # lstrcpynW writes into the destination buffer represented by the direct
    # NSIS register operand. Copy the deterministic source value without
    # attempting to model the transient native pointer.
    $SourceValue = Get-NSISVariableValue -State $State -Index ([int]$Matches.SourceRegister)
    Set-NSISVariableValue -State $State -Index ([int]$Matches.DestinationRegister) -Value $SourceValue
    return $true
  }

  if ($Command -match '(?i)OLE32::CoTaskMemFree\(') {
    # The allocation belongs to the simulated shell call; freeing it has no
    # additional script-visible output.
    return $true
  }

  if ($Command -match '(?i)kernel32::GetLogicalDriveStrings(?:W|A)?\([^)]*\)\s*i\([^,]+,\s*r(?<BufferRegister>\d+)\)') {
    # Drive enumeration depends on the target machine. Project an empty,
    # correctly terminated MULTI_SZ into the caller's buffer so metadata
    # simulation follows the no-drive-effects path instead of repeatedly
    # walking an opaque allocation that can never acquire a NUL terminator.
    Set-NSISVariableValue -State $State -Index ([int]$Matches.BufferRegister) -Value ''
    if ($Command -match '(?i)\)\s*i\.r(?<ResultRegister>\d+)') {
      Set-NSISVariableValue -State $State -Index ([int]$Matches.ResultRegister) -Value '0'
    }
    return $true
  }

  if ($Command -match '(?i)kernel32::lstrlen(?:W|A)?\([^)]*\)\s*i\(i\s+r(?<InputRegister>\d+)\)\s*\.r(?<ResultRegister>\d+)') {
    $Value = Get-NSISVariableValue -State $State -Index ([int]$Matches.InputRegister)
    Set-NSISVariableValue -State $State -Index ([int]$Matches.ResultRegister) -Value ([string]$Value.Length)
    return $true
  }

  if ($Command -match '(?i)kernel32::GetDriveType(?:W|A)?\([^)]*\)\s*i\([^)]*\)\s*\.r(?<ResultRegister>\d+)') {
    # DRIVE_UNKNOWN is the conservative result when no caller-provided target
    # filesystem can establish the drive kind.
    Set-NSISVariableValue -State $State -Index ([int]$Matches.ResultRegister) -Value '0'
    return $true
  }

  if ($Command -match '(?i)kernel32::GetCurrentProcess\(\)p\.s') {
    # The pseudo handle is only consumed by later static API emulation.
    $State.Stack.Add('-1')
    return $true
  }

  if ($Command -match '(?i)kernel32::IsWow64Process2\((?<Arguments>[^)]*)\)') {
    # Architecture-dependent calls need an explicit target. Keep the stack
    # contract deterministic when the caller requested architecture-neutral
    # metadata, but do not derive the result from the parser host.
    $Architecture = [string]$State.TargetArchitecture
    $NativeMachine = if ($Architecture) { Get-NSISNativeMachineValue -Architecture $Architecture } else { 0 }
    $Arguments = @($Matches.Arguments -split '\s*,\s*')
    if ($Arguments.Count -gt 0 -and $Arguments[0] -match '(?i)^ps$') {
      $null = Pop-NSISStackValue -State $State
    }

    # A 32-bit stub reports I386 as its process machine on x64/ARM64 and zero
    # when it runs natively on x86. The second output is the native OS machine.
    $ProcessMachine = if ($Architecture -eq 'x86') { 0 } else { $Script:NSIS_IMAGE_FILE_MACHINE_I386 }
    for ($Index = 1; $Index -lt $Arguments.Count; $Index++) {
      if ($Arguments[$Index] -notmatch '(?i)^\*[^,]*s$') { continue }
      $OutputMachine = if ($Index -eq 1) { $ProcessMachine } else { $NativeMachine }
      $State.Stack.Add([string]$OutputMachine)
    }
    return $true
  }

  if ($Command -match '(?i)kernel32::IsWow64Process\((?<Arguments>[^)]*)\)') {
    $Architecture = [string]$State.TargetArchitecture
    $Arguments = @($Matches.Arguments -split '\s*,\s*')
    if ($Arguments.Count -gt 0 -and $Arguments[0] -match '(?i)^ps$') {
      $null = Pop-NSISStackValue -State $State
    }

    # The legacy API returns FALSE for native x86 and for x86 emulation on
    # ARM64. Current x64.nsh combines it with IsWow64Process2 on ARM64.
    $IsWow64 = [int]($Architecture -eq 'x64')
    foreach ($Argument in $Arguments | Select-Object -Skip 1) {
      if ($Argument -match '(?i)^\*[^,]*s$') { $State.Stack.Add([string]$IsWow64) }
    }
    return $true
  }

  if ($Command -match '(?i)^\*0x7FFE002E\(&i2\.s\)') {
    # GetNativeMachineArchitecture reads this shared-user-data processor field
    # as the fallback on Windows versions predating IsWow64Process2.
    $Architecture = [string]$State.TargetArchitecture
    $NativeMachine = if ($Architecture) { Get-NSISNativeMachineValue -Architecture $Architecture } else { 0 }
    $State.Stack.Add([string]$NativeMachine)
    return $true
  }

  # Consume unsupported System::Call input like the real plug-in. Direct .rN
  # outputs write variables, whereas .s outputs are pushed onto the NSIS stack.
  # Preserve those contracts without fabricating values from the parser host.
  foreach ($RegisterMatch in [regex]::Matches($Command, '(?i)\.r(?<Register>\d+)')) {
    Set-NSISVariableValue -State $State -Index ([int]$RegisterMatch.Groups['Register'].Value) -Value ''
  }
  if ($Command -match '\((?<Arguments>[^)]*)\)') {
    foreach ($Argument in @($Matches.Arguments -split '\s*,\s*')) {
      if ($Argument -match '(?i)^\*[^,]*s$') { $State.Stack.Add('') }
    }
  }
  if ($Command -match '(?i)\)[a-z0-9&*]+\.s(?:\s|$)') { $State.Stack.Add('') }
  return $true
}

function Invoke-NSISUserInfoPluginCall {
  <#
  .SYNOPSIS
    Simulate deterministic outputs from the standard NSIS UserInfo plug-in
  .DESCRIPTION
    UserInfo reads the process token and pushes its result onto the NSIS stack.
    A requireAdministrator PE necessarily runs with an administrator token once
    its code starts, so GetAccountType deterministically returns Admin for every
    target scope. On an explicit machine-scope installation route (TargetScope
    = 'machine'), static analysis models an elevated launch token (aligned with
    UAC.dll on the machine route) without consulting the parser host or implying
    that an asInvoker installer can self-elevate. Account membership on user or
    untargeted routes under asInvoker or highestAvailable remains
    runtime-dependent and retains the simulator's no-op behavior.
  .PARAMETER State
    The mutable NSIS execution state whose stack receives the plug-in result
  .PARAMETER FunctionName
    The UserInfo.dll export invoked by EW_REGISTERDLL
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The exported UserInfo plug-in function')]
    [string]$FunctionName
  )

  $IsInitiallyElevated = ($State.Metadata.RequestedExecutionLevel -ieq 'requireAdministrator') -or
    ($State.TargetScope -ieq 'machine')
  $UacElevatedVal = if ($State.PSObject.Properties['IsUacElevated']) { $State.IsUacElevated } else { $false }
  if (-not $IsInitiallyElevated -and $null -eq $UacElevatedVal) {
    if ($FunctionName -in @('GetName', 'GetAccountType', 'GetOriginalAccountType')) {
      $State.Stack.Add([NullString]::Value)
      Set-NSISUnknownCondition -State $State -Reason 'UserInfo plug-in privilege query depends on conditional prior UAC elevation.'
      return $true
    }
    return $false
  }
  $IsElevated = $IsInitiallyElevated -or ($UacElevatedVal -eq $true)
  if (-not $IsElevated) { return $false }

  if ($FunctionName -ieq 'GetName') {
    # The caller normally uses GetName only to establish that UserInfo can read
    # the token. Return a stable, nonempty symbolic value so scripts that test
    # the result follow the supported Windows path without leaking the parser
    # host's actual account name.
    $State.Stack.Add('<current-user>')
    return $true
  }

  if ($FunctionName -notin @('GetAccountType', 'GetOriginalAccountType')) { return $false }

  # Static metadata analysis models an elevated Administrator token for
  # requireAdministrator PEs and explicit machine-scope installation routes.
  $State.Stack.Add('Admin')
  return $true
}

function Invoke-NSISUacPluginCall {
  <#
  .SYNOPSIS
    Simulate deterministic stack results from the NSIS UAC plug-in.
  .DESCRIPTION
    Static metadata analysis follows a successful installation route. A
    requested machine scope therefore has an elevated token. A requested user
    scope remains non-admin unless the installer has an independently selected
    Registry plug-in hive, in which case elevation and ARP scope are separate.
    No parser-host token or UAC prompt is consulted.
  .PARAMETER State
    Mutable NSIS simulation state whose stack receives plug-in results.
  .PARAMETER FunctionName
    Export invoked by the compiled plug-in call.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][string]$FunctionName
  )

  if ($FunctionName -ieq '_Unload') { return $true }
  if ($FunctionName -ieq 'GetOuterHwnd') {
    # This plug-in generation returns scalar helpers through $0 rather than
    # leaving a value on the NSIS stack.
    Set-NSISVariableValue -State $State -Index 0 -Value '0'
    return $true
  }

  $HasIndependentScopeSelector = @($State.RegistryPluginScopeVariables).Count -gt 0
  $IsInitiallyAdmin = $State.Metadata.RequestedExecutionLevel -ieq 'requireAdministrator' -or
    $State.TargetScope -ieq 'machine' -or
    ($State.TargetScope -ieq 'user' -and $HasIndependentScopeSelector)
  $UacElevatedVal = if ($State.PSObject.Properties['IsUacElevated']) { $State.IsUacElevated } else { $false }
  $UacInnerVal = if ($State.PSObject.Properties['IsUacInnerInstance']) { $State.IsUacInnerInstance } else { $false }
  $IsElevatedUnknown = (-not $IsInitiallyAdmin) -and ($null -eq $UacElevatedVal)
  $IsInnerUnknown = $null -eq $UacInnerVal
  $IsElevated = $IsInitiallyAdmin -or ($UacElevatedVal -eq $true)
  $IsInnerInstance = $UacInnerVal -eq $true
  $ShouldElevate = $IsElevated -or [string]::IsNullOrWhiteSpace([string]$State.TargetScope)

  if ($FunctionName -ieq 'RunElevated') {
    if ($State.PSObject.Properties['SawUacElevateCall']) { $State.SawUacElevateCall = $true }
    # Historical UAC::RunElevated writes $0 (Win32 error), $1 (role), and $3 (IsAdmin),
    # leaving $2 and exec_error untouched on the two modeled routes.
    if ($ShouldElevate) {
      Set-NSISVariableValue -State $State -Index 0 -Value '0'
      Set-NSISVariableValue -State $State -Index 1 -Value '2'
      Set-NSISVariableValue -State $State -Index 3 -Value '1'
      if ($State.PSObject.Properties['IsUacElevated']) { $State.IsUacElevated = $true }
      if (-not $IsInitiallyAdmin -and $State.PSObject.Properties['IsUacInnerInstance']) { $State.IsUacInnerInstance = $true }
    } else {
      Set-NSISVariableValue -State $State -Index 0 -Value '1223'
      Set-NSISVariableValue -State $State -Index 1 -Value '1'
      Set-NSISVariableValue -State $State -Index 3 -Value '0'
    }
    return $true
  }

  if ($FunctionName -ceq '_') {
    if ($State.Stack.Count -eq 0) { return $true }
    $SubCommand = [string]$State.Stack[$State.Stack.Count - 1]
    if ($SubCommand -ceq '3s') {
      $State.Stack.RemoveAt($State.Stack.Count - 1)
      Set-NSISExecutionError -State $State -Clear
      if ($IsInnerUnknown) {
        $State.Stack.Add([NullString]::Value)
        Set-NSISUnknownCondition -State $State -Reason 'UAC plug-in IsInnerInstance query depends on conditional prior UAC elevation.'
      } else {
        $State.Stack.Add($(if ($IsInnerInstance) { '1' } else { '0' }))
      }
    } elseif ($SubCommand -ceq '2s') {
      $State.Stack.RemoveAt($State.Stack.Count - 1)
      Set-NSISExecutionError -State $State -Clear
      if ($IsElevatedUnknown) {
        $State.Stack.Add([NullString]::Value)
        Set-NSISUnknownCondition -State $State -Reason 'UAC plug-in IsAdmin query depends on conditional prior UAC elevation.'
      } else {
        $State.Stack.Add($(if ($IsElevated) { '1' } else { '0' }))
      }
    } elseif ($SubCommand.StartsWith('0', [StringComparison]::Ordinal)) {
      $State.Stack.RemoveAt($State.Stack.Count - 1)
      if ($State.PSObject.Properties['SawUacElevateCall']) { $State.SawUacElevateCall = $true }
      # UAC 0.2.4c dispatcher clears exec_error on entry, sets exec_error=1 on error,
      # initializes ForkExitCode ($2) to ERROR_CANCELLED (1223), and assigns errlvl = ec ? ec : ForkExitCode.
      Set-NSISExecutionError -State $State -Clear
      if ($ShouldElevate) {
        Set-NSISVariableValue -State $State -Index 0 -Value '0'
        Set-NSISVariableValue -State $State -Index 1 -Value '2'
        Set-NSISVariableValue -State $State -Index 2 -Value '1223'
        Set-NSISVariableValue -State $State -Index 3 -Value '1'
        if ($State.PSObject.Properties['ExecFlags']) { $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR_LEVEL] = 1223 }
        if ($State.PSObject.Properties['UnknownExecFlags']) { $null = $State.UnknownExecFlags.Remove($Script:NSIS_EXEC_FLAG_ERROR_LEVEL) }
        if ($State.PSObject.Properties['IsUacElevated']) { $State.IsUacElevated = $true }
        if (-not $IsInitiallyAdmin -and $State.PSObject.Properties['IsUacInnerInstance']) { $State.IsUacInnerInstance = $true }
      } else {
        Set-NSISVariableValue -State $State -Index 0 -Value '1223'
        Set-NSISVariableValue -State $State -Index 1 -Value '0'
        Set-NSISVariableValue -State $State -Index 2 -Value '1223'
        Set-NSISVariableValue -State $State -Index 3 -Value '0'
        Set-NSISExecutionError -State $State
        if ($State.PSObject.Properties['ExecFlags']) { $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR_LEVEL] = 1223 }
        if ($State.PSObject.Properties['UnknownExecFlags']) { $null = $State.UnknownExecFlags.Remove($Script:NSIS_EXEC_FLAG_ERROR_LEVEL) }
      }
    }
    return $true
  }
  if ($FunctionName -ine 'IsAdmin') { return $false }

  if ($IsElevatedUnknown) {
    $null = $State.Variables.Remove(0)
    if ($State.PSObject.Properties['UnknownVariables']) { $null = $State.UnknownVariables.Add(0) }
    Set-NSISUnknownCondition -State $State -Reason 'UAC plug-in IsAdmin query depends on conditional prior UAC elevation.'
    return $true
  }
  Set-NSISVariableValue -State $State -Index 0 -Value $(if ($IsElevated) { '1' } else { '0' })
  return $true
}

function Invoke-NSISProcessPluginCall {
  <#
  .SYNOPSIS
    Simulate the stack contract of the standard nsProcess plug-in.
  .DESCRIPTION
    nsProcess pops a process name and pushes 0 when it finds a match or 603
    when no process matches. Static fresh-install analysis uses the latter path
    and records the process predicate so runtime validation can revisit it.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER FunctionName
    Exported nsProcess function.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][string]$FunctionName
  )

  if ($FunctionName -ieq '_Unload') { return $true }
  if ($FunctionName -notin @('_FindProcess', '_KillProcess', '_CloseProcess')) { return $false }
  $ProcessName = if ($State.Stack.Count -gt 0) { [string]$State.Stack[$State.Stack.Count - 1] } else { '' }
  if ($State.Stack.Count -gt 0) { $State.Stack.RemoveAt($State.Stack.Count - 1) }
  if ($State.PSObject.Properties['UnknownProcessPredicates'] -and -not [string]::IsNullOrWhiteSpace($ProcessName)) {
    $null = $State.UnknownProcessPredicates.Add($ProcessName)
  }
  $State.Stack.Add('603')
  return $true
}

function Get-NSISArchitectureProbeStart {
  <#
  .SYNOPSIS
    Locate the start of a compiled NSIS x64.nsh architecture probe
  .PARAMETER State
    The mutable NSIS execution state containing normalized command entries
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State
  )

  Import-NSISManagedEngine
  $Table = Get-NSISStateCommandTable -State $State
  return [Dumplings.InstallerParsers.NSIS.NsisVm]::FindArchitectureProbeStart($State, $Table)
}

function Get-NSISScopeSelectionStartIndex {
  <#
  .SYNOPSIS
    Locate all compiled NSIS positions that select one installation scope.
  .PARAMETER State
    The mutable NSIS execution state containing normalized command entries
  .PARAMETER Scope
    The scope whose compiled setters should be located
  #>
  [OutputType([int[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The installation scope whose compiled setters should be located')]
    [ValidateSet('user', 'machine')]
    [string]$Scope
  )

  Import-NSISManagedEngine
  $Table = Get-NSISStateCommandTable -State $State
  return [int[]]([Dumplings.InstallerParsers.NSIS.NsisVm]::FindScopeSelectionStarts($State, $Table, $Scope))
}

function Get-NSISScopeSelectionStart {
  <#
  .SYNOPSIS
    Locate a compiled NSIS function that selects one installation scope
  .DESCRIPTION
    NSIS MultiUser templates compile their scope setters to a mode assignment
    followed by SetShellVarContext. Some Tauri-derived templates instead compare
    an already-selected mode with AllUsers immediately before changing context.
    These structural pairs are stronger evidence than switch text and let the
    simulator enter the selected branch without modeling UAC UI.
  .PARAMETER State
    The mutable NSIS execution state containing normalized command entries
  .PARAMETER Scope
    The scope whose compiled setter should be located
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The installation scope whose compiled setter should be located')]
    [ValidateSet('user', 'machine')]
    [string]$Scope
  )

  Import-NSISManagedEngine
  $Table = Get-NSISStateCommandTable -State $State
  return [Dumplings.InstallerParsers.NSIS.NsisVm]::FindScopeSelectionStart($State, $Table, $Scope)
}

function Initialize-NSISScopeSelectionInput {
  <#
  .SYNOPSIS
    Seed a requested mode variable for an equality-guarded scope branch
  .DESCRIPTION
    Some custom Tauri installers parse /AllUsers before entering a branch that
    compares $MultiUser.InstallMode with AllUsers. Static simulation enters that
    branch directly, so it must reproduce the already-parsed mode value first.
    This helper accepts only a direct variable-versus-literal comparison whose
    equality path falls through to the matching SetShellVarContext instruction.
  .PARAMETER State
    The mutable NSIS execution state containing normalized command entries
  .PARAMETER Position
    The zero-based command index returned by Get-NSISScopeSelectionStart
  .PARAMETER Scope
    The requested user or machine installation scope
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The zero-based scope-selector command index')]
    [int]$Position,

    [Parameter(Mandatory, HelpMessage = 'The requested installation scope')]
    [ValidateSet('user', 'machine')]
    [string]$Scope
  )

  $Table = Get-NSISStateCommandTable -State $State
  if ($Position -lt 0 -or $Position + 1 -ge $Table.Count) { return }

  $Comparison = $Table.GetEntryObject($Position)
  $ContextEntry = $Table.GetEntryObject($Position + 1)
  $ExpectedContext = if ($Scope -eq 'machine') { 1 } else { 0 }
  if ($Comparison.Opcode -ne $Script:NSIS_OPCODE_STR_CMP -or $Comparison.Values[3] -ne 0 -or
    $ContextEntry.Opcode -ne $Script:NSIS_OPCODE_SET_FLAG -or
    $ContextEntry.Values[1] -ne $Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT -or
    (Get-NSISInt -State $State -RelativeOffset $ContextEntry.Values[2]) -ne $ExpectedContext) { return }

  $ModeNames = if ($Scope -eq 'machine') { [string[]]@('AllUsers', 'all') } else { [string[]]@('CurrentUser') }
  foreach ($VariableOperand in 1, 2) {
    $LiteralOperand = if ($VariableOperand -eq 1) { 2 } else { 1 }
    $LiteralValue = Get-NSISString -State $State -RelativeOffset $Comparison.Values[$LiteralOperand]
    if ($ModeNames -cnotcontains $LiteralValue) { continue }

    # Require the other operand to consist of one direct variable value. This
    # prevents seeding variables referenced only as part of a larger string.
    $VariableIndexes = @(Get-NSISStringVariableIndex -State $State -RelativeOffset $Comparison.Values[$VariableOperand])
    if ($VariableIndexes.Count -ne 1) { continue }
    $VariableValue = Get-NSISVariableValue -State $State -Index $VariableIndexes[0]
    $ResolvedOperand = Get-NSISString -State $State -RelativeOffset $Comparison.Values[$VariableOperand]
    if ($ResolvedOperand -cne $VariableValue) { continue }

    Set-NSISVariableValue -State $State -Index $VariableIndexes[0] -Value $LiteralValue
    return
  }
}

function Initialize-NSISTargetRegistryState {
  <#
  .SYNOPSIS
    Remove registry evidence collected before an explicit runtime branch is selected
  .DESCRIPTION
    Initialization can visit a default architecture or scope path before the
    caller-requested branch is applied. Clearing only registry-derived metadata
    preserves other initialized variables while preventing alternate ARP entries
    from contaminating the targeted result.
  .PARAMETER State
    The mutable NSIS execution state to reset
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state to reset')]
    [pscustomobject]$State
  )

  $State.Registry.Clear()
  $State.RegistryWrites.Clear()
  foreach ($Name in @('ProductCode', 'DisplayName', 'DisplayVersion', 'Publisher', 'Scope', 'DefaultInstallLocation', 'UninstallString', 'QuietUninstallString', 'DisplayIcon', 'SystemComponent')) {
    $State.Metadata[$Name] = $null
  }
  $State.Metadata.RegistryValues = @{}
  $State.Metadata.WritesAppsAndFeaturesEntry = $false
  $State.Metadata.AppsAndFeaturesProductCode = $null
  $State.Metadata.AppsAndFeaturesInstallerType = $null
  $State.Metadata.AppsAndFeaturesEntries = @()
  $State.Metadata.AppsAndFeaturesEntryEvidence = @()
}

function Add-NSISDirectUninstallWrites {
  <#
  .SYNOPSIS
    Apply direct uninstall registry writes that can be recovered without executing control flow
  .PARAMETER State
    The mutable NSIS execution state
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State
  )

  foreach ($Write in @(Get-NSISDirectUninstallWrites -State $State)) {
    $State.RegistryWrites.Add($Write)
    Set-NSISRegistryValue -State $State -Root $Write.Root -Key $Write.Key -Name $Write.Name -Value $Write.Value
  }
}

function Get-NSISDirectUninstallWrites {
  <#
  .SYNOPSIS
    Decode explicit uninstall-key writes without following installer control flow
  .PARAMETER State
    The mutable NSIS execution state whose current variables and shell context resolve operands
  .OUTPUTS
    Source-backed EW_WRITEREG evidence in command-table order
  #>
  [OutputType([object[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State
  )

  $Writes = [System.Collections.Generic.List[object]]::new()
  $Table = Get-NSISStateCommandTable -State $State
  foreach ($EntryIndex in $Table.FindIndicesByOpcode($Script:NSIS_OPCODE_WRITE_REG)) {
    $Entry = $Table.GetEntryObject($EntryIndex)
    $Write = Get-NSISRegistryWriteFromEntry -State $State -Entry $Entry -EntryIndex $EntryIndex
    if ($Write -and $Write.IsUninstallKey) { $Writes.Add($Write) }
  }
  return [object[]]$Writes.ToArray()
}

function Add-NSISUnambiguousTargetUninstallWrites {
  <#
  .SYNOPSIS
    Recover stable ARP identity when targeted section simulation stops before registry creation
  .DESCRIPTION
    Custom installer hooks can abort static section simulation before a standard
    registry macro runs. This fallback accepts compiled EW_WRITEREG evidence only
    when writes resolved for the requested architecture and, when supplied, the
    requested scope resolve to one key. Writes compiled for another scope are
    ignored because templates can retain both HKCU and HKLM command paths even
    when only one is reachable.
    Branch-dependent command strings are deliberately left unresolved because a
    lexical scan cannot prove their runtime assignments.
  .PARAMETER State
    The mutable NSIS execution state after target scope selection and section simulation
  .OUTPUTS
    True when one deterministic uninstall identity was applied; otherwise false
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The targeted NSIS execution state')]
    [pscustomobject]$State
  )

  if ([string]::IsNullOrWhiteSpace([string]$State.TargetScope) -and
    [string]::IsNullOrWhiteSpace([string]$State.TargetArchitecture)) { return $false }
  $Candidates = @(Get-NSISDirectUninstallWrites -State $State)
  if (-not [string]::IsNullOrWhiteSpace([string]$State.TargetScope)) {
    $ExpectedRoot = $State.TargetScope -eq 'machine' ? 'HKLM' : 'HKCU'
    $Candidates = @($Candidates | Where-Object Root -CEQ $ExpectedRoot)
  }
  if ($Candidates.Count -eq 0) { return $false }

  $Identities = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  foreach ($Candidate in $Candidates) { $null = $Identities.Add("$($Candidate.Root)`0$($Candidate.Key)") }
  if ($Identities.Count -ne 1) { return $false }

  # DisplayName and DisplayVersion prove that the single key is an ARP entry,
  # rather than an unrelated helper value under an uninstall-like path.
  $Names = @($Candidates.Name)
  if ('DisplayName' -cnotin $Names -or 'DisplayVersion' -cnotin $Names) { return $false }

  $StableNames = @('DisplayName', 'DisplayVersion', 'Publisher', 'SystemComponent')
  foreach ($Write in @($Candidates | Where-Object Name -CIn $StableNames)) {
    # Do not let the lexical fallback replace architecture- or scope-specific
    # identity already selected by simulation. One stable write is sufficient
    # to establish ProductCode when the simulator reached no ARP key at all.
    if (-not [string]::IsNullOrWhiteSpace([string]$State.Metadata.ProductCode) -and
      -not [string]::IsNullOrWhiteSpace([string]$State.Metadata[$Write.Name])) { continue }
    $AlreadyRecorded = @($State.RegistryWrites | Where-Object {
        $_.Root -ceq $Write.Root -and $_.Key -ceq $Write.Key -and $_.Name -ceq $Write.Name -and
        $_.Type -ceq $Write.Type -and $_.Value -ceq $Write.Value
      }).Count -gt 0
    if (-not $AlreadyRecorded) { $State.RegistryWrites.Add($Write) }
    Set-NSISRegistryValue -State $State -Root $Write.Root -Key $Write.Key -Name $Write.Name -Value $Write.Value
  }

  # The standard electron-builder registry macro composes these values from
  # scope-dependent registers. Preserve that limitation explicitly instead of
  # reporting a lexically nearest but potentially wrong switch or path.
  $DynamicNames = @('UninstallString', 'QuietUninstallString', 'DisplayIcon') | Where-Object {
    $_ -cin $Names -and [string]::IsNullOrWhiteSpace([string]$State.Metadata[$_])
  }
  $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + $DynamicNames | Select-Object -Unique)
  return [bool]$State.Metadata.WritesAppsAndFeaturesEntry
}

function Invoke-NSISCodeSegment {
  <#
  .SYNOPSIS
    Simulate a compiled NSIS code segment across bounded alternative paths.
  .DESCRIPTION
    Resolvable commands execute in one state. A handler can return a Fork action
    with source-backed alternative addresses for an unresolved predicate. Each
    path receives an isolated state and is executed under path, depth, and step
    limits. Terminal states are merged conservatively into the caller's state.
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Position
    The starting entry index
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The starting entry index')]
    [int]$Position
  )

  Import-NSISManagedEngine
  $Table = Get-NSISStateCommandTable -State $State
  return [Dumplings.InstallerParsers.NSIS.NsisVm]::ExecuteCodeSegment(
    $State,
    $Table,
    $Position,
    $Script:NSIS_MAX_WATCHDOG_MULTIPLIER,
    $Script:NSIS_MAX_BRANCH_PATHS,
    $Script:NSIS_MAX_BRANCH_DEPTH,
    $Script:NSIS_MAX_VIRTUAL_FILE_BYTES
  )
}

function Resolve-NSISVirtualFullPath {
  <#
  .SYNOPSIS
    Resolve a Windows path lexically against the virtual NSIS output directory.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Path
    Relative, rooted, or symbolic Windows path.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [AllowEmptyString()][Parameter(Mandatory)][string]$Path
  )

  $Candidate = ConvertTo-NSISVirtualPath -Path $Path
  if ($Candidate -notmatch '^(?:[A-Za-z]:\\|\\\\|%[^%]+%\\|\$[A-Za-z_][A-Za-z0-9_]*\\)') {
    $Base = Get-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_OUTDIR
    if ([string]::IsNullOrWhiteSpace($Base)) { $Base = Get-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_EXEDIR }
    if (-not [string]::IsNullOrWhiteSpace($Base)) { $Candidate = (ConvertTo-NSISVirtualPath -Path $Base) + '\' + $Candidate }
  }

  $RootLength = 0
  if ($Candidate -match '^[A-Za-z]:\\') { $RootLength = 3 }
  elseif ($Candidate -match '^%[^%]+%\\') { $RootLength = $Candidate.IndexOf('\') + 1 }
  elseif ($Candidate -match '^\$[A-Za-z_][A-Za-z0-9_]*\\') { $RootLength = $Candidate.IndexOf('\') + 1 }
  elseif ($Candidate.StartsWith('\\')) {
    $Parts = $Candidate.Substring(2).Split('\')
    if ($Parts.Count -ge 2) { $RootLength = 2 + $Parts[0].Length + 1 + $Parts[1].Length + 1 }
  }

  $Root = if ($RootLength -gt 0) { $Candidate.Substring(0, [Math]::Min($RootLength, $Candidate.Length)) } else { '' }
  $Tail = if ($RootLength -lt $Candidate.Length) { $Candidate.Substring($RootLength) } else { '' }
  $Segments = [System.Collections.Generic.List[string]]::new()
  foreach ($Segment in $Tail.Split('\', [StringSplitOptions]::RemoveEmptyEntries)) {
    if ($Segment -eq '.') { continue }
    if ($Segment -eq '..') {
      if ($Segments.Count -gt 0) { $Segments.RemoveAt($Segments.Count - 1) }
      continue
    }
    $Segments.Add($Segment)
  }
  return ($Root + [string]::Join('\', $Segments)).TrimEnd('\')
}

function Get-NSISCommandLineParameters {
  <#
  .SYNOPSIS
    Reproduce the bounded FileFunc.nsh GetParameters split.
  .PARAMETER CommandLine
    Full Windows command line exposed through NSIS $CMDLINE.
  #>
  [OutputType([string])]
  param ([AllowEmptyString()][Parameter(Mandatory)][string]$CommandLine)

  if ([string]::IsNullOrWhiteSpace($CommandLine)) { return '' }
  $Separator = if ($CommandLine[0] -eq '"') { '"' } else { ' ' }
  $Start = if ($Separator -eq '"') { 1 } else { 0 }
  $End = $CommandLine.IndexOf($Separator, $Start + 1)
  if ($End -lt 0) { return '' }
  return $CommandLine.Substring($End + 1).Trim()
}

function Get-NSISCommandLineOption {
  <#
  .SYNOPSIS
    Extract a quote-aware option value using FileFunc.nsh GetOptions semantics.
  .PARAMETER Parameters
    Parameter text, normally returned by Get-NSISCommandLineParameters.
  .PARAMETER Option
    Option prefix such as /D= or --scope=.
  .PARAMETER CaseSensitive
    Match the option using ordinal case-sensitive comparison.
  #>
  [OutputType([string])]
  param (
    [AllowEmptyString()][Parameter(Mandatory)][string]$Parameters,
    [Parameter(Mandatory)][string]$Option,
    [switch]$CaseSensitive
  )

  if ([string]::IsNullOrEmpty($Option)) { return $null }
  $Comparison = if ($CaseSensitive) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
  $Quote = [char]0
  for ($Index = 0; $Index -le $Parameters.Length - $Option.Length; $Index++) {
    $Character = $Parameters[$Index]
    if ($Character -in @('"', "'", '`')) {
      if ($Quote -eq [char]0) { $Quote = $Character } elseif ($Quote -eq $Character) { $Quote = [char]0 }
      continue
    }
    if ($Quote -ne [char]0 -or [string]::Compare($Parameters, $Index, $Option, 0, $Option.Length, $Comparison) -ne 0) { continue }

    $ValueStart = $Index + $Option.Length
    while ($ValueStart -lt $Parameters.Length -and $Parameters[$ValueStart] -eq ' ') { $ValueStart++ }
    if ($ValueStart -ge $Parameters.Length) { return '' }
    $Delimiter = if ($Parameters[$ValueStart] -in @('"', "'", '`')) { $Parameters[$ValueStart] } else { [char]0 }
    if ($Delimiter -ne [char]0) { $ValueStart++ }
    $ValueEnd = $ValueStart
    while ($ValueEnd -lt $Parameters.Length) {
      if ($Delimiter -ne [char]0) {
        if ($Parameters[$ValueEnd] -eq $Delimiter) { break }
      } elseif ($Parameters[$ValueEnd] -eq ' ') { break }
      $ValueEnd++
    }
    return $Parameters.Substring($ValueStart, $ValueEnd - $ValueStart)
  }
  return $null
}

function ConvertTo-NSISVersionWords {
  <#
  .SYNOPSIS
    Convert a dotted Windows version into NSIS high and low DWORD strings.
  .PARAMETER Version
    Two-to-four-component numeric version string.
  #>
  [OutputType([pscustomobject])]
  param ([AllowEmptyString()][Parameter(Mandatory)][string]$Version)

  $Parts = @($Version.Split('.') | ForEach-Object { [uint16]$Value = 0; if ([uint16]::TryParse($_, [ref]$Value)) { $Value } else { 0 } })
  if ($Parts.Count -lt 2) { return $null }
  while ($Parts.Count -lt 4) { $Parts += 0 }
  return [pscustomobject]@{
    High = [string](([uint32]$Parts[0] -shl 16) -bor [uint32]$Parts[1])
    Low  = [string](([uint32]$Parts[2] -shl 16) -bor [uint32]$Parts[3])
  }
}

function Set-NSISFileVersionResult {
  <#
  .SYNOPSIS
    Apply source-defined GetDLLVersion output to two NSIS variables.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Entry
    Canonical EW_GETDLLVERSION instruction.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$Entry
  )

  # GetDLLVersion stores the two output variables in offsets[0..1], the path in
  # offsets[2], and a 0/2 selector for file/product version in offsets[3].
  $Path = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[3])
  $Record = Get-NSISVirtualFileRecord -State $State -Path $Path
  $Version = if ($Record -and $Entry.Values[4] -ne 0) { [string]$Record.ProductVersion } elseif ($Record) { [string]$Record.FileVersion } else { '' }
  $Words = if (-not [string]::IsNullOrWhiteSpace($Version)) { ConvertTo-NSISVersionWords -Version $Version } else { $null }
  if ($Words) {
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value $Words.High
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[2])) -Value $Words.Low
    return
  }

  Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value '0'
  Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[2])) -Value '0'
  $Existence = Get-NSISPathExistence -State $State -Path $Path
  if ($Existence -eq 'Absent') { Set-NSISExecutionError -State $State } else { Set-NSISFileSystemExecutionError -State $State -Path $Path }
}

function Invoke-NSISSectionOperation {
  <#
  .SYNOPSIS
    Apply EW_SECTIONSET and EW_INSTTYPESET against the virtual section table.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Entry
    Canonical section or install-type instruction.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$Entry
  )

  if ($Entry.Opcode -eq $Script:NSIS_OPCODE_INSTALL_TYPE_SET) {
    $Index = Get-NSISInt -State $State -RelativeOffset $Entry.Values[1]
    if ($Entry.Values[4] -ne 0) {
      if ($Entry.Values[3] -ne 0) {
        # SetInstType selects every ordinary section whose install-type mask
        # contains the requested bit. Section groups retain their own flags.
        $State.CurrentInstallType = $Index
        foreach ($Section in $State.Sections) {
          if (($Section.Flags -band 6) -ne 0) { continue }
          if (($Section.InstallTypes -band (1 -shl $Index)) -ne 0) {
            $Section.Flags = $Section.Flags -bor $Script:NSIS_SECTION_FLAG_SELECTED
          } else {
            $Section.Flags = $Section.Flags -band (-bnot $Script:NSIS_SECTION_FLAG_SELECTED)
          }
        }
      } else {
        Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[2])) -Value ([string]$State.CurrentInstallType)
      }
    } elseif ($Entry.Values[3] -ne 0) {
      $State.InstallTypeNames[$Index] = Get-NSISString -State $State -RelativeOffset $Entry.Values[2]
    } else {
      $Value = if ($State.InstallTypeNames.ContainsKey($Index)) { [string]$State.InstallTypeNames[$Index] } else { '' }
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[2])) -Value $Value
    }
    return
  }

  $Index = Get-NSISInt -State $State -RelativeOffset $Entry.Values[1]
  if ($Index -lt 0 -or $Index -ge $State.Sections.Count) { Set-NSISExecutionError -State $State; return }
  $Section = $State.Sections[$Index]
  $Selector = [int]$Entry.Values[3]
  $IsSet = $Selector -lt 0
  $Field = if ($IsSet) { - $Selector - 1 } else { $Selector }
  $Property = switch ($Field) { 0 { 'NameOffset' }; 1 { 'InstallTypes' }; 2 { 'Flags' }; 5 { 'SizeKb' }; default { $null } }
  if (-not $Property) { Set-NSISExecutionError -State $State; return }

  if ($IsSet) {
    $Section.$Property = if ($Field -eq 0) { [int]$Entry.Values[5] } else { Get-NSISInt -State $State -RelativeOffset $Entry.Values[2] }
  } else {
    $Value = if ($Field -eq 0) { Get-NSISString -State $State -RelativeOffset $Section.NameOffset } else { [string]$Section.$Property }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[2])) -Value $Value
  }
}

function Get-NSISMatchingVirtualFileRecord {
  <#
  .SYNOPSIS
    Return bounded, deterministic virtual filesystem matches for an NSIS path.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Path
    Exact path or Windows wildcard pattern.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [AllowEmptyString()][Parameter(Mandatory)][string]$Path
  )

  if (-not $State.PSObject.Properties['FileSystem']) { return @() }
  $NormalizedPath = ConvertTo-NSISVirtualPath -Path $Path
  $Pattern = [System.Management.Automation.WildcardPattern]::new($NormalizedPath, [System.Management.Automation.WildcardOptions]::IgnoreCase)
  return [pscustomobject[]]@(
    $State.FileSystem.Values |
      Where-Object { $_.Exists -and $Pattern.IsMatch([string]$_.Path) } |
      Sort-Object -Property Path
  )
}

function ConvertTo-NSISVirtualFileBytes {
  <#
  .SYNOPSIS
    Convert caller-supplied virtual file content into a bounded byte array.
  .PARAMETER State
    NSIS state providing the installer ANSI encoding.
  .PARAMETER Content
    Byte, integer-array, or textual file content.
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [AllowNull()][object]$Content
  )

  if ($null -eq $Content) { return , ([byte[]]::new(0)) }
  if ($Content -is [byte[]]) { return , ([byte[]]$Content.Clone()) }
  if ($Content -is [string]) { return , ([byte[]]$State.AnsiEncoding.GetBytes([string]$Content)) }
  if ($Content -is [System.Collections.IEnumerable]) {
    $Bytes = [System.Collections.Generic.List[byte]]::new()
    foreach ($Value in $Content) {
      if ($Bytes.Count -ge $Script:NSIS_MAX_VIRTUAL_FILE_BYTES) { throw 'The virtual NSIS file content exceeds the parser limit.' }
      $Bytes.Add([byte]$Value)
    }
    return , ([byte[]]$Bytes.ToArray())
  }
  return , ([byte[]]$State.AnsiEncoding.GetBytes([string]$Content))
}

function Save-NSISVirtualFileHandle {
  <#
  .SYNOPSIS
    Persist a writable virtual handle back into the simulated filesystem.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Handle
    Virtual handle record containing path, mode, position, and bytes.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$Handle
  )

  if (-not $Handle.Writable) { return }
  $null = Set-NSISVirtualFileRecord -State $State -Path $Handle.Path -Exists $true -Content ([byte[]]$Handle.Bytes.ToArray())
}

function Invoke-NSISFileOperation {
  <#
  .SYNOPSIS
    Emulate bounded NSIS file-handle commands against virtual file content.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Entry
    Canonical file open, close, read, write, or seek instruction.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$Entry
  )

  $Values = $Entry.Values
  $HandleVariable = [Math]::Abs($Values[1])
  if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FILE_OPEN) {
    $Path = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Values[4])
    $Record = Get-NSISVirtualFileRecord -State $State -Path $Path
    $CreationDisposition = [int]$Values[3]
    if ($CreationDisposition -eq 3 -and (-not $Record -or -not $Record.Exists)) {
      Set-NSISVariableValue -State $State -Index $HandleVariable -Value '0'
      if ((Get-NSISPathExistence -State $State -Path $Path) -eq 'Unknown') { Set-NSISFileSystemExecutionError -State $State -Path $Path } else { Set-NSISExecutionError -State $State }
      return
    }

    [byte[]]$Bytes = if ($CreationDisposition -eq 2) { , ([byte[]]::new(0)) } elseif ($Record) { ConvertTo-NSISVirtualFileBytes -State $State -Content $Record.Content } else { , ([byte[]]::new(0)) }
    $HandleId = $State.NextFileHandle++
    $Writable = ([int64]$Values[2] -band 0x40000000L) -ne 0
    $ByteList = [System.Collections.Generic.List[byte]]::new()
    if ($Bytes.Length -gt 0) { $ByteList.AddRange($Bytes) }
    $State.FileHandles[$HandleId] = [pscustomobject]@{
      Id       = $HandleId
      Path     = $Path
      Position = $(if ($CreationDisposition -eq 4) { [long]$Bytes.Length } else { [long]0 })
      Readable = ([int64]$Values[2] -band 0x80000000L) -ne 0
      Writable = $Writable
      Bytes    = $ByteList
    }
    Set-NSISVariableValue -State $State -Index $HandleVariable -Value ([string]$HandleId)
    if ($Writable) { Save-NSISVirtualFileHandle -State $State -Handle $State.FileHandles[$HandleId] }
    return
  }

  $HandleIdText = Get-NSISVariableValue -State $State -Index $HandleVariable
  [int]$HandleId = 0
  if (-not [int]::TryParse($HandleIdText, [ref]$HandleId) -or -not $State.FileHandles.ContainsKey($HandleId)) {
    if ($Entry.Opcode -in @($Script:NSIS_OPCODE_FILE_READ, $Script:NSIS_OPCODE_FILE_READ_UTF16) -and $Values[2] -ge 0) {
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value ''
    }
    Set-NSISExecutionError -State $State
    return
  }

  $Handle = $State.FileHandles[$HandleId]
  if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FILE_CLOSE) {
    Save-NSISVirtualFileHandle -State $State -Handle $Handle
    $State.FileHandles.Remove($HandleId)
    return
  }

  if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FILE_SEEK) {
    $Offset = [long](Get-NSISInt -State $State -RelativeOffset $Values[3])
    $Origin = [int]$Values[4]
    $Base = if ($Origin -eq 1) { $Handle.Position } elseif ($Origin -eq 2) { $Handle.Bytes.Count } else { 0 }
    $Handle.Position = [Math]::Max(0, [Math]::Min([long]$Handle.Bytes.Count, $Base + $Offset))
    if ($Values[2] -ge 0) { Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value ([string]$Handle.Position) }
    return
  }

  if ($Entry.Opcode -in @($Script:NSIS_OPCODE_FILE_WRITE, $Script:NSIS_OPCODE_FILE_WRITE_UTF16)) {
    if (-not $Handle.Writable) { Set-NSISExecutionError -State $State; return }
    if ($Values[3] -ne 0) {
      $Number = Get-NSISInt -State $State -RelativeOffset $Values[2]
      $WriteBytes = if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FILE_WRITE_UTF16) { [BitConverter]::GetBytes([uint16]$Number) } else { [byte[]]@([byte]$Number) }
    } else {
      $Text = Get-NSISString -State $State -RelativeOffset $Values[2]
      $WriteBytes = if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FILE_WRITE_UTF16) { [Text.Encoding]::Unicode.GetBytes($Text) } else { $State.AnsiEncoding.GetBytes($Text) }
      if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FILE_WRITE_UTF16 -and $Values[4] -ne 0 -and $Handle.Position -eq 0) {
        $WriteBytes = [byte[]]@([byte]0xFF, [byte]0xFE) + $WriteBytes
      }
    }
    if ($Handle.Position + $WriteBytes.Length -gt $Script:NSIS_MAX_VIRTUAL_FILE_BYTES) { throw 'The virtual NSIS file write exceeds the parser limit.' }
    while ($Handle.Bytes.Count -lt $Handle.Position) { $Handle.Bytes.Add(0) }
    foreach ($Byte in $WriteBytes) {
      if ($Handle.Position -lt $Handle.Bytes.Count) { $Handle.Bytes[[int]$Handle.Position] = $Byte } else { $Handle.Bytes.Add($Byte) }
      $Handle.Position++
    }
    Save-NSISVirtualFileHandle -State $State -Handle $Handle
    return
  }

  if (-not $Handle.Readable -or $Handle.Position -ge $Handle.Bytes.Count) {
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value ''
    Set-NSISExecutionError -State $State
    return
  }

  $MaximumCharacters = [Math]::Max(1, [Math]::Min((Get-NSISInt -State $State -RelativeOffset $Values[3]), 8191))
  if ($Values[4] -ne 0) {
    $Width = if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FILE_READ_UTF16) { 2 } else { 1 }
    $Available = [Math]::Min($Width, $Handle.Bytes.Count - [int]$Handle.Position)
    $NumberBytes = $Handle.Bytes.GetRange([int]$Handle.Position, $Available).ToArray()
    $Handle.Position += $Available
    $Number = if ($Width -eq 2 -and $NumberBytes.Length -eq 2) { [BitConverter]::ToUInt16($NumberBytes, 0) } else { $NumberBytes[0] }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value ([string]$Number)
    return
  }

  $Remaining = $Handle.Bytes.GetRange([int]$Handle.Position, $Handle.Bytes.Count - [int]$Handle.Position).ToArray()
  $Encoding = if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FILE_READ_UTF16) { [Text.Encoding]::Unicode } else { $State.AnsiEncoding }
  $Text = $Encoding.GetString($Remaining)
  if ($Text.Length -gt 0 -and $Text[0] -eq [char]0xFEFF) { $Text = $Text.Substring(1) }
  $Length = [Math]::Min($MaximumCharacters, $Text.Length)
  for ($Index = 0; $Index -lt $Length; $Index++) {
    if ($Text[$Index] -in @("`r", "`n")) {
      $Length = $Index + 1
      if ($Index + 1 -lt $Text.Length -and $Text[$Index + 1] -in @("`r", "`n") -and $Text[$Index + 1] -ne $Text[$Index]) { $Length++ }
      break
    }
  }
  $Result = $Text.Substring(0, $Length)
  $Handle.Position += $Encoding.GetByteCount($Result)
  Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value $Result
}

function Invoke-NSISFindOperation {
  <#
  .SYNOPSIS
    Emulate FindFirst, FindNext, and FindClose over the virtual filesystem.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Entry
    Canonical find instruction.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$Entry
  )

  $Values = $Entry.Values
  if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FIND_CLOSE) {
    [int]$HandleId = 0
    if ([int]::TryParse((Get-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1]))), [ref]$HandleId)) { $State.FindHandles.Remove($HandleId) }
    return
  }

  if ($Entry.Opcode -eq $Script:NSIS_OPCODE_FIND_FIRST) {
    $Pattern = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Values[3])
    $MatchingRecords = @(Get-NSISMatchingVirtualFileRecord -State $State -Path $Pattern)
    if ($MatchingRecords.Count -eq 0) {
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value ''
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value '0'
      if ((Get-NSISPathExistence -State $State -Path $Pattern) -eq 'Unknown') { Set-NSISFileSystemExecutionError -State $State -Path $Pattern } else { Set-NSISExecutionError -State $State }
      return
    }
    $HandleId = $State.NextFindHandle++
    $State.FindHandles[$HandleId] = [pscustomobject]@{ Matches = $MatchingRecords; Index = 1 }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value ([IO.Path]::GetFileName($MatchingRecords[0].Path))
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value ([string]$HandleId)
    return
  }

  [int]$HandleId = 0
  if (-not [int]::TryParse((Get-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2]))), [ref]$HandleId) -or -not $State.FindHandles.ContainsKey($HandleId)) {
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value ''
    Set-NSISExecutionError -State $State
    return
  }
  $Handle = $State.FindHandles[$HandleId]
  if ($Handle.Index -ge $Handle.Matches.Count) {
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value ''
    Set-NSISExecutionError -State $State
    return
  }
  Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value ([IO.Path]::GetFileName($Handle.Matches[$Handle.Index].Path))
  $Handle.Index++
}

function Initialize-NSISOpcodeHandlers {
  <#
  .SYNOPSIS
    Build the canonical NSIS opcode-handler registry used by the emulator.
  .DESCRIPTION
    Format profiles normalize edition-specific command numbers before this
    layer. Handlers therefore implement one canonical NSIS runtime ABI and
    produce only abstract state and system-effect evidence.
  #>
  [OutputType([hashtable])]
  param ()

  $Handlers = @{}

  # These commands affect installer presentation or non-ARP filesystem state,
  # but do not produce values consumed by the metadata model. Treating them as
  # bounded observational no-ops avoids tainting all later registry writes while
  # keeping output-producing and control-flow commands explicit below.
  $MetadataNeutralOpcodes = @(
    6, 7, 8, 9, 10, # UI text, sleep, window activation, details, attributes
    22,             # MessageBox; silent-mode response handling is separate
    32, 33, 34, 35, 36, 37, 38, 39, # window/control/font operations
    47,             # reboot request
    67, 70, 71, 72, 73 # section/UI locking/log and optional probes
  )
  foreach ($Opcode in $MetadataNeutralOpcodes) {
    $Handlers[$Opcode] = { param($State, $Entry) $null = $State, $Entry; $Script:NSIS_CONTINUE_RESULT }
  }
  $Handlers[$Script:NSIS_OPCODE_INVALID] = { param($State, $Entry) $null = $State, $Entry; $Script:NSIS_RETURN_RESULT }
  $Handlers[$Script:NSIS_OPCODE_RETURN] = { param($State, $Entry) $null = $State, $Entry; $Script:NSIS_RETURN_RESULT }
  $Handlers[$Script:NSIS_OPCODE_ABORT] = { param($State, $Entry) $null = $State, $Entry; $Script:NSIS_ABORT_RESULT }
  $Handlers[$Script:NSIS_OPCODE_QUIT] = { param($State, $Entry) $null = $State, $Entry; $Script:NSIS_QUIT_RESULT }
  $Handlers[$Script:NSIS_OPCODE_JUMP] = { param($State, $Entry) $null = $State; [pscustomobject]@{ Action = 'Continue'; Address = $Entry.Values[1] } }
  $Handlers[$Script:NSIS_OPCODE_CALL] = {
    param($State, $Entry)
    $Result = Invoke-NSISCodeSegment -State $State -Position ((Resolve-NSISAddress -State $State -Address $Entry.Values[1]) - 1)
    if ($Result -in @('Quit', 'Abort')) { return [pscustomobject]@{ Action = $Result; Address = 0 } }
    return $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_CREATE_DIR] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $Path = Get-NSISString -State $State -RelativeOffset $Values[1]
    Add-NSISDirectory -State $State -Path $Path
    if ($Values[2] -ne 0) {
      Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_OUTDIR -Value $Path
      if ([string]::IsNullOrWhiteSpace((Get-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR))) {
        Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR -Value $Path
      }
    }
    return $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_IF_FILE_EXISTS] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $FileName = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Values[1])
    $Existence = Get-NSISPathExistence -State $State -Path $FileName
    if ($Existence -eq 'Unknown') {
      $null = $State.UnknownFileSystemPredicates.Add($FileName)
      return [pscustomobject]@{
        Action           = 'Fork'
        Addresses        = [int[]]@($Values[2], $Values[3])
        PreferredAddress = $Values[3]
        Reason           = "IfFileExists depends on unresolved target path '$FileName'."
        Path             = $FileName
        PathExistence    = [string[]]@('Present', 'Absent')
      }
    }
    [pscustomobject]@{ Action = 'Continue'; Address = if ($Existence -eq 'Present') { $Values[2] } else { $Values[3] } }
  }
  $Handlers[$Script:NSIS_OPCODE_RENAME] = {
    param($State, $Entry)
    $Source = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[1])
    $Destination = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[2])
    $Record = Get-NSISVirtualFileRecord -State $State -Path $Source
    if ($Record -and $Record.Exists) {
      $null = Set-NSISVirtualFileRecord -State $State -Path $Destination -Exists $true -IsDirectory $Record.IsDirectory -Content $Record.Content -FileVersion $Record.FileVersion -ProductVersion $Record.ProductVersion -LastWriteTimeHigh $Record.LastWriteTimeHigh -LastWriteTimeLow $Record.LastWriteTimeLow
      $null = Set-NSISVirtualFileRecord -State $State -Path $Source -Exists $false -IsDirectory $Record.IsDirectory
    } elseif ((Get-NSISPathExistence -State $State -Path $Source) -eq 'Unknown') {
      Set-NSISFileSystemExecutionError -State $State -Path $Source
    } else {
      Set-NSISExecutionError -State $State
    }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_GET_FULL_PATH_NAME] = {
    param($State, $Entry)
    $Path = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[1])
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[2])) -Value $Path
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_SEARCH_PATH] = {
    param($State, $Entry)
    $Name = Get-NSISString -State $State -RelativeOffset $Entry.Values[2]
    $Match = @(Get-NSISMatchingVirtualFileRecord -State $State -Path "*\$Name" | Select-Object -First 1)
    if ($Match.Count -gt 0) {
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value ([string]$Match[0].Path)
    } else {
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value ''
      if ($State.FileSystemComplete) { Set-NSISExecutionError -State $State } else { Set-NSISFileSystemExecutionError -State $State -Path $Name }
    }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_GET_TEMP_FILE_NAME] = {
    param($State, $Entry)
    $Directory = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[2])
    $Path = "$Directory\nsis$('{0:X4}' -f $State.NextTempFile++).tmp"
    Add-NSISFile -State $State -Path $Path
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value $Path
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_DELETE_FILE] = {
    param($State, $Entry)
    $Path = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[1])
    $Records = @(Get-NSISMatchingVirtualFileRecord -State $State -Path $Path)
    foreach ($Record in $Records) { $null = Set-NSISVirtualFileRecord -State $State -Path $Record.Path -Exists $false -IsDirectory $Record.IsDirectory }
    if ($Records.Count -eq 0 -and (Get-NSISPathExistence -State $State -Path $Path) -eq 'Unknown') { Set-NSISFileSystemExecutionError -State $State -Path $Path }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_MESSAGE_BOX] = {
    param($State, $Entry)
    # my_MessageBox returns the compiled /SD response without displaying UI in
    # silent mode. Interactive responses remain unresolved.
    $IsSilent = $State.ExecFlags.ContainsKey($Script:NSIS_EXEC_FLAG_SILENT) -and $State.ExecFlags[$Script:NSIS_EXEC_FLAG_SILENT] -ne 0
    $DefaultResponse = ([uint32]$Entry.Values[1]) -shr 21
    if (-not $IsSilent -or $DefaultResponse -eq 0) { return $Script:NSIS_CONTINUE_RESULT }
    $Address = if ($DefaultResponse -eq $Entry.Values[3]) { $Entry.Values[4] } elseif ($DefaultResponse -eq $Entry.Values[5]) { $Entry.Values[6] } else { 0 }
    [pscustomobject]@{ Action = 'Continue'; Address = $Address }
  }
  $Handlers[$Script:NSIS_OPCODE_REMOVE_DIRECTORY] = {
    param($State, $Entry)
    $Path = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[1])
    $Recursive = ($Entry.Values[2] -band 2) -ne 0
    $Pattern = if ($Recursive) { $Path.TrimEnd('\') + '\*' } else { $Path }
    foreach ($Record in @(Get-NSISMatchingVirtualFileRecord -State $State -Path $Pattern)) {
      $null = Set-NSISVirtualFileRecord -State $State -Path $Record.Path -Exists $false -IsDirectory $Record.IsDirectory
    }
    $Directory = Get-NSISVirtualFileRecord -State $State -Path $Path
    if ($Directory -and $Directory.IsDirectory) { $null = Set-NSISVirtualFileRecord -State $State -Path $Path -Exists $false -IsDirectory $true }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_EXTRACT_FILE] = {
    param($State, $Entry)
    $LastWriteTimeLow = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$Entry.Values[4]), 0)
    $LastWriteTimeHigh = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$Entry.Values[5]), 0)
    Add-NSISFile -State $State -Path (Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[2])) -LastWriteTimeLow $LastWriteTimeLow -LastWriteTimeHigh $LastWriteTimeHigh
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_SET_FLAG] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $FlagType = $Values[1]
    $Value = Get-NSISInt -State $State -RelativeOffset $Values[2]
    if ($Values[3] -le 0) {
      if ($Values[3] -lt 0) { $State.StatusUpdateFlag = if ($State.ExecFlags.ContainsKey($FlagType)) { $State.ExecFlags[$FlagType] } else { 0 } }
      else { $State.LastExecFlags[$FlagType] = if ($State.ExecFlags.ContainsKey($FlagType)) { $State.ExecFlags[$FlagType] } else { 0 } }
      $State.ExecFlags[$FlagType] = $Value
    } else {
      $State.ExecFlags[$FlagType] = if ($State.LastExecFlags.ContainsKey($FlagType)) { $State.LastExecFlags[$FlagType] } else { 0 }
      if ($Values[4] -lt 0) { $State.ExecFlags[$FlagType] = $State.StatusUpdateFlag }
    }
    $null = $State.UnknownExecFlags.Remove($FlagType)
    if ($FlagType -eq $Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT) {
      $ShellValue = if ($State.ExecFlags.ContainsKey($FlagType)) { $State.ExecFlags[$FlagType] } else { 0 }
      $PrevContext = [string]$State.ShellVarContext
      $NextContext = if ($ShellValue -eq 0) { 'HKCU' } else { 'HKLM' }
      if ($PrevContext -ceq 'HKLM' -and $NextContext -ceq 'HKCU' -and $State.PSObject.Properties['SawMachineToUserContextTransition']) {
        $State.SawMachineToUserContextTransition = $true
      } elseif ($PrevContext -ceq 'HKCU' -and $NextContext -ceq 'HKLM' -and $State.PSObject.Properties['SawUserToMachineContextTransition']) {
        $State.SawUserToMachineContextTransition = $true
      }
      if ($NextContext -ceq 'HKLM' -and $State.PSObject.Properties['SawShellVarContextMachine']) {
        $State.SawShellVarContextMachine = $true
      } elseif ($NextContext -ceq 'HKCU' -and $State.PSObject.Properties['SawShellVarContextUser']) {
        $State.SawShellVarContextUser = $true
      }
      $State.ShellVarContext = $NextContext
    }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_IF_FLAG] = {
    param($State, $Entry)
    $Values = $Entry.Values
    if ($State.UnknownExecFlags.Contains($Values[3])) {
      # IfFlag clears bits after evaluating the condition. A zero mask makes
      # the post-branch value deterministic even though both edges remain live.
      if ($Values[4] -eq 0) {
        $null = $State.UnknownExecFlags.Remove($Values[3])
        $State.ExecFlags[$Values[3]] = 0
      }
      return [pscustomobject]@{
        Action           = 'Fork'
        Addresses        = [int[]]@($Values[1], $Values[2])
        PreferredAddress = $Values[2]
        Reason           = "IfFlag depends on unresolved NSIS execution flag $($Values[3])."
        Flag             = $Values[3]
        FlagValues       = [int[]]@($(if ($Values[4] -eq 0) { 0 } else { $Values[4] -band (-$Values[4]) }), 0)
      }
    }
    $FlagValue = if ($State.ExecFlags.ContainsKey($Values[3])) { $State.ExecFlags[$Values[3]] } else { 0 }
    $Address = if ($FlagValue -ne 0) { $Values[1] } else { $Values[2] }
    $State.ExecFlags[$Values[3]] = $FlagValue -band $Values[4]
    [pscustomobject]@{ Action = 'Continue'; Address = $Address }
  }
  $Handlers[$Script:NSIS_OPCODE_GET_FLAG] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $FlagValue = if ($State.UnknownExecFlags.Contains($Values[2])) { '$_NSIS_UNKNOWN_FLAG_' + $Values[2] } elseif ($State.ExecFlags.ContainsKey($Values[2])) { $State.ExecFlags[$Values[2]] } else { 0 }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value ([string]$FlagValue)
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_STR_LEN] = {
    param($State, $Entry)
    $Values = $Entry.Values
    if (Test-NSISStringOperandUnknown -State $State -RelativeOffset $Values[2]) {
      Set-NSISVariableUnknown -State $State -Index ([Math]::Abs($Values[1]))
      return $Script:NSIS_CONTINUE_RESULT
    }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value ([string](Get-NSISString -State $State -RelativeOffset $Values[2]).Length)
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_ASSIGN_VAR] = {
    param($State, $Entry)
    $Values = $Entry.Values
    if (@($Values[2..4] | Where-Object { Test-NSISStringOperandUnknown -State $State -RelativeOffset $_ }).Count -gt 0) {
      Set-NSISVariableUnknown -State $State -Index ([Math]::Abs($Values[1]))
      return $Script:NSIS_CONTINUE_RESULT
    }
    $Result = Get-NSISString -State $State -RelativeOffset $Values[2]
    $MaximumLengthText = Get-NSISString -State $State -RelativeOffset $Values[3]
    $NewLength = if ([string]::IsNullOrEmpty($MaximumLengthText)) { $Result.Length } else { Get-NSISInt -State $State -RelativeOffset $Values[3] }
    $Start = Get-NSISInt -State $State -RelativeOffset $Values[4]
    if ($Start -lt 0) { $Start += $Result.Length }
    if ($Start -lt 0) { $Result = '' } else {
      if ($Start -gt $Result.Length) { $Start = $Result.Length }
      $Result = $Result.Substring($Start)
    }
    if ($NewLength -lt 0) { $NewLength += $Result.Length }
    if ($NewLength -lt 0) { $NewLength = 0 }
    if ($Result.Length -gt $NewLength) { $Result = $Result.Substring(0, $NewLength) }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value $Result
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_STR_CMP] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $Left = Get-NSISString -State $State -RelativeOffset $Values[1]
    $Right = Get-NSISString -State $State -RelativeOffset $Values[2]
    $UnknownIndexes = @(
      Get-NSISStringVariableIndex -State $State -RelativeOffset $Values[1]
      Get-NSISStringVariableIndex -State $State -RelativeOffset $Values[2]
    ) | Where-Object { $State.UnknownVariables.Contains([int]$_) }
    if ($UnknownIndexes.Count -gt 0) {
      return [pscustomobject]@{
        Action           = 'Fork'
        Addresses        = [int[]]@($Values[3], $Values[4])
        PreferredAddress = $Values[4]
        Reason           = "StrCmp depends on unresolved NSIS variable(s): $($UnknownIndexes -join ', ')."
      }
    }
    $Equal = if ($Values[5] -eq 0) { $Left.Equals($Right, [StringComparison]::OrdinalIgnoreCase) } else { $Left -ceq $Right }
    [pscustomobject]@{ Action = 'Continue'; Address = if ($Equal) { $Values[3] } else { $Values[4] } }
  }
  $Handlers[$Script:NSIS_OPCODE_READ_ENV] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $InputValue = Get-NSISString -State $State -RelativeOffset $Values[2]

    # Both ReadEnvStr and ExpandEnvStrings compile to EW_READENVSTR. The former
    # wraps its name in percent signs and sets operand two, while the latter can
    # expand several tokens inside arbitrary text. ExpandEnvironmentStrings
    # preserves unknown tokens; ReadEnvStr then turns an unchanged result into
    # an empty string and increments exec_error.
    $ExpandedValue = [regex]::Replace($InputValue, '%(?<Name>[^%]+)%', {
        param($Match)
        $Name = [string]$Match.Groups['Name'].Value
        if ($State.Environment.ContainsKey($Name)) { return [string]$State.Environment[$Name] }
        $null = $State.UnknownEnvironment.Add($Name)
        return [string]$Match.Value
      })
    if ($Values[3] -ne 0 -and $ExpandedValue -ceq $InputValue) {
      $ExpandedValue = ''
      Set-NSISExecutionError -State $State
    }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value $ExpandedValue
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_GET_OS_INFO] = {
    param($State, $Entry)
    $Values = $Entry.Values
    if ($Values[4] -eq $Script:NSIS_GET_OS_INFO_KNOWN_FOLDER) {
      $FolderId = Get-NSISString -State $State -RelativeOffset $Values[3]
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value (Resolve-NSISKnownFolderPath -FolderId $FolderId)
    } elseif ($Values[4] -eq $Script:NSIS_GET_OS_INFO_READ_MEMORY) {
      $Address = Get-NSISInt -State $State -RelativeOffset $Values[3]
      $Specification = [uint32](Get-NSISInt -State $State -RelativeOffset $Values[5])
      $Value = Get-NSISOsInfoMemoryValue -Address $Address -Specification $Specification
      if ($null -ne $Value) { Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[2])) -Value $Value }
    }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_INT_CMP] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $UnknownIndexes = @(
      Get-NSISStringVariableIndex -State $State -RelativeOffset $Values[1]
      Get-NSISStringVariableIndex -State $State -RelativeOffset $Values[2]
    ) | Where-Object { $State.UnknownVariables.Contains([int]$_) }
    if ($UnknownIndexes.Count -gt 0) {
      return [pscustomobject]@{
        Action           = 'Fork'
        Addresses        = [int[]]@($Values[3], $Values[4], $Values[5])
        PreferredAddress = $Values[3]
        Reason           = "IntCmp depends on unresolved NSIS variable(s): $($UnknownIndexes -join ', ')."
      }
    }
    $Left = Get-NSISInt -State $State -RelativeOffset $Values[1]
    $Right = Get-NSISInt -State $State -RelativeOffset $Values[2]
    [pscustomobject]@{ Action = 'Continue'; Address = if ($Left -eq $Right) { $Values[3] } elseif ($Left -lt $Right) { $Values[4] } else { $Values[5] } }
  }
  $Handlers[$Script:NSIS_OPCODE_INT_OP] = {
    param($State, $Entry)
    $Values = $Entry.Values
    if (@($Values[2..3] | Where-Object { Test-NSISStringOperandUnknown -State $State -RelativeOffset $_ }).Count -gt 0) {
      Set-NSISVariableUnknown -State $State -Index ([Math]::Abs($Values[1]))
      return $Script:NSIS_CONTINUE_RESULT
    }
    $Left = Get-NSISInt -State $State -RelativeOffset $Values[2]
    $Right = Get-NSISInt -State $State -RelativeOffset $Values[3]
    if ($Values[4] -in @(3, 10) -and $Right -eq 0) {
      # NSIS returns zero and increments exec_error for division or remainder
      # by zero. IfErrors can consume this flag immediately afterward.
      Set-NSISExecutionError -State $State
    }
    $Result = switch ($Values[4]) {
      0 { $Left + $Right }; 1 { $Left - $Right }; 2 { $Left * $Right }
      3 { if ($Right -eq 0) { 0 } else { [int]($Left / $Right) } }
      4 { $Left -bor $Right }; 5 { $Left -band $Right }; 6 { $Left -bxor $Right }; 7 { [int]($Left -eq 0) }
      8 { [int]($Left -ne 0 -or $Right -ne 0) }; 9 { [int]($Left -ne 0 -and $Right -ne 0) }
      10 { if ($Right -eq 0) { 0 } else { $Left % $Right } }
      11 { $Left -shl $Right }; 12 { $Left -shr $Right }; 13 { [int](([uint32]$Left) -shr $Right) }
      default { $Left }
    }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value ([string]$Result)
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_INT_FMT] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $Format = Get-NSISString -State $State -RelativeOffset $Values[2]
    $Result = if ($Format.StartsWith('0x', [StringComparison]::OrdinalIgnoreCase)) { '0x{0:X8}' -f [uint32]$Values[3] } else { [string]$Values[3] }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value $Result
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_PUSH_POP] = {
    param($State, $Entry)
    $Values = $Entry.Values
    if ($Values[3] -ne 0) {
      $ExchangeIndex = $Values[3]
      if ($ExchangeIndex -lt $State.Stack.Count) {
        $TopIndex = $State.Stack.Count - 1; $TargetIndex = $TopIndex - $ExchangeIndex
        $Temporary = $State.Stack[$TopIndex]
        $TargetVal = $State.Stack[$TargetIndex]
        $State.Stack[$TopIndex] = if ($null -eq $TargetVal) { [NullString]::Value } else { $TargetVal }
        $State.Stack[$TargetIndex] = if ($null -eq $Temporary) { [NullString]::Value } else { $Temporary }
      } else {
        Set-NSISExecutionError -State $State
      }
    } elseif ($Values[2] -eq $Script:NSIS_POP_OPERATION) {
      $TargetIdx = [Math]::Abs($Values[1])
      if ($State.Stack.Count -gt 0) {
        $Value = $State.Stack[$State.Stack.Count - 1]
        $State.Stack.RemoveAt($State.Stack.Count - 1)
        if ($null -eq $Value) {
          $null = $State.Variables.Remove($TargetIdx)
          if ($State.PSObject.Properties['UnknownVariables']) { $null = $State.UnknownVariables.Add($TargetIdx) }
        } else {
          Set-NSISVariableValue -State $State -Index $TargetIdx -Value $Value
        }
      } else {
        Set-NSISExecutionError -State $State
        Set-NSISVariableValue -State $State -Index $TargetIdx -Value ''
      }
    } else { $State.Stack.Add((Get-NSISString -State $State -RelativeOffset $Values[1])) }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_REGISTER_DLL] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $Library = [IO.Path]::GetFileName((Get-NSISString -State $State -RelativeOffset $Values[1]))
    $Function = Get-NSISString -State $State -RelativeOffset $Values[2]
    if ($Library -ieq 'System.dll') { $null = Invoke-NSISSystemPluginCall -State $State -FunctionName $Function }
    elseif ($Library -ieq 'UserInfo.dll') { $null = Invoke-NSISUserInfoPluginCall -State $State -FunctionName $Function }
    elseif ($Library -ieq 'UAC.dll') { $null = Invoke-NSISUacPluginCall -State $State -FunctionName $Function }
    elseif ($Library -ieq 'nsProcess.dll') { $null = Invoke-NSISProcessPluginCall -State $State -FunctionName $Function }
    elseif ($Library -ieq 'registry.dll') { $null = Invoke-NSISRegistryPluginCall -State $State -FunctionName $Function }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_CREATE_SHORTCUT] = {
    param($State, $Entry)
    Add-NSISShortcutEvidence -State $State -Entry $Entry
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_SHELL_EXEC] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $Verb = Get-NSISString -State $State -RelativeOffset $Values[1]
    $Kind = if ([string]::IsNullOrWhiteSpace($Verb)) { 'ShellExec' } else { "ShellExec:$Verb" }
    Add-NSISExecutedPayload -State $State -Command (Get-NSISString -State $State -RelativeOffset $Values[2]) -Parameters (Get-NSISString -State $State -RelativeOffset $Values[3]) -Kind $Kind
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_EXECUTE] = {
    param($State, $Entry)
    $Values = $Entry.Values
    Add-NSISExecutedPayload -State $State -Command (Get-NSISString -State $State -RelativeOffset $Values[1]) -Kind $(if ($Values[3] -ne 0) { 'ExecWait' } else { 'Exec' })
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_COPY_FILES] = {
    param($State, $Entry)
    $Source = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[1])
    $Destination = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[2])
    $Records = @(Get-NSISMatchingVirtualFileRecord -State $State -Path $Source)
    foreach ($Record in $Records) {
      $TargetPath = if ($Records.Count -gt 1 -or $Destination.EndsWith('\')) { $Destination.TrimEnd('\') + '\' + [IO.Path]::GetFileName($Record.Path) } else { $Destination }
      $null = Set-NSISVirtualFileRecord -State $State -Path $TargetPath -Exists $true -IsDirectory $Record.IsDirectory -Content $Record.Content -FileVersion $Record.FileVersion -ProductVersion $Record.ProductVersion -LastWriteTimeHigh $Record.LastWriteTimeHigh -LastWriteTimeLow $Record.LastWriteTimeLow
    }
    if ($Records.Count -eq 0) {
      if ((Get-NSISPathExistence -State $State -Path $Source) -eq 'Unknown') { Set-NSISFileSystemExecutionError -State $State -Path $Source } else { Set-NSISExecutionError -State $State }
    }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_GET_FILE_TIME] = {
    param($State, $Entry)
    $Path = Resolve-NSISVirtualFullPath -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[3])
    $Record = @(Get-NSISMatchingVirtualFileRecord -State $State -Path $Path | Select-Object -First 1)
    if ($Record.Count -gt 0) {
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value ([string][uint32]$Record[0].LastWriteTimeHigh)
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[2])) -Value ([string][uint32]$Record[0].LastWriteTimeLow)
    } else {
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value ''
      Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[2])) -Value ''
      if ((Get-NSISPathExistence -State $State -Path $Path) -eq 'Unknown') { Set-NSISFileSystemExecutionError -State $State -Path $Path } else { Set-NSISExecutionError -State $State }
    }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_GET_DLL_VERSION] = {
    param($State, $Entry)
    Set-NSISFileVersionResult -State $State -Entry $Entry
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_DELETE_REG] = {
    param($State, $Entry)
    $Values = $Entry.Values
    Remove-NSISRegistryValue -State $State -Root (Resolve-NSISRegistryRoot -State $State -Root $Entry.Raw[2]) -Key (Get-NSISString -State $State -RelativeOffset $Values[3]) -Name (Get-NSISString -State $State -RelativeOffset $Values[4])
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_WRITE_REG] = { param($State, $Entry) Add-NSISRegistryWrite -State $State -Entry $Entry; $Script:NSIS_CONTINUE_RESULT }
  $Handlers[$Script:NSIS_OPCODE_READ_REG] = {
    param($State, $Entry)
    $Values = $Entry.Values
    $Root = Resolve-NSISRegistryRoot -State $State -Root $Entry.Raw[2]
    $Key = Get-NSISString -State $State -RelativeOffset $Values[3]
    $Name = Get-NSISString -State $State -RelativeOffset $Values[4]
    $Exists = $State.Registry.ContainsKey($Root) -and $State.Registry[$Root].ContainsKey($Key) -and $State.Registry[$Root][$Key].ContainsKey($Name)
    $Value = Get-NSISRegistryValue -State $State -Root $Root -Key $Key -Name $Name
    if (-not $Exists) { Set-NSISExecutionError -State $State }
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Values[1])) -Value $Value
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_EXTRACT_STUB_FILE] = $Handlers[$Script:NSIS_OPCODE_EXTRACT_FILE]
  $Handlers[$Script:NSIS_OPCODE_VERIFY_EXTERNAL_FILE] = {
    param($State, $Entry)
    $null = $State, $Entry
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_ENUM_REG] = {
    param($State, $Entry)
    $Root = Resolve-NSISRegistryRoot -State $State -Root $Entry.Raw[2]
    $Key = Get-NSISString -State $State -RelativeOffset $Entry.Values[3]
    $Index = Get-NSISInt -State $State -RelativeOffset $Entry.Values[4]
    $Value = Get-NSISRegistryEnumerationValue -State $State -Root $Root -Key $Key -Index $Index -EnumerateKeys ($Entry.Values[5] -ne 0)
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value $Value
    $Script:NSIS_CONTINUE_RESULT
  }
  foreach ($Opcode in @(
      $Script:NSIS_OPCODE_FILE_CLOSE,
      $Script:NSIS_OPCODE_FILE_OPEN,
      $Script:NSIS_OPCODE_FILE_WRITE,
      $Script:NSIS_OPCODE_FILE_READ,
      $Script:NSIS_OPCODE_FILE_SEEK,
      $Script:NSIS_OPCODE_FILE_WRITE_UTF16,
      $Script:NSIS_OPCODE_FILE_READ_UTF16
    )) {
    $Handlers[$Opcode] = { param($State, $Entry) Invoke-NSISFileOperation -State $State -Entry $Entry; $Script:NSIS_CONTINUE_RESULT }
  }
  foreach ($Opcode in @($Script:NSIS_OPCODE_FIND_CLOSE, $Script:NSIS_OPCODE_FIND_NEXT, $Script:NSIS_OPCODE_FIND_FIRST)) {
    $Handlers[$Opcode] = { param($State, $Entry) Invoke-NSISFindOperation -State $State -Entry $Entry; $Script:NSIS_CONTINUE_RESULT }
  }
  $Handlers[$Script:NSIS_OPCODE_SECTION_SET] = { param($State, $Entry) Invoke-NSISSectionOperation -State $State -Entry $Entry; $Script:NSIS_CONTINUE_RESULT }
  $Handlers[$Script:NSIS_OPCODE_INSTALL_TYPE_SET] = { param($State, $Entry) Invoke-NSISSectionOperation -State $State -Entry $Entry; $Script:NSIS_CONTINUE_RESULT }
  $Handlers[$Script:NSIS_OPCODE_WRITE_INI] = {
    param($State, $Entry)
    Add-NSISIniWrite -State $State -Entry $Entry
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_READ_INI] = {
    param($State, $Entry)
    $Section = Get-NSISString -State $State -RelativeOffset $Entry.Values[2]
    $Key = Get-NSISString -State $State -RelativeOffset $Entry.Values[3]
    $File = Get-NSISString -State $State -RelativeOffset $Entry.Values[4]
    $Exists = $State.IniFiles.ContainsKey($File) -and $State.IniFiles[$File].ContainsKey($Section) -and $State.IniFiles[$File][$Section].ContainsKey($Key)
    Set-NSISVariableValue -State $State -Index ([Math]::Abs($Entry.Values[1])) -Value (Get-NSISIniValue -State $State -File $File -Section $Section -Key $Key)
    if (-not $Exists) { Set-NSISExecutionError -State $State }
    $Script:NSIS_CONTINUE_RESULT
  }
  $Handlers[$Script:NSIS_OPCODE_WRITE_UNINSTALLER] = {
    param($State, $Entry)
    Add-NSISFile -State $State -Path (Get-NSISString -State $State -RelativeOffset $Entry.Values[1])
    $Script:NSIS_CONTINUE_RESULT
  }
  return $Handlers
}

$Script:NSIS_OPCODE_HANDLERS = Initialize-NSISOpcodeHandlers

function Invoke-NSISEntry {
  <#
  .SYNOPSIS
    Dispatch one canonical NSIS instruction to the abstract system emulator.
  .PARAMETER State
    Mutable abstract variables, stack, registry, filesystem, and effect logs.
  .PARAMETER Entry
    Canonical instruction retaining raw and format-layout operands.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$Entry
  )

  $Handler = $Script:NSIS_OPCODE_HANDLERS[[int]$Entry.Opcode]
  if (-not $Handler) {
    $Opcode = [int]$Entry.Opcode
    if ($State.UnsupportedOpcodes.Add($Opcode)) {
      Set-NSISUnknownCondition -State $State -Reason "NSIS opcode $Opcode (raw $($Entry.RawOpcode)) has no bounded emulator handler; subsequent effects on this path are conditional."
      $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + "Opcode:$Opcode" | Select-Object -Unique)
    }
    return $Script:NSIS_CONTINUE_RESULT
  }
  return & $Handler $State $Entry
}

