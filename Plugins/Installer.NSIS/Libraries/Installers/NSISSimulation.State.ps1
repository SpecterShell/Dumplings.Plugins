# SPDX-License-Identifier: GPL-3.0-or-later

function Get-NSISStateCommandTable {
  <#
  .SYNOPSIS
    Return the compact managed command table for an NSIS execution state.
  .PARAMETER State
    Mutable NSIS simulation state, either parsed via Get-NSISFormatContext or synthesized in tests.
  #>
  [OutputType([object])]
  param ([Parameter(Mandatory)][pscustomobject]$State)

  if ($State.PSObject.Properties['CommandTable'] -and $null -ne $State.CommandTable) {
    return $State.CommandTable
  }
  Import-NSISManagedEngine
  $IsNsisBi = $State.PSObject.Properties['VersionInfo'] -and $State.VersionInfo -and
  $State.VersionInfo.PSObject.Properties['IsNsisBi'] -and [bool]$State.VersionInfo.IsNsisBi
  $RawEntries = if ($State.PSObject.Properties['Entries'] -and $null -ne $State.Entries) { [object[]]@($State.Entries) } else { [object[]]@() }
  return [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries($RawEntries, $IsNsisBi)
}

function Get-NSISAnsiEncoding {
  <#
  .SYNOPSIS
    Resolve the byte encoding used for ANSI NSIS literal text.
  .PARAMETER LanguageId
    Windows language identifier from the selected NSIS language table.
  .PARAMETER CodePage
    Explicit compiler/source code page supplied by the caller.
  #>
  [OutputType([System.Text.Encoding])]
  param (
    [int]$LanguageId,
    [int]$CodePage
  )

  [Text.Encoding]::RegisterProvider([Text.CodePagesEncodingProvider]::Instance)
  if ($CodePage -gt 0) { return [Text.Encoding]::GetEncoding($CodePage) }
  if ($LanguageId -gt 0) {
    try { return [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::GetCultureInfo($LanguageId).TextInfo.ANSICodePage) } catch { }
  }
  return [Text.Encoding]::GetEncoding(1252)
}

function New-NSISStringReader {
  <#
  .SYNOPSIS
    Open a cursor over one compiled operand using the detected string ABI.
  .PARAMETER State
    Parser state holding the decompressed string table, code page and format profile.
  .PARAMETER RelativeOffset
    Starting offset in bytes for ANSI tables or code units for UTF-16 tables.
  #>
  param ([pscustomobject]$State, [int]$RelativeOffset)

  if (-not $Script:NSISStringReaderLoaded) {
    Import-NSISStringReader
    $Script:NSISStringReaderLoaded = $true
  }
  $Version = $State.VersionInfo
  $Route = $Version.PSObject.Properties['StringRoute']?.Value
  if (-not $Route) {
    # Standalone simulation states need not include a parsed format profile.
    $Route = if ($Version.Unicode -and $Version.Type -like 'Park*') { 'park-unicode' } elseif ($Version.IsV3) {
      if ($Version.Unicode) { 'nsis3-unicode' } else { 'nsis3-ansi' }
    } else { 'nsis2-ansi' }
  }
  $Encoding = if (-not $Version.Unicode) {
    if ($State.PSObject.Properties['AnsiEncoding'] -and $State.AnsiEncoding) { $State.AnsiEncoding } else { Get-NSISAnsiEncoding -LanguageId $Script:NSIS_DEFAULT_LANGUAGE }
  }
  return [Dumplings.InstallerParsers.NSIS.NsisStringReader]::new($State.StringsBlock, $RelativeOffset, $Version.Unicode, $Route, $Encoding)
}

function Get-NSISVariableLayout {
  <#
  .SYNOPSIS
    Resolve predefined-variable indexes for the selected catalog profile.
  .PARAMETER State
    Initialized NSIS state containing VersionInfo.VariableRoute.
  #>
  [OutputType([hashtable])]
  param ([Parameter(Mandatory)][pscustomobject]$State)

  $Route = Get-NSISVariableRoute -State $State
  $Layout = $Script:NSISFormatCatalog.VariableLayouts[$Route]
  if (-not $Layout) { throw "NSIS variable route '$Route' is not implemented." }
  return $Layout
}

function Get-NSISVariableRoute {
  <#
  .SYNOPSIS
    Resolve the predefined-variable route for a parser state.
  .PARAMETER State
    NSIS execution state. Catalog-aware states expose VersionInfo.VariableRoute;
    older synthetic states use the current NSIS layout for compatibility.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][pscustomobject]$State)

  if (-not $State.PSObject.Properties['VersionInfo'] -or $null -eq $State.VersionInfo) {
    return 'current'
  }
  $Property = $State.VersionInfo.PSObject.Properties['VariableRoute']
  if ($Property -and -not [string]::IsNullOrWhiteSpace([string]$Property.Value)) {
    return [string]$Property.Value
  }
  return 'current'
}

function Get-NSISVariableValue {
  <#
  .SYNOPSIS
    Resolve a compiled NSIS variable reference
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Index
    The compiled variable index
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The compiled variable index')]
    [int]$Index
  )

  if ($State.PSObject.Properties['UnknownVariables'] -and $State.UnknownVariables.Contains($Index)) {
    return "`$_NSIS_UNKNOWN_VAR_${Index}_"
  }
  if ($State.Variables.ContainsKey($Index)) { return [string]$State.Variables[$Index] }

  $VariableLayout = Get-NSISVariableLayout -State $State
  if ($null -ne $VariableLayout.ExePath -and $Index -eq $VariableLayout.ExePath) { return '$EXEPATH' }
  if ($null -ne $VariableLayout.ExeFile -and $Index -eq $VariableLayout.ExeFile) { return Split-Path -Path $State.Path -Leaf }
  if ($Index -eq $VariableLayout.Click) { return 'Click Next to continue.' }

  switch ($Index) {
    $Script:NSIS_PREDEFINED_VAR_CMDLINE { return $State.CommandLine }
    $Script:NSIS_PREDEFINED_VAR_EXEDIR { return '$EXEDIR' }
    $Script:NSIS_PREDEFINED_VAR_LANGUAGE { return [string]$State.LanguageTable.LanguageId }
    $Script:NSIS_PREDEFINED_VAR_TEMP { return '$TEMP' }
    $Script:NSIS_PREDEFINED_VAR_PLUGINSDIR { return '$PLUGINSDIR' }
    default { return '' }
  }
}

function Set-NSISVariableValue {
  <#
  .SYNOPSIS
    Write a compiled NSIS variable and track the inferred installation directory
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Index
    The compiled variable index
  .PARAMETER Value
    The resolved string value
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The compiled variable index')]
    [int]$Index,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The resolved string value')]
    [string]$Value
  )

  if ($State.PSObject.Properties['UnknownVariables']) { $null = $State.UnknownVariables.Remove($Index) }
  $State.Variables[$Index] = $Value

  if ($Index -eq $Script:NSIS_PREDEFINED_VAR_INSTDIR) {
    # Retain the simulator's initial directory inference. After seeding, SetOutPath
    # writes only $OUTDIR. Recursive File bytecode explicitly saves/restores $_OUTDIR.
    $SavedOutDir = (Get-NSISVariableLayout -State $State).SavedOutDir
    $State.Variables[$Script:NSIS_PREDEFINED_VAR_OUTDIR] = $Value
    if ($null -ne $SavedOutDir) { $State.Variables[$SavedOutDir] = $Value }
    if (-not [string]::IsNullOrWhiteSpace($Value)) { $State.Metadata.DefaultInstallLocation = $Value }
  }
}

function Set-NSISVariableUnknown {
  <#
  .SYNOPSIS
    Mark a destination variable unresolved after divergent branch values merge.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Index
    Compiled variable index.
  #>
  [OutputType([void])]
  param ([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][int]$Index)

  $null = $State.Variables.Remove($Index)
  $null = $State.UnknownVariables.Add($Index)
  if ($Index -eq $Script:NSIS_PREDEFINED_VAR_INSTDIR) { $State.Metadata.DefaultInstallLocation = $null }
}

function Test-NSISStringOperandUnknown {
  <#
  .SYNOPSIS
    Test whether one compiled string depends on an unresolved variable.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER RelativeOffset
    String-table operand offset.
  #>
  [OutputType([bool])]
  param ([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][int]$RelativeOffset)

  # A compiled operand cannot depend on an unknown variable if all registers are known.
  if (-not $State.PSObject.Properties['UnknownVariables'] -or $State.UnknownVariables.Count -eq 0) { return $false }
  foreach ($Index in @(Get-NSISStringVariableIndex -State $State -RelativeOffset $RelativeOffset)) {
    if ($State.UnknownVariables.Contains([int]$Index)) { return $true }
  }
  return $false
}

function Resolve-NSISShellValue {
  <#
  .SYNOPSIS
    Resolve a compiled NSIS shell-folder control code
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Character
    The raw 16-bit shell payload
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The raw 16-bit shell payload')]
    [uint16]$Character
  )

  # NSIS packs two shell-folder indexes or an indirect string reference into one
  # 16-bit control payload. Decode both bytes without consulting the host shell.
  $Bytes = [System.BitConverter]::GetBytes($Character)
  $Index1 = $Bytes[0]
  $Index2 = $Bytes[1]

  # The high bit selects an indirect registry-name string; bit 6 distinguishes
  # 64-bit Program Files/Common Files from their 32-bit counterparts.
  if (($Index1 -band 0x80) -ne 0) {
    $StringOffset = $Index1 -band 0x3F
    $Is64BitFolder = ($Index1 -band 0x40) -ne 0
    $ShellString = Get-NSISString -State $State -RelativeOffset $StringOffset

    switch ($ShellString) {
      'ProgramFilesDir' {
        return $(if ($Is64BitFolder) { '%ProgramFiles%' } else { '%ProgramFiles(x86)%' })
      }
      'CommonFilesDir' {
        return $(if ($Is64BitFolder) { '%ProgramFiles%\Common Files' } else { '%ProgramFiles(x86)%\Common Files' })
      }
      default { return $ShellString }
    }
  }

  # Ordinary payloads carry primary/fallback CSIDL indexes. Return the first
  # mapped deterministic path and leave unknown identifiers unresolved.
  if ($Index1 -lt $Script:NSIS_SHELL_STRINGS.Count -and $Script:NSIS_SHELL_STRINGS[$Index1]) { return [string]$Script:NSIS_SHELL_STRINGS[$Index1] }
  if ($Index2 -lt $Script:NSIS_SHELL_STRINGS.Count -and $Script:NSIS_SHELL_STRINGS[$Index2]) { return [string]$Script:NSIS_SHELL_STRINGS[$Index2] }
  return ''
}

function ConvertTo-NSISSymbolicVariable {
  <#
  .SYNOPSIS
    Render a compiled NSIS variable index using the stable source spelling
  .PARAMETER Index
    Zero-based NSIS variable-table index encoded in a string control sequence.
  .PARAMETER VariableRoute
    Catalogued predefined-variable layout.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The compiled NSIS variable index')]
    [ValidateRange(0, [int]::MaxValue)]
    [int]$Index,

    [ValidateSet('legacy-200', 'legacy-225', 'current')]
    [string]$VariableRoute = 'current'
  )

  # User variables occupy $0..$9 and $R0..$R9. Modern NSIS then exposes twelve
  # predefined variables; compiler-private variables use the $_N_ notation that
  # 7-Zip presents in its NSIS archive catalog.
  if ($Index -lt 10) { return '$' + $Index }
  if ($Index -lt 20) { return '$R' + ($Index - 10) }
  $Layout = $Script:NSISFormatCatalog.VariableLayouts[$VariableRoute]
  $Names = @('CMDLINE', 'INSTDIR', 'OUTDIR', 'EXEDIR', 'LANGUAGE', 'TEMP', 'PLUGINSDIR')
  $InternalIndex = $Index - 20
  if ($InternalIndex -lt $Names.Count) { return '$' + $Names[$InternalIndex] }
  if ($null -ne $Layout.ExePath -and $Index -eq $Layout.ExePath) { return '$EXEPATH' }
  if ($null -ne $Layout.ExeFile -and $Index -eq $Layout.ExeFile) { return '$EXEFILE' }
  if ($Index -eq $Layout.HwndParent) { return '$HWNDPARENT' }
  if ($Index -eq $Layout.Click) { return '$_CLICK' }
  if ($null -ne $Layout.SavedOutDir -and $Index -eq $Layout.SavedOutDir) { return '$_OUTDIR' }
  return '$_' + ($Index - $Layout.CustomVariableBase) + '_'
}

function Resolve-NSISSymbolicShellValue {
  <#
  .SYNOPSIS
    Render an NSIS shell-folder control payload without consulting the host
  .PARAMETER State
    Initialized NSIS parser state containing the source string table.
  .PARAMETER Character
    Packed primary and fallback shell-folder indexes.
  .PARAMETER Depth
    Current bounded symbolic-string recursion depth.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][uint16]$Character,
    [ValidateRange(0, 32)][int]$Depth = 0
  )

  $Bytes = [BitConverter]::GetBytes($Character)
  $Index1 = [int]$Bytes[0]
  $Index2 = [int]$Bytes[1]

  # The high bit selects a registry-backed Program Files/Common Files lookup;
  # bit 6 selects its 64-bit view. Keep unsupported values explicit rather than
  # resolving them against the machine running Dumplings.
  if (($Index1 -band 0x80) -ne 0) {
    $StringOffset = $Index1 -band 0x3F
    $RegistryName = Get-NSISSymbolicString -State $State -RelativeOffset $StringOffset -Depth ($Depth + 1)
    $Suffix = if (($Index1 -band 0x40) -ne 0) { '64' } else { '' }
    switch ($RegistryName) {
      'ProgramFilesDir' { return '$PROGRAMFILES' + $Suffix }
      'CommonFilesDir' { return '$COMMONFILES' + $Suffix }
      default { return '$_ERROR_UNSUPPORTED_VALUE_REGISTRY_(' + $RegistryName + ')' }
    }
  }

  foreach ($Index in @($Index1, $Index2)) {
    if ($Index -lt $Script:NSIS_SYMBOLIC_SHELL_STRINGS.Count -and $Script:NSIS_SYMBOLIC_SHELL_STRINGS[$Index]) {
      return '$' + $Script:NSIS_SYMBOLIC_SHELL_STRINGS[$Index]
    }
  }
  return '$_ERROR_UNSUPPORTED_SHELL_[' + $Index1 + ',' + $Index2 + ']'
}

function Read-NSISStringOperand {
  <#
  .SYNOPSIS
    Read literal runs directly from the string block and expand controls against the current simulation state.
  .PARAMETER State
    Owns the decompressed block, code page and mutable execution environment.
  .PARAMETER RelativeOffset
    Nonnegative offset in ANSI bytes or UTF-16 code units.
  .PARAMETER Depth
    Current recursion depth, propagated when a control refers to another string.
  .PARAMETER Symbolic
    Preserve variable and language names rather than reading mutable values.
  #>
  [OutputType([string])]
  param ([pscustomobject]$State, [int]$RelativeOffset, [int]$Depth, [switch]$Symbolic)

  $Version = $State.VersionInfo
  $Width = if ($Version.Unicode) { 2 } else { 1 }
  if ([long]$RelativeOffset * $Width -ge $State.StringsBlock.Length) {
    if ($Symbolic) { return '$_ERROR_BAD_STRING_' }
    return ''
  }
  $Reader = New-NSISStringReader -State $State -RelativeOffset $RelativeOffset
  $Literal = $Reader.ReadLiteral()
  $Kind = $Reader.ReadControl()
  if (-not $Kind) { return $Literal }

  $Builder = [Text.StringBuilder]::new($Literal)
  while ($Kind) {
    $Payload = $Reader.Payload
    switch ($Kind) {
      'Skip' {
        $null = $Builder.Append($Reader.EscapedLiteral($Symbolic.IsPresent))
      }
      'Shell' {
        if ($Symbolic) { $null = $Builder.Append((Resolve-NSISSymbolicShellValue -State $State -Character $Payload -Depth $Depth)) }
        else { $null = $Builder.Append((Resolve-NSISShellValue -State $State -Character $Payload)) }
      }
      'Var' {
        $Number = $Reader.Number
        if ($Symbolic) { $null = $Builder.Append((ConvertTo-NSISSymbolicVariable -Index $Number -VariableRoute (Get-NSISVariableRoute -State $State))) }
        else { $null = $Builder.Append((Get-NSISVariableValue -State $State -Index $Number)) }
      }
      'Lang' {
        $Number = $Reader.Number
        if ($Symbolic) { $null = $Builder.Append(('$(LSTR_' + $Number + ')')) }
        elseif ($State.LanguageTable -and $Number -lt $State.LanguageTable.StringOffsets.Count) {
          $Offset = $State.LanguageTable.StringOffsets[$Number]
          if ($Offset -ne 0) { $null = $Builder.Append((Get-NSISString -State $State -RelativeOffset $Offset -Depth ($Depth + 1))) }
        }
      }
    }
    $null = $Builder.Append($Reader.ReadLiteral())
    $Kind = $Reader.ReadControl()
  }
  return $Builder.ToString()
}

function Get-NSISSymbolicString {
  <#
  .SYNOPSIS
    Decode an NSIS string while preserving variables, shell folders, and language references
  .PARAMETER State
    Initialized NSIS parser state containing strings and command-layout evidence.
  .PARAMETER RelativeOffset
    String-table offset, measured in characters for Unicode installers.
  .PARAMETER Depth
    Current recursion depth for registry-backed shell strings.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][int]$RelativeOffset,
    [ValidateRange(0, 32)][int]$Depth = 0
  )

  if ($Depth -ge 8) { return '$_ERROR_STRING_RECURSION_' }
  if ($RelativeOffset -lt 0) {
    return '$(LSTR_' + [Math]::Abs($RelativeOffset + 1) + ')'
  }

  return Read-NSISStringOperand -State $State -RelativeOffset $RelativeOffset -Depth $Depth -Symbolic
}

function Get-NSISPayloadEntries {
  <#
  .SYNOPSIS
    Build a 7-Zip-style payload path catalog from normalized NSIS commands.
  .PARAMETER State
    Initialized NSIS parser state containing normalized command and string tables.
  .PARAMETER HeaderData
    Validated first-header and archive layout evidence.
  .PARAMETER Name
    Wildcard matched against the compiled operand, archive path, safe path, and base name.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$HeaderData,
    [Parameter(Mandatory)][string]$Name
  )

  Import-NSISManagedEngine
  $Table = Get-NSISStateCommandTable -State $State
  $Version = $State.VersionInfo
  $Route = $Version.PSObject.Properties['StringRoute']?.Value
  if (-not $Route) {
    $Route = if ($Version.Unicode -and $Version.Type -like 'Park*') { 'park-unicode' } elseif ($Version.IsV3) {
      if ($Version.Unicode) { 'nsis3-unicode' } else { 'nsis3-ansi' }
    } else { 'nsis2-ansi' }
  }
  $Encoding = if (-not $Version.Unicode) {
    if ($State.PSObject.Properties['AnsiEncoding'] -and $State.AnsiEncoding) { $State.AnsiEncoding } else { Get-NSISAnsiEncoding -LanguageId $Script:NSIS_DEFAULT_LANGUAGE }
  }
  $VariableRoute = Get-NSISVariableRoute -State $State
  $SavedOutDir = (Get-NSISVariableLayout -State $State).SavedOutDir
  $SavedOutDirIndex = if ($null -ne $SavedOutDir) { [int]$SavedOutDir } else { -1 }

  return [Dumplings.InstallerParsers.NSIS.NsisFormatEngine]::CollectPayloadEntries(
    $Table,
    $State.StringsBlock,
    [bool]$Version.Unicode,
    $Route,
    $Encoding,
    $VariableRoute,
    $SavedOutDirIndex,
    [bool]$HeaderData.IsNsisBi,
    [bool]$HeaderData.HasExternalFile,
    $Name,
    $Script:NSIS_MAX_EXTRACTION_FILE_COUNT
  )
}

function Get-NSISString {
  <#
  .SYNOPSIS
    Decode a compiled NSIS string from the strings block
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER RelativeOffset
    The compiled relative string offset
  .PARAMETER Depth
    Current recursion depth for language and shell indirections.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The compiled relative string offset')]
    [int]$RelativeOffset,

    [ValidateRange(0, 32)][int]$Depth = 0
  )

  if ($Depth -ge 16) {
    if ($State.PSObject.Properties['Diagnostics']) { $State.Diagnostics.Add('An NSIS string recursion or language-reference cycle exceeded the supported depth.') }
    return '$_ERROR_STRING_RECURSION_'
  }

  if ($RelativeOffset -lt 0) {
    # Negative offsets encode language-table indices rather than byte positions.
    $LanguageIndex = [Math]::Abs($RelativeOffset + 1)
    if (-not $State.LanguageTable -or $LanguageIndex -ge $State.LanguageTable.StringOffsets.Count) { return '' }
    $ResolvedOffset = $State.LanguageTable.StringOffsets[$LanguageIndex]
    if ($ResolvedOffset -eq 0) { return '' }
    return Get-NSISString -State $State -RelativeOffset $ResolvedOffset -Depth ($Depth + 1)
  }

  return Read-NSISStringOperand -State $State -RelativeOffset $RelativeOffset -Depth $Depth
}

function Get-NSISStringVariableIndex {
  <#
  .SYNOPSIS
    Read the variable references encoded in one compiled NSIS string
  .PARAMETER State
    The mutable NSIS execution state containing the strings block
  .PARAMETER RelativeOffset
    The string-table offset, measured in characters for Unicode installers
  #>
  [OutputType([int[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The compiled relative string offset')]
    [int]$RelativeOffset
  )

  if ($RelativeOffset -lt 0) { return }
  (New-NSISStringReader -State $State -RelativeOffset $RelativeOffset).ReadVariableIndices()
}

function Resolve-NSISDirectString {
  <#
  .SYNOPSIS
    Resolve a direct registry string using nearby compiled StrCpy assignments
  .DESCRIPTION
    A direct uninstall-write scan does not follow control flow. Resolve only the
    nearest lexical assignments needed by the registry operand so unrelated
    plug-in stack values cannot leak into ARP paths.
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER RelativeOffset
    The compiled string-table offset to resolve
  .PARAMETER EntryIndex
    The zero-based command index containing the string operand
  .PARAMETER VisitedVariables
    Variable indexes already being resolved, used to stop assignment cycles
  .PARAMETER Depth
    The current bounded recursive-resolution depth
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The compiled string-table offset')]
    [int]$RelativeOffset,

    [Parameter(Mandatory, HelpMessage = 'The command index containing the string operand')]
    [int]$EntryIndex,

    [Parameter(HelpMessage = 'Variable indexes already being resolved')]
    [System.Collections.Generic.HashSet[int]]$VisitedVariables,

    [Parameter(HelpMessage = 'The current recursive-resolution depth')]
    [int]$Depth = 0
  )

  if ($Depth -ge 16) { return Get-NSISString -State $State -RelativeOffset $RelativeOffset }
  if (-not $VisitedVariables) { $VisitedVariables = [System.Collections.Generic.HashSet[int]]::new() }

  $SavedVariables = [System.Collections.Generic.List[object]]::new()
  try {
    foreach ($VariableIndex in @(Get-NSISStringVariableIndex -State $State -RelativeOffset $RelativeOffset)) {
      # Predefined runtime paths are established by initialization and must not
      # be replaced by unrelated lexical assignments from other code segments.
      if ($VariableIndex -ge $Script:NSIS_PREDEFINED_VAR_CMDLINE -and
        $VariableIndex -lt (Get-NSISVariableLayout -State $State).CustomVariableBase) { continue }
      if (-not $VisitedVariables.Add($VariableIndex)) { continue }

      $Table = Get-NSISStateCommandTable -State $State
      $AssignIndex = $Table.FindPreviousAssignVarIndex($EntryIndex, $VariableIndex)
      if ($AssignIndex -lt 0) {
        $null = $VisitedVariables.Remove($VariableIndex)
        continue
      }
      $Assignment = [pscustomobject]@{ Entry = $Table.GetEntryObject($AssignIndex); Index = $AssignIndex }

      $HadValue = $State.Variables.ContainsKey($VariableIndex)
      $SavedVariables.Add([pscustomobject]@{
          Index    = $VariableIndex
          HadValue = $HadValue
          Value    = if ($HadValue) { $State.Variables[$VariableIndex] } else { $null }
        })
      $ResolvedValue = Resolve-NSISDirectString -State $State -RelativeOffset $Assignment.Entry.Values[2] -EntryIndex $Assignment.Index -VisitedVariables $VisitedVariables -Depth ($Depth + 1)
      $State.Variables[$VariableIndex] = $ResolvedValue
      $null = $VisitedVariables.Remove($VariableIndex)
    }

    return Get-NSISString -State $State -RelativeOffset $RelativeOffset
  } finally {
    # Temporary data-flow values must not alter later control-flow simulation.
    for ($Index = $SavedVariables.Count - 1; $Index -ge 0; $Index--) {
      $Saved = $SavedVariables[$Index]
      if ($Saved.HadValue) {
        $State.Variables[$Saved.Index] = $Saved.Value
      } else {
        $null = $State.Variables.Remove($Saved.Index)
      }
    }
  }
}

function Get-NSISInt {
  <#
  .SYNOPSIS
    Resolve a compiled NSIS string operand into an integer
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER RelativeOffset
    The compiled relative string offset
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The compiled relative string offset')]
    [int]$RelativeOffset
  )

  $Value = (Get-NSISString -State $State -RelativeOffset $RelativeOffset).Trim()
  if ([string]::IsNullOrWhiteSpace($Value)) { return 0 }

  if ($Value.StartsWith('0x', [System.StringComparison]::OrdinalIgnoreCase)) {
    return [int]::Parse($Value.Substring(2), [System.Globalization.NumberStyles]::HexNumber, [System.Globalization.CultureInfo]::InvariantCulture)
  }

  $ParsedValue = 0
  if ([int]::TryParse($Value, [ref]$ParsedValue)) {
    return $ParsedValue
  } else {
    return 0
  }
}

function Resolve-NSISAddress {
  <#
  .SYNOPSIS
    Resolve an NSIS jump address, including the negative address indirection form
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Address
    The compiled jump address
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The compiled jump address')]
    [int]$Address
  )

  if ($Address -ge 0) { return $Address }

  $Index = [Math]::Abs($Address) - 1
  $VariableValue = Get-NSISVariableValue -State $State -Index $Index
  $ResolvedAddress = 0
  if ([int]::TryParse($VariableValue, [ref]$ResolvedAddress)) {
    return $ResolvedAddress
  } else {
    return 0
  }
}

function ConvertTo-NSISVirtualPath {
  <#
  .SYNOPSIS
    Normalize a Windows target path without resolving it on the parser host.
  .PARAMETER Path
    Literal or symbolic Windows path used by the compiled installer.
  #>
  [OutputType([string])]
  param ([AllowEmptyString()][Parameter(Mandatory)][string]$Path)

  if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
  $Normalized = $Path.Replace('/', '\')
  if ($Normalized.Length -gt 3) { $Normalized = $Normalized.TrimEnd('\') }
  return $Normalized
}

function Set-NSISVirtualFileRecord {
  <#
  .SYNOPSIS
    Store one explicit target filesystem fact in the virtual runtime.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Path
    Symbolic target path.
  .PARAMETER Exists
    Whether the target is known to exist.
  .PARAMETER IsDirectory
    Whether the target is a directory.
  .PARAMETER Content
    Optional bounded file bytes or text used by virtual FileRead operations.
  .PARAMETER FileVersion
    Optional dotted PE file version.
  .PARAMETER ProductVersion
    Optional dotted PE product version.
  .PARAMETER LastWriteTimeHigh
    High uint32 of the Windows FILETIME.
  .PARAMETER LastWriteTimeLow
    Low uint32 of the Windows FILETIME.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][string]$Path,
    [bool]$Exists = $true,
    [bool]$IsDirectory,
    [AllowNull()][object]$Content,
    [string]$FileVersion,
    [string]$ProductVersion,
    [uint32]$LastWriteTimeHigh,
    [uint32]$LastWriteTimeLow
  )

  $NormalizedPath = ConvertTo-NSISVirtualPath -Path $Path
  if ([string]::IsNullOrWhiteSpace($NormalizedPath)) { return $null }
  # Focused tests and consumers can provide a minimal simulation state. Create
  # the virtual containers lazily instead of requiring a full parsed installer.
  if (-not $State.PSObject.Properties['FileSystem']) { $State | Add-Member -NotePropertyName FileSystem -NotePropertyValue @{} }
  if (-not $State.PSObject.Properties['Directories']) { $State | Add-Member -NotePropertyName Directories -NotePropertyValue ([System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)) }
  if (-not $State.PSObject.Properties['Files']) { $State | Add-Member -NotePropertyName Files -NotePropertyValue ([System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)) }
  if ($Content -is [System.Collections.ICollection] -and $Content.Count -gt $Script:NSIS_MAX_VIRTUAL_FILE_BYTES) {
    throw "The virtual NSIS file '$NormalizedPath' exceeds the $Script:NSIS_MAX_VIRTUAL_FILE_BYTES-byte content limit."
  }
  $Record = [pscustomobject]@{
    Path              = $NormalizedPath
    Exists            = $Exists
    IsDirectory       = $IsDirectory
    Content           = $Content
    FileVersion       = $FileVersion
    ProductVersion    = $ProductVersion
    LastWriteTimeHigh = $LastWriteTimeHigh
    LastWriteTimeLow  = $LastWriteTimeLow
  }
  $State.FileSystem[$NormalizedPath] = $Record
  if ($Exists) {
    if ($IsDirectory) { $null = $State.Directories.Add($NormalizedPath) } else { $null = $State.Files.Add($NormalizedPath) }
  } else {
    $null = $State.Directories.Remove($NormalizedPath)
    $null = $State.Files.Remove($NormalizedPath)
  }
  return $Record
}

function Get-NSISVirtualFileRecord {
  <#
  .SYNOPSIS
    Read one exact target filesystem fact from the virtual runtime.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Path
    Symbolic target path.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [AllowEmptyString()][Parameter(Mandatory)][string]$Path
  )

  $NormalizedPath = ConvertTo-NSISVirtualPath -Path $Path
  if (-not $State.PSObject.Properties['FileSystem']) { return $null }
  if ($State.FileSystem.ContainsKey($NormalizedPath)) { return $State.FileSystem[$NormalizedPath] }
  return $null
}

function Add-NSISDirectory {
  <#
  .SYNOPSIS
    Record a directory in the simulated NSIS file system
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Path
    The directory path
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The directory path')]
    [string]$Path
  )

  if (-not [string]::IsNullOrWhiteSpace($Path)) {
    $null = Set-NSISVirtualFileRecord -State $State -Path $Path -Exists $true -IsDirectory $true
  }
}

function Add-NSISFile {
  <#
  .SYNOPSIS
    Record a file in the simulated NSIS file system
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Path
    The file path
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The file path')]
    [string]$Path,

    [AllowNull()][object]$Content,

    [string]$FileVersion,

    [string]$ProductVersion,

    [uint32]$LastWriteTimeHigh,

    [uint32]$LastWriteTimeLow
  )

  if (-not [string]::IsNullOrWhiteSpace($Path)) {
    $null = Set-NSISVirtualFileRecord -State $State -Path $Path -Exists $true -Content $Content -FileVersion $FileVersion -ProductVersion $ProductVersion -LastWriteTimeHigh $LastWriteTimeHigh -LastWriteTimeLow $LastWriteTimeLow
  }
}

function Get-NSISPathExistence {
  <#
  .SYNOPSIS
    Resolve a target path predicate as Present, Absent, or Unknown.
  .DESCRIPTION
    Files created by the simulated installer and explicit caller facts are
    authoritative. An unlisted path is unknown unless the caller declared its
    target filesystem snapshot complete.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Path
    Exact path or wildcard consumed by IfFileExists and FindFirst.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [AllowEmptyString()][Parameter(Mandatory)][string]$Path
  )

  $NormalizedPath = ConvertTo-NSISVirtualPath -Path $Path
  $HasWildcard = $NormalizedPath.IndexOfAny([char[]]'*?') -ge 0
  if (-not $State.PSObject.Properties['FileSystem']) {
    return $(if ($State.PSObject.Properties['FileSystemComplete'] -and $State.FileSystemComplete) { 'Absent' } else { 'Unknown' })
  }
  if ($HasWildcard) {
    $Pattern = [System.Management.Automation.WildcardPattern]::new($NormalizedPath, [System.Management.Automation.WildcardOptions]::IgnoreCase)
    foreach ($Record in $State.FileSystem.Values) {
      if ($Record.Exists -and $Pattern.IsMatch([string]$Record.Path)) { return 'Present' }
    }
  } else {
    $Record = Get-NSISVirtualFileRecord -State $State -Path $NormalizedPath
    if ($Record) { return $(if ($Record.Exists) { 'Present' } else { 'Absent' }) }
  }

  return $(if ($State.PSObject.Properties['FileSystemComplete'] -and $State.FileSystemComplete) { 'Absent' } else { 'Unknown' })
}

function Test-NSISPathExists {
  <#
  .SYNOPSIS
    Test whether a simulated NSIS path exists
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Path
    The file or directory path
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The file or directory path')]
    [string]$Path
  )

  return (Get-NSISPathExistence -State $State -Path $Path) -eq 'Present'
}

function Set-NSISExecutionError {
  <#
  .SYNOPSIS
    Increment or clear the virtual exec_error field consumed by IfErrors.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Clear
    Clear the accumulated error count instead of incrementing it.
  .PARAMETER Unknown
    Mark the flag unresolved because the operation depends on target state.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [switch]$Clear,
    [switch]$Unknown
  )

  if (-not $State.PSObject.Properties['ExecFlags']) { $State | Add-Member -NotePropertyName ExecFlags -NotePropertyValue @{} }
  if (-not $State.PSObject.Properties['UnknownExecFlags']) { $State | Add-Member -NotePropertyName UnknownExecFlags -NotePropertyValue ([System.Collections.Generic.HashSet[int]]::new()) }
  if ($Unknown) {
    $null = $State.UnknownExecFlags.Add($Script:NSIS_EXEC_FLAG_ERROR)
    return
  }
  $null = $State.UnknownExecFlags.Remove($Script:NSIS_EXEC_FLAG_ERROR)
  if ($Clear) {
    $State | Add-Member -MemberType ScriptProperty -Name Entries -Value {
      if ($null -ne $this._CustomEntries) { return $this._CustomEntries }
      if ($null -ne $this.CommandTable) { return $this.CommandTable.MaterializeEntries($true) }
      return @()
    } -SecondValue {
      param($Value)
      $this._CustomEntries = $Value
      $this.CommandTable = $null
    }

    $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR] = 0
  } else {
    $Current = if ($State.ExecFlags.ContainsKey($Script:NSIS_EXEC_FLAG_ERROR)) { [int]$State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR] } else { 0 }
    $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR] = $Current + 1
  }
}

function Set-NSISFileSystemExecutionError {
  <#
  .SYNOPSIS
    Record missing target-filesystem evidence and apply the fresh-install failure path.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Path
    Target path whose existence was not supplied by the caller.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [AllowEmptyString()][Parameter(Mandatory)][string]$Path
  )

  if ($State.PSObject.Properties['UnknownFileSystemPredicates']) {
    $null = $State.UnknownFileSystemPredicates.Add($Path)
  }
  # Static manifest analysis uses an empty target as its baseline. Model the
  # operation's ordinary missing-file error while retaining the unresolved path
  # so an existing-install scenario can be replayed with explicit FileSystem.
  Set-NSISExecutionError -State $State
}

function Resolve-NSISRegistryRoot {
  <#
  .SYNOPSIS
    Resolve an NSIS registry root to a deterministic logical hive
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Root
    The compiled NSIS registry root value
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The compiled NSIS registry root value')]
    [uint32]$Root
  )

  switch ($Root) {
    $Script:NSIS_REG_ROOT_HKCR { return 'HKCR' }
    $Script:NSIS_REG_ROOT_HKCU { return 'HKCU' }
    $Script:NSIS_REG_ROOT_HKLM { return 'HKLM' }
    $Script:NSIS_REG_ROOT_HKU { return 'HKU' }
    $Script:NSIS_REG_ROOT_HKCC { return 'HKCC' }
    $Script:NSIS_REG_ROOT_SHCTX {
      if ($State.ShellVarContext) { return $State.ShellVarContext }
      if ($State.Metadata.RequestedExecutionLevel -eq 'requireAdministrator') { return 'HKLM' }
      if ($State.TargetScope -eq 'machine') { return 'HKLM' }
      if ($State.TargetScope -eq 'user') { return 'HKCU' }

      $InstallLocation = [string]$State.Metadata.DefaultInstallLocation
      if ($InstallLocation -match '^(?i:\$PROGRAMFILES(?:32|64)?|%ProgramFiles(?:\(x86\))?%)') { return 'HKLM' }
      if ($InstallLocation -match '^(?i:\$(?:LOCALAPPDATA|APPDATA)|%(?:LocalAppData|AppData)%)') { return 'HKCU' }

      # Preserve SHCTX when neither the caller nor the compiled path establishes
      # a hive. Later scope-specific projection can resolve it without emitting
      # a warning for otherwise ordinary dual-scope installers.
      return 'SHCTX'
    }
    default { return 'HKCU' }
  }
}

function Set-NSISUnknownCondition {
  <#
  .SYNOPSIS
    Mark subsequent simulated effects conditional after an unresolved target-state operation.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Reason
    Source-backed description of the unresolved operation.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][string]$Reason
  )

  $State.HasUnknownControlFlow = $true
  $null = $State.ConditionalReasons.Add($Reason)
  $State.Diagnostics.Add($Reason)
}

$Script:NSISBranchCopyLoaded = $false

function Import-NSISBranchCopy {
  if ($Script:NSISBranchCopyLoaded) { return }
  $SourcePath = Join-Path $PSScriptRoot '../../Source/Managed/NSIS/NsisBranchCopy.cs'
  $null = Import-InstallerManagedSource -Path $SourcePath -TypeName 'Dumplings.InstallerParsers.NSIS.NsisBranchCopy'
  $Script:NSISBranchCopyLoaded = $true
}

function Copy-NSISBranchValue {
  <#
  .SYNOPSIS
    Deep-copy mutable NSIS runtime state while retaining immutable parser data.
  .DESCRIPTION
    Branch execution must not share dictionaries, sets, lists, or record objects.
    Byte arrays and framework services are immutable in the simulator and are
    therefore shared to avoid copying decoded installer blocks for every path.
  .PARAMETER Value
    Value from an NSIS execution state.
  #>
  param ([AllowNull()][object]$Value)

  if (-not $Script:NSISBranchCopyLoaded) { Import-NSISBranchCopy }
  return , ([Dumplings.InstallerParsers.NSIS.NsisBranchCopy]::CopyBranchValue($Value))
}

function Copy-NSISExecutionState {
  <#
  .SYNOPSIS
    Create one isolated execution state for an alternative control-flow path.
  .PARAMETER State
    Source execution state at the unresolved branch.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][pscustomobject]$State)

  if (-not $Script:NSISBranchCopyLoaded) { Import-NSISBranchCopy }
  return [Dumplings.InstallerParsers.NSIS.NsisBranchCopy]::CopyExecutionState($State)
}

function Test-NSISBranchValueEqual {
  <#
  .SYNOPSIS
    Compare two bounded branch-state values structurally.
  .PARAMETER Left
    First value.
  .PARAMETER Right
    Second value.
  #>
  [OutputType([bool])]
  param ([AllowNull()][object]$Left, [AllowNull()][object]$Right)

  if ([object]::ReferenceEquals($Left, $Right)) { return $true }
  if ($null -eq $Left -or $null -eq $Right) { return $false }
  if ($Left -is [byte[]] -and $Right -is [byte[]]) {
    return [Collections.StructuralComparisons]::StructuralEqualityComparer.Equals($Left, $Right)
  }
  if ($Left -is [Collections.IDictionary] -and $Right -is [Collections.IDictionary]) {
    if ($Left.Count -ne $Right.Count) { return $false }
    foreach ($Key in $Left.Keys) {
      if (-not $Right.Contains($Key) -or -not (Test-NSISBranchValueEqual -Left $Left[$Key] -Right $Right[$Key])) { return $false }
    }
    return $true
  }
  if ($Left -is [Collections.IEnumerable] -and $Right -is [Collections.IEnumerable] -and
    $Left -isnot [string] -and $Right -isnot [string]) {
    $LeftItems = [Collections.Generic.List[object]]::new()
    foreach ($Item in $Left) { $LeftItems.Add($Item) }
    $RightItems = [Collections.Generic.List[object]]::new()
    foreach ($Item in $Right) { $RightItems.Add($Item) }
    if ($LeftItems.Count -ne $RightItems.Count) { return $false }
    for ($Index = 0; $Index -lt $LeftItems.Count; $Index++) {
      if (-not (Test-NSISBranchValueEqual -Left $LeftItems[$Index] -Right $RightItems[$Index])) { return $false }
    }
    return $true
  }
  if ($Left -is [pscustomobject] -and $Right -is [pscustomobject]) {
    $LeftProperties = @($Left.PSObject.Properties)
    $RightProperties = @($Right.PSObject.Properties)
    if ($LeftProperties.Count -ne $RightProperties.Count) { return $false }
    foreach ($Property in $LeftProperties) {
      $Other = $Right.PSObject.Properties[$Property.Name]
      if (-not $Other -or -not (Test-NSISBranchValueEqual -Left $Property.Value -Right $Other.Value)) { return $false }
    }
    return $true
  }
  return $Left -ceq $Right
}

function Get-NSISCommonBranchDictionary {
  <#
  .SYNOPSIS
    Retain dictionary entries whose values agree across every terminal path.
  .PARAMETER Dictionary
    One dictionary from each terminal state.
  #>
  [OutputType([hashtable])]
  param ([Parameter(Mandatory)][Collections.IDictionary[]]$Dictionary)

  $Result = @{}
  if ($Dictionary.Count -eq 0) { return $Result }
  foreach ($Key in $Dictionary[0].Keys) {
    $Values = [Collections.Generic.List[object]]::new()
    $Missing = $false
    foreach ($Item in $Dictionary) {
      if (-not $Item.Contains($Key)) { $Missing = $true; break }
      $Values.Add($Item[$Key])
    }
    if ($Missing) { continue }
    if (@($Values | Where-Object { $_ -isnot [Collections.IDictionary] }).Count -eq 0) {
      $Nested = Get-NSISCommonBranchDictionary -Dictionary ([Collections.IDictionary[]]$Values.ToArray())
      if ($Nested.Count -gt 0) { $Result[$Key] = $Nested }
    } elseif (@($Values | Where-Object { -not (Test-NSISBranchValueEqual -Left $Values[0] -Right $_) }).Count -eq 0) {
      $Result[$Key] = Copy-NSISBranchValue -Value $Values[0]
    }
  }
  return $Result
}

function Get-NSISBranchEffectFingerprint {
  <#
  .SYNOPSIS
    Create a stable identity for one effect without path-conditional metadata.
  .PARAMETER Effect
    Registry, INI, shortcut, or executed-payload evidence object.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][pscustomobject]$Effect)

  $Projection = [ordered]@{}
  foreach ($Property in $Effect.PSObject.Properties) {
    if ($Property.Name -in @('Conditional', 'Provenance')) { continue }
    $Projection[$Property.Name] = $Property.Value
  }
  return ConvertTo-Json $Projection -Depth 8 -Compress
}

function Merge-NSISBranchEffects {
  <#
  .SYNOPSIS
    Union path effects and promote an effect only when every path performs it.
  .PARAMETER State
    Terminal execution states.
  .PARAMETER Property
    Effect-list property to merge.
  .PARAMETER InitialConditionalReasons
    Reasons that already made execution conditional before the first new fork.
  #>
  [OutputType([object[]])]
  param (
    [Parameter(Mandatory)][pscustomobject[]]$State,
    [Parameter(Mandatory)][string]$Property,
    [string[]]$InitialConditionalReasons = @()
  )

  $Effects = [ordered]@{}
  for ($PathIndex = 0; $PathIndex -lt $State.Count; $PathIndex++) {
    $SeenOnPath = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Effect in $State[$PathIndex].$Property) {
      $Fingerprint = Get-NSISBranchEffectFingerprint -Effect $Effect
      if (-not $SeenOnPath.Add($Fingerprint)) { continue }
      if (-not $Effects.Contains($Fingerprint)) {
        $Effects[$Fingerprint] = [pscustomobject]@{
          Effect     = Copy-NSISBranchValue -Value $Effect
          Paths      = [Collections.Generic.HashSet[int]]::new()
          Provenance = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        }
      }
      $Record = $Effects[$Fingerprint]
      $null = $Record.Paths.Add($PathIndex)
      foreach ($Reason in @($Effect.Provenance)) { $null = $Record.Provenance.Add([string]$Reason) }
    }
  }

  $Result = [Collections.Generic.List[object]]::new()
  foreach ($Record in $Effects.Values) {
    $IsCommon = $Record.Paths.Count -eq $State.Count
    $Conditional = -not $IsCommon -or $InitialConditionalReasons.Count -gt 0
    $Provenance = if ($IsCommon) { [string[]]$InitialConditionalReasons } else { [string[]]$Record.Provenance }
    if ($Record.Effect.PSObject.Properties['Conditional']) { $Record.Effect.Conditional = $Conditional }
    if ($Record.Effect.PSObject.Properties['Provenance']) { $Record.Effect.Provenance = $Provenance }
    $Result.Add($Record.Effect)
  }
  return $Result.ToArray()
}

function Merge-NSISExecutionStates {
  <#
  .SYNOPSIS
    Reconcile terminal NSIS paths into one conservative execution state.
  .DESCRIPTION
    Values shared by every path remain deterministic. Divergent variables,
    flags, registry state, INI state, and section selections become unresolved.
    Effects are retained with branch provenance so metadata projection can
    distinguish guaranteed writes from path-specific alternatives.
  .PARAMETER Target
    Original execution state to update in place.
  .PARAMETER State
    Terminal branch states.
  .PARAMETER InitialConditionalReasons
    Conditions already unresolved before the first fork.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$Target,
    [Parameter(Mandatory)][ValidateCount(1, 16)][pscustomobject[]]$State,
    [string[]]$InitialConditionalReasons = @()
  )

  $HasDivergence = $false
  $Target.Variables = Get-NSISCommonBranchDictionary -Dictionary ([Collections.IDictionary[]]@($State.Variables))
  $Target.UnknownVariables.Clear()
  foreach ($BranchState in $State) { foreach ($Index in $BranchState.UnknownVariables) { $null = $Target.UnknownVariables.Add($Index) } }
  $VariableKeys = [Collections.Generic.HashSet[int]]::new()
  foreach ($BranchState in $State) { foreach ($Index in $BranchState.Variables.Keys) { $null = $VariableKeys.Add([int]$Index) } }
  foreach ($Index in $VariableKeys) {
    if (-not $Target.Variables.ContainsKey($Index)) { $null = $Target.UnknownVariables.Add($Index); $HasDivergence = $true }
  }

  $Target.Registry = Get-NSISCommonBranchDictionary -Dictionary ([Collections.IDictionary[]]@($State.Registry))
  $Target.IniFiles = Get-NSISCommonBranchDictionary -Dictionary ([Collections.IDictionary[]]@($State.IniFiles))
  $Target.FileSystem = Get-NSISCommonBranchDictionary -Dictionary ([Collections.IDictionary[]]@($State.FileSystem))
  foreach ($Property in 'Registry', 'IniFiles', 'FileSystem') {
    if (-not (Test-NSISBranchValueEqual -Left $State[0].$Property -Right $Target.$Property)) { $HasDivergence = $true }
  }

  $Target.ExecFlags = Get-NSISCommonBranchDictionary -Dictionary ([Collections.IDictionary[]]@($State.ExecFlags))
  $Target.UnknownExecFlags.Clear()
  foreach ($BranchState in $State) { foreach ($Flag in $BranchState.UnknownExecFlags) { $null = $Target.UnknownExecFlags.Add($Flag) } }
  $FlagKeys = [Collections.Generic.HashSet[int]]::new()
  foreach ($BranchState in $State) { foreach ($Flag in $BranchState.ExecFlags.Keys) { $null = $FlagKeys.Add([int]$Flag) } }
  foreach ($Flag in $FlagKeys) {
    if (-not $Target.ExecFlags.ContainsKey($Flag)) { $null = $Target.UnknownExecFlags.Add($Flag); $HasDivergence = $true }
  }

  foreach ($SetProperty in 'Directories', 'Files') {
    $Target.$SetProperty.Clear()
    foreach ($Value in $State[0].$SetProperty) {
      if (@($State | Where-Object { -not $_.$SetProperty.Contains($Value) }).Count -eq 0) { $null = $Target.$SetProperty.Add($Value) }
    }
  }
  $ConditionalFiles = [ordered]@{}
  foreach ($BranchState in $State) {
    foreach ($Evidence in $BranchState.ConditionalExtractedFiles) { $ConditionalFiles[[string]$Evidence.Path] = $Evidence }
    foreach ($Path in $BranchState.Files) {
      if ($Target.Files.Contains($Path) -or $ConditionalFiles.Contains($Path)) { continue }
      $ConditionalFiles[$Path] = [pscustomobject][ordered]@{
        Path        = [string]$Path
        Conditional = $true
        Provenance  = [string[]]@($BranchState.ConditionalReasons)
      }
    }
  }
  $Target.ConditionalExtractedFiles = [Collections.Generic.List[object]]::new()
  foreach ($Evidence in $ConditionalFiles.Values) { $Target.ConditionalExtractedFiles.Add($Evidence) }

  foreach ($SetProperty in 'UnknownFileSystemPredicates', 'UnknownProcessPredicates', 'UnknownEnvironment', 'UnsupportedOpcodes', 'BranchPredicates') {
    $Target.$SetProperty.Clear()
    foreach ($BranchState in $State) { foreach ($Value in $BranchState.$SetProperty) { $null = $Target.$SetProperty.Add($Value) } }
  }
  foreach ($Path in @($State.FileSystem.Keys | Select-Object -Unique)) {
    if (-not $Target.FileSystem.ContainsKey($Path)) { $null = $Target.UnknownFileSystemPredicates.Add([string]$Path) }
  }
  $Target.ExploredBranchCount = $Target.BranchPredicates.Count
  $Target.TruncatedBranchCount = [int](($State.TruncatedBranchCount | Measure-Object -Maximum).Maximum)

  $Target.RegistryWrites = [Collections.Generic.List[object]]::new()
  foreach ($Effect in @(Merge-NSISBranchEffects -State $State -Property RegistryWrites -InitialConditionalReasons $InitialConditionalReasons)) { $Target.RegistryWrites.Add($Effect) }
  $Target.IniWrites = [Collections.Generic.List[object]]::new()
  foreach ($Effect in @(Merge-NSISBranchEffects -State $State -Property IniWrites -InitialConditionalReasons $InitialConditionalReasons)) { $Target.IniWrites.Add($Effect) }
  $Target.CreatedShortcuts = [Collections.Generic.List[object]]::new()
  foreach ($Effect in @(Merge-NSISBranchEffects -State $State -Property CreatedShortcuts -InitialConditionalReasons $InitialConditionalReasons)) { $Target.CreatedShortcuts.Add($Effect) }
  $Target.ExecutedPayloads = [Collections.Generic.List[object]]::new()
  foreach ($Effect in @(Merge-NSISBranchEffects -State $State -Property ExecutedPayloads -InitialConditionalReasons $InitialConditionalReasons)) { $Target.ExecutedPayloads.Add($Effect) }

  # Stack, open handles, and ambient scalar state are usable after a join only
  # when every terminal path agrees exactly.
  foreach ($Property in 'Stack', 'SystemVariableStack', 'FileHandles', 'FindHandles', 'LastExecFlags', 'InstallTypeNames') {
    $FirstValue = $State[0].$Property
    $Agrees = @($State | Where-Object { -not (Test-NSISBranchValueEqual -Left $FirstValue -Right $_.$Property) }).Count -eq 0
    if ($Agrees) { $Target.$Property = Copy-NSISBranchValue -Value $FirstValue } else { $HasDivergence = $true }
  }
  foreach ($Property in 'NextFileHandle', 'NextTempFile', 'NextFindHandle') { $Target.$Property = [int](($State.$Property | Measure-Object -Maximum).Maximum) }
  foreach ($Property in 'CurrentInstallType', 'StatusUpdateFlag', 'ShellVarContext') {
    $FirstValue = $State[0].$Property
    if (@($State | Where-Object { -not (Test-NSISBranchValueEqual -Left $FirstValue -Right $_.$Property) }).Count -eq 0) {
      $Target.$Property = Copy-NSISBranchValue -Value $FirstValue
    } else {
      $Target.$Property = $null
      $HasDivergence = $true
    }
  }
  foreach ($Property in 'SawMachineToUserContextTransition', 'SawUserToMachineContextTransition') {
    $AllTrue = $true
    foreach ($BranchState in $State) {
      if (-not ($BranchState.PSObject.Properties[$Property] -and [bool]$BranchState.$Property)) { $AllTrue = $false; break }
    }
    $Target.$Property = $AllTrue
  }
  foreach ($Property in 'SawShellVarContextMachine', 'SawShellVarContextUser', 'SawUacElevateCall') {
    $AnyTrue = $false
    foreach ($BranchState in $State) {
      if ($BranchState.PSObject.Properties[$Property] -and [bool]$BranchState.$Property) { $AnyTrue = $true; break }
    }
    $Target.$Property = $AnyTrue
  }
  if ($Target.PSObject.Properties['ExecutedShellVarContextIndices'] -and $Target.ExecutedShellVarContextIndices -is [System.Collections.Generic.HashSet[int]]) {
    $Target.ExecutedShellVarContextIndices.Clear()
    foreach ($BranchState in $State) {
      if ($BranchState.PSObject.Properties['ExecutedShellVarContextIndices'] -and $null -ne $BranchState.ExecutedShellVarContextIndices) {
        foreach ($Idx in $BranchState.ExecutedShellVarContextIndices) { $null = $Target.ExecutedShellVarContextIndices.Add([int]$Idx) }
      }
    }
  }

  for ($Index = 0; $Index -lt $Target.Sections.Count; $Index++) {
    $Flags = @($State | ForEach-Object { $_.Sections[$Index].Flags } | Select-Object -Unique)
    if ($Flags.Count -gt 1) {
      $MergedFlags = 0
      foreach ($Flag in $Flags) { $MergedFlags = $MergedFlags -bor [int]$Flag }
      $Target.Sections[$Index].Flags = $MergedFlags
      $HasDivergence = $true
    } else {
      $Target.Sections[$Index].Flags = $Flags[0]
    }
  }

  $Target.Diagnostics.Clear()
  foreach ($BranchState in $State) { foreach ($Warning in $BranchState.Diagnostics) { if (-not $Target.Diagnostics.Contains($Warning)) { $Target.Diagnostics.Add($Warning) } } }
  $Target.InformationalDiagnosticMessages.Clear()
  foreach ($BranchState in $State) { foreach ($Message in $BranchState.InformationalDiagnosticMessages) { if (-not $Target.InformationalDiagnosticMessages.Contains($Message)) { $Target.InformationalDiagnosticMessages.Add($Message) } } }
  $Target.ConditionalReasons.Clear()
  foreach ($Reason in $InitialConditionalReasons) { $null = $Target.ConditionalReasons.Add($Reason) }
  $Target.HasUnknownControlFlow = $Target.ConditionalReasons.Count -gt 0

  # Preserve model fields that agree across all paths and leave divergent
  # package evidence unresolved for the final structured projection.
  foreach ($Key in @($Target.Metadata.Keys)) {
    if ($Key -in @('UnresolvedFields', 'Diagnostics', 'RegistryWrites', 'IniWrites', 'CreatedShortcuts', 'ExecutedPayloads')) { continue }
    $Values = [Collections.Generic.List[object]]::new()
    foreach ($BranchState in $State) { $Values.Add($BranchState.Metadata[$Key]) }
    if (@($Values | Where-Object { -not (Test-NSISBranchValueEqual -Left $Values[0] -Right $_) }).Count -eq 0) {
      $Target.Metadata[$Key] = Copy-NSISBranchValue -Value $Values[0]
    } elseif ($Values[0] -is [bool]) {
      $Target.Metadata[$Key] = $false
      $HasDivergence = $true
    } elseif ($Values[0] -is [Collections.IDictionary]) {
      $Target.Metadata[$Key] = Get-NSISCommonBranchDictionary -Dictionary ([Collections.IDictionary[]]$Values)
      $HasDivergence = $true
    } elseif ($Values[0] -is [Array]) {
      $Target.Metadata[$Key] = @()
      $HasDivergence = $true
    } else {
      $Target.Metadata[$Key] = $null
      $HasDivergence = $true
    }
  }
  $UnresolvedFields = @($State.Metadata.UnresolvedFields | Where-Object { $_ } | Select-Object -Unique)
  if ($HasDivergence) { $UnresolvedFields += 'ControlFlowBranches' }
  $Target.Metadata.UnresolvedFields = [string[]]@($UnresolvedFields | Select-Object -Unique)
}

function Set-NSISRegistryValue {
  <#
  .SYNOPSIS
    Store a registry value in the simulated NSIS registry and update uninstall metadata
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Root
    The registry root
  .PARAMETER Key
    The registry key path
  .PARAMETER Name
    The registry value name
  .PARAMETER Value
    The registry value data
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The registry root')]
    [string]$Root,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The registry key path; an empty path addresses the selected root key')]
    [string]$Key,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The registry value name')]
    [string]$Name,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The registry value data')]
    [string]$Value
  )

  # The simulated registry exists only to make later ReadReg/branch operations
  # deterministic; it never reads from or writes to the host registry.
  if (-not $State.Registry.ContainsKey($Root)) { $State.Registry[$Root] = @{} }
  if (-not $State.Registry[$Root].ContainsKey($Key)) { $State.Registry[$Root][$Key] = @{} }
  $State.Registry[$Root][$Key][$Name] = $Value

  # Only explicit writes beneath the Windows uninstall path become ARP evidence.
  # SystemComponent=1 hides the otherwise-created entry from WinGet matching.
  if ($Key -match $Script:NSIS_UNINSTALL_KEY_PATTERN) {
    $State.Metadata.ProductCode = Split-Path -Path $Key -Leaf
    $State.Metadata.Scope = if ($Root -eq 'HKLM') { 'machine' } elseif ($Root -eq 'HKCU') { 'user' } else { $State.Metadata.Scope }
    $State.Metadata.RegistryValues[$Name] = $Value
    $State.Metadata.WritesAppsAndFeaturesEntry = $true

    switch ($Name) {
      'DisplayName' { $State.Metadata.DisplayName = $Value }
      'DisplayVersion' { $State.Metadata.DisplayVersion = $Value }
      'Publisher' { $State.Metadata.Publisher = $Value }
      'InstallLocation' { $State.Metadata.DefaultInstallLocation = $Value.Trim('"') }
      'UninstallString' { $State.Metadata.UninstallString = $Value }
      'QuietUninstallString' { $State.Metadata.QuietUninstallString = $Value }
      'DisplayIcon' { $State.Metadata.DisplayIcon = $Value }
      'SystemComponent' {
        $State.Metadata.SystemComponent = $Value
        if ($Value -eq '1' -or $Value -eq '0x00000001') { $State.Metadata.WritesAppsAndFeaturesEntry = $false }
      }
      default { }
    }
  }
}

function Get-NSISRegistryWriteFromEntry {
  <#
  .SYNOPSIS
    Convert a normalized EW_WRITEREG command into explicit registry-write evidence
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Entry
    The normalized NSIS command entry
  .PARAMETER EntryIndex
    Optional command index used to resolve nearby StrCpy assignments during a direct scan
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The normalized NSIS command entry')]
    [pscustomobject]$Entry,

    [Parameter(HelpMessage = 'The command index used for direct lexical data-flow')]
    [int]$EntryIndex = -1
  )

  if ($Entry.Opcode -ne $Script:NSIS_OPCODE_WRITE_REG) { return $null }

  # Decode EW_WRITEREG type fields from the detected layout. NSISBI uses
  # expanded records with different operand positions.
  $IsNsisBi = $State.VersionInfo.PSObject.Properties.Name -contains 'IsNsisBi' -and $State.VersionInfo.IsNsisBi
  $TypeIndex = if ($IsNsisBi) { 6 } else { 5 }
  $RegistryTypeIndex = if ($IsNsisBi) { 7 } else { 6 }
  $Type = [uint32]$Entry.Raw[$TypeIndex]
  $RegistryType = [uint32]$Entry.Raw[$RegistryTypeIndex]
  $RegistryKind = switch ($Type) {
    $Script:NSIS_REG_TYPE_DWORD { 'REG_DWORD'; break }
    $Script:NSIS_REG_TYPE_EXPAND_STRING { 'REG_EXPAND_SZ'; break }
    $Script:NSIS_REG_TYPE_STRING {
      if ($RegistryType -eq $Script:NSIS_REG_TYPE_EXPAND_STRING) { 'REG_EXPAND_SZ' } else { 'REG_SZ' }
      break
    }
    default {
      switch ($RegistryType) {
        $Script:NSIS_REG_TYPE_DWORD { 'REG_DWORD'; break }
        $Script:NSIS_REG_TYPE_EXPAND_STRING { 'REG_EXPAND_SZ'; break }
        default { 'REG_SZ' }
      }
    }
  }

  # String operands pass through the NSIS string decoder so variable and language
  # references resolve using the same state as simulated execution.
  $Root = Resolve-NSISRegistryRoot -State $State -Root $Entry.Raw[1]
  $Key = if ($EntryIndex -ge 0) {
    Resolve-NSISDirectString -State $State -RelativeOffset $Entry.Values[2] -EntryIndex $EntryIndex
  } else {
    Get-NSISString -State $State -RelativeOffset $Entry.Values[2]
  }
  $Name = if ($EntryIndex -ge 0) {
    Resolve-NSISDirectString -State $State -RelativeOffset $Entry.Values[3] -EntryIndex $EntryIndex
  } else {
    Get-NSISString -State $State -RelativeOffset $Entry.Values[3]
  }
  $Value = if ($RegistryKind -eq 'REG_DWORD') {
    [string](Get-NSISInt -State $State -RelativeOffset $Entry.Values[4])
  } elseif ($EntryIndex -ge 0) {
    Resolve-NSISDirectString -State $State -RelativeOffset $Entry.Values[4] -EntryIndex $EntryIndex
  } else {
    Get-NSISString -State $State -RelativeOffset $Entry.Values[4]
  }

  return [pscustomobject]@{
    Root           = $Root
    Key            = $Key
    Name           = $Name
    Value          = $Value
    Type           = $RegistryKind
    RawType        = $Type
    RegistryType   = $RegistryType
    IsUninstallKey = $Key -match $Script:NSIS_UNINSTALL_KEY_PATTERN
    Opcode         = $Entry.Opcode
    RawOpcode      = $Entry.RawOpcode
    Conditional    = [bool]$State.HasUnknownControlFlow
    Provenance     = [string[]]@($State.ConditionalReasons)
  }
}

function Add-NSISRegistryWrite {
  <#
  .SYNOPSIS
    Store source-accurate EW_WRITEREG evidence and apply it to simulated registry state
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Entry
    The normalized NSIS command entry
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The normalized NSIS command entry')]
    [pscustomobject]$Entry
  )

  $Write = Get-NSISRegistryWriteFromEntry -State $State -Entry $Entry
  if (-not $Write) { return }

  $State.RegistryWrites.Add($Write)
  if ($Write.Conditional) {
    $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + @('RegistryWrites', 'AppsAndFeaturesEntries') | Select-Object -Unique)
  }
  # A branch state is isolated from all sibling paths. Apply the write inside
  # that state so later ReadReg commands observe correct path-local behavior;
  # Merge-NSISExecutionStates decides whether the effect is common or conditional.
  Set-NSISRegistryValue -State $State -Root $Write.Root -Key $Write.Key -Name $Write.Name -Value $Write.Value
}

function Add-NSISExecutedPayload {
  <#
  .SYNOPSIS
    Record static evidence that NSIS runs a nested payload
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Command
    The executed command or file
  .PARAMETER Parameters
    Optional command-line parameters
  .PARAMETER Kind
    The NSIS execution command kind
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The executed command or file')]
    [string]$Command,

    [AllowEmptyString()]
    [Parameter(HelpMessage = 'Optional command-line parameters')]
    [string]$Parameters = '',

    [Parameter(Mandatory, HelpMessage = 'The NSIS execution command kind')]
    [string]$Kind
  )

  if ([string]::IsNullOrWhiteSpace($Command)) { return }
  $State.ExecutedPayloads.Add([pscustomobject]@{
      Kind        = $Kind
      Command     = $Command
      Parameters  = $Parameters
      Conditional = [bool]$State.HasUnknownControlFlow
      Provenance  = [string[]]@($State.ConditionalReasons)
    })
}

function Get-NSISRegistryValue {
  <#
  .SYNOPSIS
    Read a value from the simulated NSIS registry
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Root
    The registry root
  .PARAMETER Key
    The registry key path
  .PARAMETER Name
    The registry value name
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The registry root')]
    [string]$Root,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The registry key path; an empty path addresses the selected root key')]
    [string]$Key,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The registry value name')]
    [string]$Name
  )

  if ($State.Registry.ContainsKey($Root) -and $State.Registry[$Root].ContainsKey($Key) -and $State.Registry[$Root][$Key].ContainsKey($Name)) {
    return [string]$State.Registry[$Root][$Key][$Name]
  }

  return ''
}

function Remove-NSISRegistryValue {
  <#
  .SYNOPSIS
    Remove a value or key from the simulated NSIS registry
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER Root
    The registry root
  .PARAMETER Key
    The registry key path
  .PARAMETER Name
    The registry value name, or an empty string to remove the whole key
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The registry root')]
    [string]$Root,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The registry key path; an empty path addresses the selected root key')]
    [string]$Key,

    [AllowEmptyString()]
    [Parameter(Mandatory, HelpMessage = 'The registry value name, or an empty string to remove the whole key')]
    [string]$Name
  )

  if (-not ($State.Registry.ContainsKey($Root) -and $State.Registry[$Root].ContainsKey($Key))) { return }

  if ([string]::IsNullOrEmpty($Name)) {
    $null = $State.Registry[$Root].Remove($Key)
  } else {
    $null = $State.Registry[$Root][$Key].Remove($Name)
  }
}

function Get-NSISRegistryEnumerationValue {
  <#
  .SYNOPSIS
    Enumerate a value name or immediate child key from the virtual NSIS registry.
  .DESCRIPTION
    The emulator never reads the host registry. This function exposes only
    values and keys created by earlier simulated registry commands, preserving
    their in-memory enumeration order for deterministic follow-on branches.
  .PARAMETER State
    Mutable NSIS simulation state containing the virtual registry.
  .PARAMETER Root
    Resolved logical registry hive.
  .PARAMETER Key
    Registry key whose values or child keys should be enumerated.
  .PARAMETER Index
    Zero-based enumeration index from the compiled command.
  .PARAMETER EnumerateKeys
    Enumerate immediate child key names instead of value names.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][string]$Root,
    [AllowEmptyString()]
    [Parameter(Mandatory)][string]$Key,
    [Parameter(Mandatory)][int]$Index,
    [Parameter(Mandatory)][bool]$EnumerateKeys
  )

  if ($Index -lt 0 -or -not $State.Registry.ContainsKey($Root)) { return '' }
  if (-not $EnumerateKeys) {
    if (-not $State.Registry[$Root].ContainsKey($Key)) { return '' }
    $Names = [string[]]@($State.Registry[$Root][$Key].Keys)
    return $(if ($Index -lt $Names.Count) { $Names[$Index] } else { '' })
  }

  $Prefix = $Key.TrimEnd('\') + '\'
  $Seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  $Names = [System.Collections.Generic.List[string]]::new()
  foreach ($CandidateKey in @($State.Registry[$Root].Keys)) {
    if (-not ([string]$CandidateKey).StartsWith($Prefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
    $Remainder = ([string]$CandidateKey).Substring($Prefix.Length)
    $Separator = $Remainder.IndexOf('\')
    $Name = if ($Separator -ge 0) { $Remainder.Substring(0, $Separator) } else { $Remainder }
    if (-not [string]::IsNullOrEmpty($Name) -and $Seen.Add($Name)) { $Names.Add($Name) }
  }
  return $(if ($Index -lt $Names.Count) { $Names[$Index] } else { '' })
}

function Add-NSISIniWrite {
  <#
  .SYNOPSIS
    Apply one source-accurate EW_WRITEINI command to the virtual INI store.
  .DESCRIPTION
    Offsets zero through four encode section, key, value, file, and the
    write-value flag. Null section/key/value combinations represent FlushINI,
    DeleteINISection, and DeleteINIStr exactly as the NSIS runtime does.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Entry
    Canonical EW_WRITEINI command record.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$Entry
  )

  $Section = if ($Entry.Raw[1] -ne 0) { Get-NSISString -State $State -RelativeOffset $Entry.Values[1] } else { $null }
  $Key = if ($Entry.Raw[2] -ne 0) { Get-NSISString -State $State -RelativeOffset $Entry.Values[2] } else { $null }
  $Value = if ($Entry.Raw[5] -ne 0) { Get-NSISString -State $State -RelativeOffset $Entry.Values[3] } else { $null }
  $File = Get-NSISString -State $State -RelativeOffset $Entry.Values[4]
  $Action = if ($null -eq $Section) { 'Flush' } elseif ($null -eq $Key) { 'DeleteSection' } elseif ($null -eq $Value) { 'DeleteValue' } else { 'Write' }
  $Write = [pscustomobject][ordered]@{
    Action      = $Action
    File        = $File
    Section     = $Section
    Key         = $Key
    Value       = $Value
    Conditional = [bool]$State.HasUnknownControlFlow
    Provenance  = [string[]]@($State.ConditionalReasons)
    Opcode      = $Entry.Opcode
    RawOpcode   = $Entry.RawOpcode
  }
  $State.IniWrites.Add($Write)
  if ($Write.Conditional) {
    $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + 'IniWrites' | Select-Object -Unique)
  }
  # Keep the path-local INI store accurate for a later ReadINIStr. The final
  # merge retains only values shared by every terminal path.
  if ($Action -eq 'Flush') { return }

  if (-not $State.IniFiles.ContainsKey($File)) { $State.IniFiles[$File] = @{} }
  if ($Action -eq 'DeleteSection') {
    $null = $State.IniFiles[$File].Remove($Section)
    return
  }
  if (-not $State.IniFiles[$File].ContainsKey($Section)) { $State.IniFiles[$File][$Section] = @{} }
  if ($Action -eq 'DeleteValue') {
    $null = $State.IniFiles[$File][$Section].Remove($Key)
  } else {
    $State.IniFiles[$File][$Section][$Key] = $Value
  }
}

function Get-NSISIniValue {
  <#
  .SYNOPSIS
    Read one value previously written to the virtual NSIS INI store.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER File
    Resolved INI file path.
  .PARAMETER Section
    INI section name.
  .PARAMETER Key
    INI key name.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [AllowEmptyString()][Parameter(Mandatory)][string]$File,
    [AllowEmptyString()][Parameter(Mandatory)][string]$Section,
    [AllowEmptyString()][Parameter(Mandatory)][string]$Key
  )

  if ($State.IniFiles.ContainsKey($File) -and $State.IniFiles[$File].ContainsKey($Section) -and $State.IniFiles[$File][$Section].ContainsKey($Key)) {
    return [string]$State.IniFiles[$File][$Section][$Key]
  }
  return ''
}

function Add-NSISShortcutEvidence {
  <#
  .SYNOPSIS
    Decode one EW_CREATESHORTCUT record into static shortcut evidence.
  .PARAMETER State
    Mutable NSIS simulation state.
  .PARAMETER Entry
    Canonical shortcut command containing six source-defined operands.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)][pscustomobject]$State,
    [Parameter(Mandatory)][pscustomobject]$Entry
  )

  # NSIS packs icon index, show command, no-working-directory, and hotkey into
  # offsets[4]. Keep that packed source evidence alongside decoded fields.
  $Flags = [uint32]$Entry.Raw[5]
  $State.CreatedShortcuts.Add([pscustomobject][ordered]@{
      Path               = Get-NSISString -State $State -RelativeOffset $Entry.Values[1]
      Target             = Get-NSISString -State $State -RelativeOffset $Entry.Values[2]
      Arguments          = Get-NSISString -State $State -RelativeOffset $Entry.Values[3]
      IconPath           = Get-NSISString -State $State -RelativeOffset $Entry.Values[4]
      IconIndex          = [int]($Flags -band 0x00000FFF)
      ShowCommand        = [int](($Flags -band 0x00007000) -shr 12)
      HotKey             = [int](($Flags -band 0xFFFF0000) -shr 16)
      NoWorkingDirectory = [bool](($Flags -band 0x00008000) -ne 0)
      WorkingDirectory   = $(if (($Flags -band 0x00008000) -eq 0) { Get-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_OUTDIR } else { $null })
      Comment            = Get-NSISString -State $State -RelativeOffset $Entry.Values[6]
      Conditional        = [bool]$State.HasUnknownControlFlow
      Provenance         = [string[]]@($State.ConditionalReasons)
      PackedFlags        = $Flags
      Opcode             = $Entry.Opcode
      RawOpcode          = $Entry.RawOpcode
    })
}

function Get-NSISSections {
  <#
  .SYNOPSIS
    Parse the NSIS section table so install sections can be simulated in order
  .PARAMETER HeaderBytes
    The decompressed NSIS header bytes
  .PARAMETER BlockHeaders
    The parsed NSIS block headers
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The decompressed NSIS header bytes')]
    [byte[]]$HeaderBytes,

    [Parameter(Mandatory, HelpMessage = 'The parsed NSIS block headers')]
    [pscustomobject[]]$BlockHeaders
  )

  $SectionBlock = Get-NSISBlockBytes -HeaderBytes $HeaderBytes -BlockHeaders $BlockHeaders -Index 1
  $SectionCount = [int]$BlockHeaders[1].Count
  if ($SectionCount -eq 0 -or $SectionBlock.Length -eq 0) { return @() }

  $SectionSize = [int]($SectionBlock.Length / $SectionCount)
  $Sections = [System.Collections.Generic.List[object]]::new()

  for ($SectionIndex = 0; $SectionIndex -lt $SectionCount; $SectionIndex++) {
    $Offset = $SectionIndex * $SectionSize
    $Sections.Add([pscustomobject]@{
        Index        = $SectionIndex
        NameOffset   = [System.BitConverter]::ToInt32($SectionBlock, $Offset + $Script:NSIS_SECTION_OFFSET_NAME)
        InstallTypes = [System.BitConverter]::ToInt32($SectionBlock, $Offset + $Script:NSIS_SECTION_OFFSET_INSTALL_TYPES)
        Flags        = [System.BitConverter]::ToInt32($SectionBlock, $Offset + $Script:NSIS_SECTION_OFFSET_FLAGS)
        CodeOffset   = [System.BitConverter]::ToInt32($SectionBlock, $Offset + $Script:NSIS_SECTION_OFFSET_CODE)
        CodeSize     = [System.BitConverter]::ToInt32($SectionBlock, $Offset + $Script:NSIS_SECTION_OFFSET_CODE_SIZE)
        SizeKb       = [System.BitConverter]::ToInt32($SectionBlock, $Offset + $Script:NSIS_SECTION_OFFSET_SIZE_KB)
      })
  }

  return $Sections.ToArray()
}

function Get-NSISPageTable {
  <#
  .SYNOPSIS
    Read compiled NSIS page callback records from BlockHeaders[0].
  .PARAMETER HeaderBytes
    Decompressed logical NSIS header.
  .PARAMETER BlockHeaders
    Validated logical block descriptors.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][byte[]]$HeaderBytes,
    [Parameter(Mandatory)][pscustomobject[]]$BlockHeaders
  )

  if ($BlockHeaders.Count -eq 0 -or $BlockHeaders[0].Count -le 0) { return [pscustomobject[]]@() }
  $PageBlock = Get-NSISBlockBytes -HeaderBytes $HeaderBytes -BlockHeaders $BlockHeaders -Index 0
  $RecordSize = [int]($PageBlock.Length / $BlockHeaders[0].Count)
  if ($RecordSize -lt 20 -or $PageBlock.Length % $BlockHeaders[0].Count -ne 0) { return [pscustomobject[]]@() }
  $Pages = [System.Collections.Generic.List[pscustomobject]]::new()
  for ($Index = 0; $Index -lt $BlockHeaders[0].Count; $Index++) {
    $Offset = $Index * $RecordSize
    $Pages.Add([pscustomobject]@{
        Index     = $Index
        DlgId     = [BitConverter]::ToInt32($PageBlock, $Offset)
        WndProcId = [BitConverter]::ToInt32($PageBlock, $Offset + 4)
        PreFunc   = [BitConverter]::ToInt32($PageBlock, $Offset + 8)
        ShowFunc  = [BitConverter]::ToInt32($PageBlock, $Offset + 12)
        LeaveFunc = [BitConverter]::ToInt32($PageBlock, $Offset + 16)
      })
  }
  return $Pages.ToArray()
}

function Test-NSISHasComponentPage {
  <#
  .SYNOPSIS
    Determine whether the compiled NSIS stub contains a components page.
  .DESCRIPTION
    The runtime guards section-selection checks with NSIS_CONFIG_COMPONENTPAGE.
    A serialized page starts with dlg_id, and the stock components dialog uses
    resource ID 104 even when a custom UI replaces the dialog resource.
  .PARAMETER HeaderBytes
    Decompressed logical NSIS header.
  .PARAMETER BlockHeaders
    Validated logical block descriptors.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][byte[]]$HeaderBytes,
    [Parameter(Mandatory)][pscustomobject[]]$BlockHeaders
  )

  if ($BlockHeaders.Count -eq 0 -or $BlockHeaders[0].Count -le 0) { return $false }
  $PageBlock = Get-NSISBlockBytes -HeaderBytes $HeaderBytes -BlockHeaders $BlockHeaders -Index 0
  $RecordSize = [int]($PageBlock.Length / $BlockHeaders[0].Count)
  if ($RecordSize -lt 8 -or $PageBlock.Length % $BlockHeaders[0].Count -ne 0) { return $false }
  for ($Index = 0; $Index -lt $BlockHeaders[0].Count; $Index++) {
    if ([BitConverter]::ToInt32($PageBlock, $Index * $RecordSize) -eq 104) { return $true }
  }
  return $false
}

function Initialize-NSISState {
  <#
  .SYNOPSIS
    Build the mutable execution state used for deterministic NSIS metadata parsing
  .PARAMETER HeaderData
    The decompressed NSIS header data. Used when FormatContext is not supplied.
  .PARAMETER FormatContext
    A catalog-selected context shared by the facade, simulator, and extractor.
  .PARAMETER Architecture
    The target Windows architecture used to resolve source-backed runtime architecture checks
  .PARAMETER Scope
    The target installation scope used to resolve compiled MultiUser scope setters
  .PARAMETER FileSystem
    Explicit virtual target filesystem facts keyed by Windows path.
  .PARAMETER FileSystemComplete
    Treat paths absent from FileSystem as absent rather than unknown.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, ParameterSetName = 'HeaderData', HelpMessage = 'The decompressed NSIS header data')]
    [pscustomobject]$HeaderData,

    [Parameter(Mandatory, ParameterSetName = 'FormatContext', HelpMessage = 'The catalog-selected NSIS format context')]
    [pscustomobject]$FormatContext,

    [Parameter(HelpMessage = 'The target Windows architecture used to resolve runtime architecture checks')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture,

    [Parameter(HelpMessage = 'The target installation scope used to resolve runtime scope checks')]
    [ValidateSet('user', 'machine')]
    [string]$Scope,

    [ValidateRange(1, 65535)][int]$AnsiCodePage,

    [hashtable]$FileSystem = @{},

    [switch]$FileSystemComplete
  )

  # Format parsing owns profile selection and opcode normalization. Simulation
  # receives one immutable context instead of repeating block and entry reads.
  if ($PSCmdlet.ParameterSetName -eq 'HeaderData') { $FormatContext = Get-NSISFormatContext -HeaderData $HeaderData }
  $HeaderData = $FormatContext.HeaderData
  $FormatInfo = ConvertTo-NSISFormatInfo -Context $FormatContext
  if (-not $FormatInfo.IsSupported) {
    throw "The NSIS command layout '$($FormatInfo.CatalogProfileId)' is structurally unsupported: $($FormatInfo.Diagnostics.Message -join ' ')"
  }
  $HeaderBytes = $FormatContext.HeaderBytes
  $BlockHeaders = $FormatContext.BlockHeaders
  $Layout = $FormatContext.HeaderLayout
  $StringsBlock = $FormatContext.StringsBlock
  $LanguageTables = @(Get-NSISLanguageTable -HeaderBytes $HeaderBytes -BlockHeaders $BlockHeaders -Layout $Layout)
  $LanguageTable = @($LanguageTables.Where({ $_.LanguageId -eq $Script:NSIS_DEFAULT_LANGUAGE }, 'First'))[0]
  if (-not $LanguageTable) { $LanguageTable = $LanguageTables | Select-Object -First 1 }
  $CommandTable = if ($FormatContext.PSObject.Properties['CommandTable'] -and $null -ne $FormatContext.CommandTable) {
    $FormatContext.CommandTable
  } else {
    $null
  }
  $CustomEntries = if ($null -eq $CommandTable -and $FormatContext.PSObject.Properties['Entries']) { $FormatContext.Entries } else { $null }
  $VersionInfo = $FormatContext.VersionInfo
  # Account-sensitive NSIS plug-ins observe the installer's process token. Read
  # the PE manifest once so requireAdministrator installers can take the same
  # deterministic elevated branch without consulting the parser host's token.
  $RequestedExecutionLevel = try { Get-PERequestedExecutionLevel -Path $HeaderData.Path } catch { $null }
  $VersionInfo | Add-Member -NotePropertyName FirstHeaderFlags -NotePropertyValue $HeaderData.FirstHeaderFlags -Force
  $VersionInfo | Add-Member -NotePropertyName HasLongDataBlockOffsets -NotePropertyValue $HeaderData.HasLongDataBlockOffsets -Force
  $VersionInfo | Add-Member -NotePropertyName HasLargeFileSource -NotePropertyValue $HeaderData.HasLargeFileSource -Force
  $VersionInfo | Add-Member -NotePropertyName SupportsExternalFiles -NotePropertyValue $HeaderData.SupportsExternalFiles -Force
  $VersionInfo | Add-Member -NotePropertyName HasExternalFile -NotePropertyValue $HeaderData.HasExternalFile -Force
  $VersionInfo | Add-Member -NotePropertyName IsStubInstaller -NotePropertyValue $HeaderData.IsStubInstaller -Force
  $VersionInfo | Add-Member -NotePropertyName ExternalFileCount -NotePropertyValue $HeaderData.ExternalFileCount -Force
  $VersionInfo | Add-Member -NotePropertyName ExternalSegmentSize -NotePropertyValue $HeaderData.ExternalSegmentSize -Force
  $VersionInfo | Add-Member -NotePropertyName ArchiveCrcStatus -NotePropertyValue $HeaderData.ArchiveCrcInfo.Status -Force
  $VersionInfo | Add-Member -NotePropertyName ArchiveCrcVerified -NotePropertyValue $HeaderData.ArchiveCrcInfo.IsVerified -Force
  $HasComponentPage = Test-NSISHasComponentPage -HeaderBytes $HeaderBytes -BlockHeaders $BlockHeaders
  $VersionInfo | Add-Member -NotePropertyName HasComponentPage -NotePropertyValue $HasComponentPage -Force
  $State = [pscustomobject]@{
    Path                            = $HeaderData.Path
    CommandTable                    = $CommandTable
    _CustomEntries                  = $CustomEntries
    Sections                        = @(Get-NSISSections -HeaderBytes $HeaderBytes -BlockHeaders $BlockHeaders)
    Pages                           = @(Get-NSISPageTable -HeaderBytes $HeaderBytes -BlockHeaders $BlockHeaders)
    HasComponentPage                = $HasComponentPage
    StringsBlock                    = $StringsBlock
    LanguageTable                   = $LanguageTable
    LanguageTables                  = $LanguageTables
    VersionInfo                     = $VersionInfo
    AnsiEncoding                    = Get-NSISAnsiEncoding -LanguageId $(if ($LanguageTable) { $LanguageTable.LanguageId } else { $Script:NSIS_DEFAULT_LANGUAGE }) -CodePage $AnsiCodePage
    Variables                       = @{}
    Registry                        = @{}
    RegistryWrites                  = [System.Collections.Generic.List[object]]::new()
    IniFiles                        = @{}
    IniWrites                       = [System.Collections.Generic.List[object]]::new()
    CreatedShortcuts                = [System.Collections.Generic.List[object]]::new()
    ExecutedPayloads                = [System.Collections.Generic.List[object]]::new()
    ConditionalExtractedFiles       = [System.Collections.Generic.List[object]]::new()
    Diagnostics                     = [System.Collections.Generic.List[object]]::new()
    InformationalDiagnosticMessages = [System.Collections.Generic.List[string]]::new()
    Stack                           = [System.Collections.Generic.List[string]]::new()
    SystemVariableStack             = [System.Collections.Generic.List[object]]::new()
    Directories                     = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    Files                           = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    FileSystem                      = @{}
    FileSystemComplete              = [bool]$FileSystemComplete
    UnknownFileSystemPredicates     = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    UnknownProcessPredicates        = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    FileHandles                     = @{}
    NextFileHandle                  = 1
    NextTempFile                    = 1
    FindHandles                     = @{}
    NextFindHandle                  = 1
    ExecFlags                       = @{}
    LastExecFlags                   = @{}
    UnknownExecFlags                = [System.Collections.Generic.HashSet[int]]::new()
    UnknownVariables                = [System.Collections.Generic.HashSet[int]]::new()
    CurrentInstallType              = 0
    InstallTypeNames                = @{}
    StatusUpdateFlag                = 0
    ShellVarContext                   = $null
    SawMachineToUserContextTransition = $false
    SawUserToMachineContextTransition = $false
    SawShellVarContextMachine         = $false
    SawShellVarContextUser            = $false
    SawUacElevateCall                 = $false
    ExecutedShellVarContextIndices    = [System.Collections.Generic.HashSet[int]]::new()
    ScopeOverrideInfo                 = $null
    HasUnknownControlFlow             = $false
    ConditionalReasons              = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    UnsupportedOpcodes              = [System.Collections.Generic.HashSet[int]]::new()
    UnknownEnvironment              = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    BranchPredicates                = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    ExploredBranchCount             = 0
    TruncatedBranchCount            = 0
    TargetArchitecture              = $Architecture
    TargetScope                     = $Scope
    RegistryPluginScopeVariables    = [int[]]@()
    Environment                     = @{}
    CommandLine                     = ''
    Metadata                        = [ordered]@{
      Path                               = $HeaderData.Path
      InstallerType                      = 'nullsoft'
      TargetArchitecture                 = $Architecture
      HasArchitectureRuntimeCheck        = $false
      TargetScope                        = $Scope
      HasScopeRuntimeCheck               = $false
      SupportedScopes                    = [string[]]@()
      UserScopeSwitch                    = $null
      MachineScopeSwitch                 = $null
      RequestedExecutionLevel            = $RequestedExecutionLevel
      IsTauri                            = $false
      TauriInstallerMode                 = $null
      TauriEvidence                      = [string[]]@()
      IsPortable                         = $false
      PortableEvidence                   = [string[]]@()
      ProductCode                        = $null
      UpgradeCode                        = $null
      DisplayName                        = $null
      DisplayVersion                     = $null
      Publisher                          = $null
      Scope                              = $null
      DefaultInstallLocation             = $null
      WritesAppsAndFeaturesEntry         = $false
      AppsAndFeaturesProductCode         = $null
      AppsAndFeaturesInstallerType       = $null
      Diagnostics                        = @(Merge-InstallerDiagnostics -Diagnostic @(@(ConvertTo-InstallerDiagnostic -InputObject @([object[]]@()) -Source 'NSISSimulation' -Kind Incomplete -Areas Metadata), @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]@()) -Source 'NSISSimulation' -Kind Information -Areas Metadata)))
      UnresolvedFields                   = [string[]]@()
      Family                             = 'NSIS/Nullsoft'
      UninstallString                    = $null
      QuietUninstallString               = $null
      DisplayIcon                        = $null
      SystemComponent                    = $null
      RegistryValues                     = @{}
      RegistryWrites                     = @()
      IniWrites                          = @()
      CreatedShortcuts                   = @()
      AppsAndFeaturesEntries             = @()
      AppsAndFeaturesEntryEvidence       = @()
      HasLocalizedAppsAndFeaturesEntries = $false

      ExtractedFiles                     = @()
      ConditionalExtractedFiles          = @()
      ExecutedPayloads                   = @()
      ParserVersionInfo                  = $null
      EditionId                          = $VersionInfo.EditionId
      Edition                            = $VersionInfo.Edition
      CharacterMode                      = $VersionInfo.CharacterMode
    }
  }

  $State | Add-Member -MemberType ScriptProperty -Name Entries -Value {
    if ($null -ne $this._CustomEntries) { return $this._CustomEntries }
    if ($null -ne $this.CommandTable) { return $this.CommandTable.MaterializeEntries($true) }
    return @()
  } -SecondValue {
    param($Value)
    $this._CustomEntries = $Value
    $this.CommandTable = $null
  }

  $State.ExecFlags[$Script:NSIS_EXEC_FLAG_ERROR] = 0
  foreach ($FilePath in $FileSystem.Keys) {
    $Value = $FileSystem[$FilePath]
    $Arguments = @{ State = $State; Path = [string]$FilePath }
    if ($Value -is [bool]) {
      $Arguments.Exists = [bool]$Value
    } elseif ($Value -is [byte[]] -or $Value -is [string]) {
      $Arguments.Content = $Value
    } elseif ($null -ne $Value) {
      foreach ($Property in 'Exists', 'IsDirectory', 'Content', 'FileVersion', 'ProductVersion', 'LastWriteTimeHigh', 'LastWriteTimeLow') {
        if ($Value -is [System.Collections.IDictionary] -and $Value.Contains($Property)) {
          $Arguments[$Property] = $Value[$Property]
        } elseif ($Value.PSObject.Properties[$Property]) {
          $Arguments[$Property] = $Value.$Property
        }
      }
    }
    $null = Set-NSISVirtualFileRecord @Arguments
  }

  foreach ($Diagnostic in @($FormatInfo.Diagnostics)) { $State.Diagnostics.Add($Diagnostic) }

  Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_EXEDIR -Value '$EXEDIR'
  $VariableLayout = Get-NSISVariableLayout -State $State
  if ($null -ne $VariableLayout.ExePath) { Set-NSISVariableValue -State $State -Index $VariableLayout.ExePath -Value '$EXEPATH' }
  if ($null -ne $VariableLayout.ExeFile) { Set-NSISVariableValue -State $State -Index $VariableLayout.ExeFile -Value (Split-Path -Path $HeaderData.Path -Leaf) }
  $LanguageId = if ($LanguageTable) { $LanguageTable.LanguageId } else { $Script:NSIS_DEFAULT_LANGUAGE }
  Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_LANGUAGE -Value ([string]$LanguageId)
  Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_TEMP -Value '$TEMP'

  if ($HeaderData.IsNsisBi) {
    $State.InformationalDiagnosticMessages.Add('The installer uses the NSISBI large-installer format; metadata was parsed from its expanded first-header and command layouts.')
  }
  if ($HeaderData.HasExternalFile) {
    $State.Diagnostics.Add('The NSISBI installer references an external payload file; embedded script metadata is available, but payload evidence may be incomplete without the sidecar file.')
  }

  # InstallDir and its auto-append suffix are stored as header pointers instead of script directives.
  if ($Layout.InstallDirectoryPointer -ne 0) {
    $InstallDirectory = Get-NSISString -State $State -RelativeOffset $Layout.InstallDirectoryPointer
    $AutoAppend = if ($Layout.InstallDirectoryAutoAppend -ne 0) { Get-NSISString -State $State -RelativeOffset $Layout.InstallDirectoryAutoAppend } else { '' }

    if (-not [string]::IsNullOrWhiteSpace($AutoAppend) -and -not $InstallDirectory.EndsWith($AutoAppend, [System.StringComparison]::OrdinalIgnoreCase)) {
      $InstallDirectory = Join-Path $InstallDirectory $AutoAppend
    }

    Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR -Value $InstallDirectory
    Add-NSISDirectory -State $State -Path $InstallDirectory
  }

  return [pscustomobject]@{
    State        = $State
    Layout       = $Layout
    BlockHeaders = $BlockHeaders
  }
}

