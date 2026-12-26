# SPDX-License-Identifier: GPL-3.0-or-later

function Get-InnoHeaderBlockInfo {
  <#
  .SYNOPSIS
    Read and decompress the first Inno Setup metadata block
  .PARAMETER Path
    The path to the installer
  .PARAMETER Offset0
    The offset of the embedded setup data
  .PARAMETER Layout
    The supported Inno header layout
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The offset of the embedded setup data')]
    [long]$Offset0,

    [Parameter(Mandatory, HelpMessage = 'The supported Inno header layout')]
    [pscustomobject]$Layout
  )

  $InstallerPath = (Get-Item -LiteralPath $Path -Force).FullName
  $FileStream = [System.IO.File]::OpenRead($InstallerPath)
  $Reader = [System.IO.BinaryReader]::new($FileStream)

  try {
    $Reader.BaseStream.Seek($Offset0, 'Begin') | Out-Null

    # Offset0 points to the setup signature that precedes the first compressed metadata block.
    $SignatureBytes = $Reader.ReadBytes($Script:INNO_SETUP_ID_SIZE)
    if ($SignatureBytes.Length -ne $Script:INNO_SETUP_ID_SIZE) { throw 'The Inno Setup signature is truncated' }

    $EncryptionHeader = if ($Layout.HasEncryptionHeader) {
      Read-InnoSetupEncryptionHeader -Reader $Reader -Offset ($Offset0 + $Script:INNO_SETUP_ID_SIZE) -FileLength $FileStream.Length
    } else {
      [pscustomobject]@{
        EncryptionUse = 'None'
        KDFIterations = $null
        PasswordTest  = $null
        HeaderOffset  = $null
        NextOffset    = $Offset0 + $Script:INNO_SETUP_ID_SIZE
      }
    }

    if ($EncryptionHeader.EncryptionUse -eq 'Full') {
      throw 'The Inno Setup metadata is fully encrypted and requires the setup password'
    }

    $BlockInfo = Read-InnoMetadataBlock -Reader $Reader -Offset $EncryptionHeader.NextOffset -Layout $Layout
    $BlockInfo | Add-Member -NotePropertyName EncryptionHeader -NotePropertyValue $EncryptionHeader
    return $BlockInfo
  } finally {
    $Reader.Close()
    $FileStream.Close()
  }
}

function Get-InnoHeaderBlock {
  <#
  .SYNOPSIS
    Read and decompress the first Inno Setup metadata block
  .PARAMETER Path
    The path to the installer
  .PARAMETER Offset0
    The offset of the embedded setup data
  .PARAMETER Layout
    The supported Inno header layout
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The offset of the embedded setup data')]
    [long]$Offset0,

    [Parameter(Mandatory, HelpMessage = 'The supported Inno header layout')]
    [pscustomobject]$Layout
  )

  return , ((Get-InnoHeaderBlockInfo -Path $Path -Offset0 $Offset0 -Layout $Layout).Bytes)
}

function Read-InnoWideStrings {
  <#
  .SYNOPSIS
    Decode the fixed-order wide string header values from an Inno Setup header stream
  .PARAMETER Bytes
    The decompressed header stream bytes
  .PARAMETER Count
    The number of wide strings to read
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The decompressed header stream bytes')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The number of wide strings to read')]
    [int]$Count
  )

  $Stream = [System.IO.MemoryStream]::new($Bytes, $false)
  $Reader = [System.IO.BinaryReader]::new($Stream)

  try {
    $Values = [System.Collections.Generic.List[string]]::new()

    for ($i = 0; $i -lt $Count; $i++) {
      $Length = $Reader.ReadInt32()
      if ($Length -lt 0 -or $Length -gt ($Stream.Length - $Stream.Position)) { throw 'The Inno Setup header string length is invalid' }

      if ($Length -eq 0) {
        $Values.Add('')
      } else {
        $Values.Add([System.Text.Encoding]::Unicode.GetString($Reader.ReadBytes($Length)))
      }
    }

    return $Values.ToArray()
  } finally {
    $Reader.Close()
    $Stream.Close()
  }
}

function Read-InnoAnsiStrings {
  <#
  .SYNOPSIS
    Decode the fixed-order ANSI string header values from an Inno Setup header stream
  .PARAMETER Bytes
    The decompressed header stream bytes
  .PARAMETER Count
    The number of ANSI strings to read
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The decompressed header stream bytes')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The number of ANSI strings to read')]
    [int]$Count
  )

  $Stream = [System.IO.MemoryStream]::new($Bytes, $false)
  $Reader = [System.IO.BinaryReader]::new($Stream)

  try {
    $Values = [System.Collections.Generic.List[string]]::new()
    $Encoding = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage)

    for ($i = 0; $i -lt $Count; $i++) {
      $Length = $Reader.ReadInt32()
      if ($Length -lt 0 -or $Length -gt ($Stream.Length - $Stream.Position)) { throw 'The Inno Setup header string length is invalid' }

      if ($Length -eq 0) {
        $Values.Add('')
      } else {
        $Values.Add($Encoding.GetString($Reader.ReadBytes($Length)))
      }
    }

    return $Values.ToArray()
  } finally {
    $Reader.Close()
    $Stream.Close()
  }
}

function Read-InnoHeaderData {
  <#
  .SYNOPSIS
    Decode the fixed-order header strings and preserve compiled Pascal Script bytes.
  .PARAMETER Bytes
    The decompressed header stream bytes
  .PARAMETER Layout
    The supported Inno header layout
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The decompressed header stream bytes')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The supported Inno header layout')]
    [pscustomobject]$Layout
  )

  $Stream = [System.IO.MemoryStream]::new($Bytes, $false)
  $Reader = [System.IO.BinaryReader]::new($Stream)

  try {
    $Values = [System.Collections.Generic.List[string]]::new()
    $RawValues = [System.Collections.Generic.List[byte[]]]::new()

    # TSetupHeader stores every variable-length string before its fixed tail.
    # The catalog identifies CompiledCodeText explicitly because official
    # versions before 4.0 do not contain that field at all.
    function Read-HeaderStringGroup([int]$Count, [Text.Encoding]$Encoding) {
      for ($Index = 0; $Index -lt $Count; $Index++) {
        $Length = $Reader.ReadInt32()
        $MaximumLength = $null -ne $Layout.CompiledCodeStringIndex -and $RawValues.Count -eq $Layout.CompiledCodeStringIndex ?
        $INNO_MAX_COMPILED_CODE_SIZE : $INNO_MAX_ENTRY_STRING_SIZE
        if ($Length -lt 0 -or $Length -gt $MaximumLength -or $Length -gt ($Stream.Length - $Stream.Position)) {
          throw 'The Inno Setup header string length is invalid'
        }
        $RawValue = $Length -eq 0 ? [byte[]]::new(0) : $Reader.ReadBytes($Length)
        $RawValues.Add($RawValue)
        $Values.Add($Length -eq 0 ? '' : $Encoding.GetString($RawValue))
      }
    }

    switch ($Layout.StringEncoding) {
      'Unicode' {
        Read-HeaderStringGroup -Count $Layout.HeaderStringCount -Encoding ([Text.Encoding]::Unicode)
        Read-HeaderStringGroup -Count $Layout.HeaderAnsiStringCount -Encoding (Get-InnoAnsiEncoding)
      }
      'Ansi' {
        $AnsiCount = $Layout.HeaderStringCount + $Layout.HeaderAnsiStringCount
        Read-HeaderStringGroup -Count $AnsiCount -Encoding (Get-InnoAnsiEncoding)
      }
      default { throw "Unsupported Inno Setup header string encoding: $($Layout.StringEncoding)" }
    }

    [byte[]]$CompiledCodeBytes = [byte[]]::new(0)
    if ($null -eq $Layout.CompiledCodeStringIndex) {
      # Keep a typed zero-length array. An empty array emitted by an if
      # expression would otherwise disappear through PowerShell's pipeline.
    } elseif ($Layout.CompiledCodeStringIndex -lt 0 -or $Layout.CompiledCodeStringIndex -ge $RawValues.Count) {
      throw 'The Inno Setup CompiledCodeText field is outside the catalogued header string table.'
    } else {
      $CompiledCodeBytes = [byte[]]$RawValues[$Layout.CompiledCodeStringIndex]
    }
    if ($CompiledCodeBytes.LongLength -gt $INNO_MAX_COMPILED_CODE_SIZE) {
      throw "The compiled Inno Pascal Script exceeds the $INNO_MAX_COMPILED_CODE_SIZE-byte analysis limit."
    }

    return [pscustomobject]@{
      Values            = $Values.ToArray()
      CompiledCodeBytes = $CompiledCodeBytes
      FixedTailOffset   = $Reader.BaseStream.Position
    }
  } finally {
    $Reader.Close()
    $Stream.Close()
  }
}

function Get-InnoPEInfo {
  <#
  .SYNOPSIS
    Read basic PE architecture information from an installer executable
  .PARAMETER Path
    The path to the installer executable
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the installer executable')]
    [string]$Path
  )

  $Layout = Get-PELayout -Path $Path
  if (-not $Layout) { throw 'The file does not contain a valid PE header.' }
  $Architecture = switch ($Layout.Machine) {
    0x014C { 'x86' }; 0x8664 { 'x64' }; 0xAA64 { 'arm64' }; 0x01C4 { 'arm' }
    default { "unknown:0x$($Layout.Machine.ToString('X4'))" }
  }
  [pscustomobject]@{ Architecture = $Architecture; Is64Bit = $Layout.Machine -in 0x8664, 0xAA64; Machine = $Layout.Machine }
}

function Get-InnoHeaderArchitectureData {
  <#
  .SYNOPSIS
    Read architecture directives from Inno Setup header strings when available
  .PARAMETER HeaderValues
    The parsed Inno Setup header strings
  .PARAMETER PEInfo
    The installer PE architecture information used for default directives
  .PARAMETER HeaderFixedData
    The parsed fixed header fields, including legacy packed architecture sets
  .PARAMETER Layout
    The source-version-specific serialized header layout
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The parsed Inno Setup header strings')]
    [AllowEmptyString()]
    [string[]]$HeaderValues,

    [Parameter(Mandatory, HelpMessage = 'The installer PE architecture information used for default directives')]
    [pscustomobject]$PEInfo,

    [Parameter(Mandatory, HelpMessage = 'The parsed fixed header fields')]
    [pscustomobject]$HeaderFixedData,

    [Parameter(Mandatory, HelpMessage = 'The source-version-specific serialized header layout')]
    [pscustomobject]$Layout
  )

  $Warnings = [System.Collections.Generic.List[object]]::new()

  if ($Layout.ArchitecturesEncoding -eq 'None') {
    # Historical compilers predate architecture directives. Their x86 loader
    # can run on supported 32-bit emulation environments, but the metadata does
    # not prove a 64-bit install mode.
    return [pscustomobject]@{
      ArchitecturesAllowed                     = $null
      ArchitecturesInstallIn64BitMode          = $null
      EffectiveArchitecturesAllowed            = $null
      EffectiveArchitecturesInstallIn64BitMode = $null
      SupportedArchitectures                   = @('x86', 'x64', 'arm64')
      UnsupportedArchitectures                 = @()
      InstallIn64BitMode                       = $false
      PackedArchitecturesAllowed               = $null
      PackedArchitecturesInstallIn64BitMode    = $null
      IsKnown                                  = $true
      Diagnostics                              = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]@()) -Source 'Inno' -Kind Incomplete -Areas Metadata)
    }
  }

  if ($Layout.ArchitecturesEncoding -eq 'PackedSet') {
    # Pre-6.3 records serialize TSetupProcessorArchitectures as a one-byte set.
    # An empty allowed set means no OS architecture restriction.
    $AllowedValue = $HeaderFixedData.ArchitecturesAllowedSet
    $Install64Value = $HeaderFixedData.ArchitecturesInstallIn64BitModeSet
    $Supported = if ($AllowedValue -eq 0) {
      @('x86', 'x64', 'arm64')
    } else {
      @(
        if (($AllowedValue -band 0x02) -ne 0) { 'x86' }
        if (($AllowedValue -band 0x04) -ne 0) { 'x64' }
        if ($Layout.PackedArchitecturesIncludeArm64 -and ($AllowedValue -band 0x10) -ne 0) { 'arm64' }
      )
    }
    if (($AllowedValue -band 0x08) -ne 0) {
      $Warnings.Add('The installer supports the legacy IA64 architecture, which WinGet no longer represents.')
    }

    $Install64Architectures = @(
      if (($Install64Value -band 0x04) -ne 0) { 'x64' }
      if ($Layout.PackedArchitecturesIncludeArm64 -and ($Install64Value -band 0x10) -ne 0) { 'arm64' }
    )
    $InstallModes = @($Supported | ForEach-Object { $Install64Architectures -contains $_ } | Sort-Object -Unique)

    return [pscustomobject]@{
      ArchitecturesAllowed                     = $null
      ArchitecturesInstallIn64BitMode          = $null
      EffectiveArchitecturesAllowed            = $Supported -join ' or '
      EffectiveArchitecturesInstallIn64BitMode = $Install64Architectures -join ' or '
      SupportedArchitectures                   = $Supported
      UnsupportedArchitectures                 = @('x86', 'x64', 'arm64') | Where-Object { $Supported -notcontains $_ }
      InstallIn64BitMode                       = if ($InstallModes.Count -eq 1) { [bool]$InstallModes[0] } else { $null }
      PackedArchitecturesAllowed               = $AllowedValue
      PackedArchitecturesInstallIn64BitMode    = $Install64Value
      IsKnown                                  = $true
      Diagnostics                              = @(ConvertTo-InstallerDiagnostic -InputObject @($Warnings.ToArray()) -Source 'Inno' -Kind Incomplete -Areas Metadata)
    }
  }

  $AllowedIndex = $Layout.HeaderFields.ArchitecturesAllowed
  $Install64Index = $Layout.HeaderFields.ArchitecturesInstallIn64BitMode
  $ArchitecturesAllowed = if ($HeaderValues.Count -gt $AllowedIndex) { $HeaderValues[$AllowedIndex] } else { $null }
  $ArchitecturesInstallIn64BitMode = if ($HeaderValues.Count -gt $Install64Index) { $HeaderValues[$Install64Index] } else { $null }
  $EffectiveArchitecturesAllowed = if ([string]::IsNullOrWhiteSpace($ArchitecturesAllowed)) {
    if ($PEInfo.Architecture -eq 'x64') { 'x64compatible' } else { 'x86compatible' }
  } else { $ArchitecturesAllowed }
  $EffectiveArchitecturesInstallIn64BitMode = if ([string]::IsNullOrWhiteSpace($ArchitecturesInstallIn64BitMode) -and $PEInfo.Architecture -eq 'x64') {
    'x64compatible'
  } else { $ArchitecturesInstallIn64BitMode }

  try {
    $Supported = @(Get-InnoSupportedArchitectureList -Expression $EffectiveArchitecturesAllowed)
    $Unsupported = @('x86', 'x64', 'arm64') | Where-Object { $Supported -notcontains $_ }
    $InstallModes = @($Supported | ForEach-Object {
        -not [string]::IsNullOrWhiteSpace($EffectiveArchitecturesInstallIn64BitMode) -and
        (Test-InnoArchitectureExpression -Expression $EffectiveArchitecturesInstallIn64BitMode -Architecture $_)
      } | Sort-Object -Unique)
    $IsKnown = $true
  } catch {
    $Warnings.Add("The architecture directives could not be evaluated statically: $($_.Exception.Message)")
    $Supported = @()
    $Unsupported = @()
    $InstallModes = @()
    $IsKnown = $false
  }

  return [pscustomobject]@{
    ArchitecturesAllowed                     = $ArchitecturesAllowed
    ArchitecturesInstallIn64BitMode          = $ArchitecturesInstallIn64BitMode
    EffectiveArchitecturesAllowed            = $EffectiveArchitecturesAllowed
    EffectiveArchitecturesInstallIn64BitMode = $EffectiveArchitecturesInstallIn64BitMode
    SupportedArchitectures                   = $Supported
    UnsupportedArchitectures                 = $Unsupported
    InstallIn64BitMode                       = if ($InstallModes.Count -eq 1) { [bool]$InstallModes[0] } else { $null }
    PackedArchitecturesAllowed               = $null
    PackedArchitecturesInstallIn64BitMode    = $null
    IsKnown                                  = $IsKnown
    Diagnostics                              = @(ConvertTo-InstallerDiagnostic -InputObject @($Warnings.ToArray()) -Source 'Inno' -Kind Incomplete -Areas Metadata)
  }
}

function ConvertTo-InnoArchitectureExpressionToken {
  <#
  .SYNOPSIS
    Tokenize an Inno Setup architecture expression
  .PARAMETER Expression
    The ArchitecturesAllowed expression
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The ArchitecturesAllowed expression')]
    [string]$Expression
  )

  $Tokens = [System.Collections.Generic.List[string]]::new()
  $Text = $Expression.ToLowerInvariant()
  $Position = 0
  while ($Position -lt $Text.Length) {
    if ([char]::IsWhiteSpace($Text[$Position])) {
      $Position++
      continue
    }
    if ($Text[$Position] -in @('(', ')')) {
      $Tokens.Add([string]$Text[$Position])
      $Position++
      continue
    }

    $Match = [regex]::Match($Text.Substring($Position), '^[a-z_][a-z0-9_\\]*')
    if (-not $Match.Success) {
      throw "Invalid symbol '$($Text[$Position])' in Inno Setup architecture expression"
    }
    $Tokens.Add($Match.Value)
    $Position += $Match.Length
  }
  if ($Tokens.Count -eq 0) { return @() }

  $Normalized = [System.Collections.Generic.List[string]]::new()
  $PreviousIsOperand = $false

  foreach ($Token in $Tokens) {
    $CurrentIsOperand = $Token -notin @('and', 'or', 'not', '(', ')')
    if (($PreviousIsOperand -or ($Normalized.Count -gt 0 -and $Normalized[$Normalized.Count - 1] -eq ')')) -and $CurrentIsOperand) {
      # SilentOrAllowed inserts OR only before another identifier.
      $Normalized.Add('or')
    }
    $Normalized.Add($Token)
    $PreviousIsOperand = $CurrentIsOperand
  }

  return $Normalized.ToArray()
}

function Test-InnoArchitectureIdentifier {
  <#
  .SYNOPSIS
    Evaluate a single Inno Setup architecture identifier for a Windows architecture
  .PARAMETER Identifier
    The architecture identifier from the Inno expression
  .PARAMETER Architecture
    The target Windows architecture to test
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The architecture identifier from the Inno expression')]
    [string]$Identifier,

    [Parameter(Mandatory, HelpMessage = 'The target Windows architecture to test')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  $KnownIdentifiers = @('arm32compatible', 'arm64', 'win64', 'x64', 'x64os', 'x64compatible', 'x86', 'x86os', 'x86compatible')
  if ($Identifier -notin $KnownIdentifiers) {
    throw "Unknown Inno Setup architecture identifier: $Identifier"
  }

  switch ($Architecture) {
    'x86' {
      return $Identifier -in @('x86', 'x86os', 'x86compatible')
    }
    'x64' {
      return $Identifier -in @('x64', 'x64os', 'x64compatible', 'win64', 'x86compatible')
    }
    'arm64' {
      return $Identifier -in @('arm32compatible', 'arm64', 'win64', 'x64compatible', 'x86compatible')
    }
  }
}

function Test-InnoArchitectureExpression {
  <#
  .SYNOPSIS
    Evaluate whether an Inno Setup architecture expression supports a Windows architecture
  .PARAMETER Expression
    The ArchitecturesAllowed expression
  .PARAMETER Architecture
    The target Windows architecture to test
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The ArchitecturesAllowed expression')]
    [string]$Expression,

    [Parameter(Mandatory, HelpMessage = 'The target Windows architecture to test')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  # Convert the compiler expression to reverse-polish notation with a small
  # shunting-yard evaluator. No Inno Pascal code or host architecture is run.
  $Tokens = ConvertTo-InnoArchitectureExpressionToken -Expression $Expression
  if (-not $Tokens) { throw 'The Inno Setup architecture expression is empty' }

  $Precedence = @{
    'or'  = 1
    'and' = 2
    'not' = 3
  }
  $Output = [System.Collections.Generic.List[string]]::new()
  $Operators = [System.Collections.Generic.Stack[string]]::new()

  # Build RPN using Inno's not > and > or precedence and explicit parentheses.
  foreach ($Token in $Tokens) {
    if ($Token -notin @('and', 'or', 'not', '(', ')')) {
      $Output.Add($Token)
      continue
    }

    switch ($Token) {
      '(' { $Operators.Push($Token) }
      ')' {
        while ($Operators.Count -gt 0 -and $Operators.Peek() -ne '(') {
          $Output.Add($Operators.Pop())
        }
        if ($Operators.Count -eq 0 -or $Operators.Peek() -ne '(') {
          throw 'The Inno Setup architecture expression has an unmatched closing parenthesis'
        }
        $Operators.Pop() | Out-Null
      }
      default {
        while (
          $Operators.Count -gt 0 -and
          $Operators.Peek() -ne '(' -and
          ($Precedence[$Operators.Peek()] -gt $Precedence[$Token] -or
          ($Token -ne 'not' -and $Precedence[$Operators.Peek()] -eq $Precedence[$Token]))
        ) {
          $Output.Add($Operators.Pop())
        }
        $Operators.Push($Token)
      }
    }
  }

  while ($Operators.Count -gt 0) {
    $Operator = $Operators.Pop()
    if ($Operator -eq '(') { throw 'The Inno Setup architecture expression has an unmatched opening parenthesis' }
    $Output.Add($Operator)
  }

  # Evaluate identifiers against the requested Windows architecture only after
  # syntax normalization, rejecting missing operands deterministically.
  $Values = [System.Collections.Generic.Stack[bool]]::new()
  foreach ($Token in $Output) {
    switch ($Token) {
      'not' {
        if ($Values.Count -lt 1) { throw 'The Inno Setup architecture expression is missing an operand for not' }
        $Values.Push(-not $Values.Pop())
      }
      'and' {
        if ($Values.Count -lt 2) { throw 'The Inno Setup architecture expression is missing an operand for and' }
        $Right = $Values.Pop()
        $Left = $Values.Pop()
        $Values.Push($Left -and $Right)
      }
      'or' {
        if ($Values.Count -lt 2) { throw 'The Inno Setup architecture expression is missing an operand for or' }
        $Right = $Values.Pop()
        $Left = $Values.Pop()
        $Values.Push($Left -or $Right)
      }
      default {
        $Values.Push((Test-InnoArchitectureIdentifier -Identifier $Token -Architecture $Architecture))
      }
    }
  }

  if ($Values.Count -ne 1) { throw 'The Inno Setup architecture expression is invalid' }
  return $Values.Pop()
}

function Get-InnoBooleanDirectiveInfo {
  <#
  .SYNOPSIS
    Resolve a static Inno Setup yes/no directive and preserve dynamic expressions as unknown
  .PARAMETER Value
    The serialized directive value from the setup header
  .PARAMETER Default
    The default value used by Inno Setup when the directive is omitted
  .PARAMETER StaticReturnValues
    Optional Pascal Script function return states used to evaluate directive checks.
  #>
  [OutputType([pscustomobject])]
  param (
    [AllowNull()]
    [AllowEmptyString()]
    [string]$Value,

    [Parameter(Mandatory, HelpMessage = 'The default value used by Inno Setup when the directive is omitted')]
    [bool]$Default,

    [System.Collections.IDictionary]$StaticReturnValues = @{}
  )

  if ([string]::IsNullOrWhiteSpace($Value)) {
    return [pscustomobject]@{ Value = $Default; IsResolved = $true; IsDefault = $true; IsDynamic = $false }
  }

  $TrimmedValue = $Value.Trim()
  switch -Regex ($TrimmedValue) {
    '^(?i:yes|true|1)$' { return [pscustomobject]@{ Value = $true; IsResolved = $true; IsDefault = $false; IsDynamic = $false } }
    '^(?i:no|false|0)$' { return [pscustomobject]@{ Value = $false; IsResolved = $true; IsDefault = $false; IsDynamic = $false } }
  }

  # Inno's EvalDirectiveCheck passes nonliteral values through TSimpleExpression.
  # Translate its not/and/or spelling to the shared bounded three-valued parser;
  # parameterized callbacks and unknown functions remain unknown.
  $IdentifierStates = [ordered]@{}
  foreach ($Entry in $StaticReturnValues.GetEnumerator()) {
    if ($Entry.Value -is [bool]) { $IdentifierStates[[string]$Entry.Key] = $Entry.Value ? 'True' : 'False' }
  }
  $Expression = [regex]::Replace($TrimmedValue, '\bnot\b', '!', 'IgnoreCase,CultureInvariant')
  $Expression = [regex]::Replace($Expression, '\band\b', '&&', 'IgnoreCase,CultureInvariant')
  $Expression = [regex]::Replace($Expression, '\bor\b', '||', 'IgnoreCase,CultureInvariant')
  $Expression = [regex]::Replace($Expression, '\byes\b', 'true', 'IgnoreCase,CultureInvariant')
  $Expression = [regex]::Replace($Expression, '\bno\b', 'false', 'IgnoreCase,CultureInvariant')
  $Result = Resolve-InstallerBooleanExpression -Expression $Expression -IdentifierState $IdentifierStates -MaximumTokenCount 256 -MaximumDepth 32
  if ($Result.State -in @('True', 'False')) {
    return [pscustomobject]@{
      Value = $Result.State -ceq 'True'; IsResolved = $true; IsDefault = $false; IsDynamic = $true
      Identifiers = $Result.Identifiers; UnknownIdentifiers = $Result.UnknownIdentifiers; Reasons = $Result.Reasons
    }
  }
  return [pscustomobject]@{
    Value = $null; IsResolved = $false; IsDefault = $false; IsDynamic = $true
    Identifiers = $Result.Identifiers; UnknownIdentifiers = $Result.UnknownIdentifiers; Reasons = $Result.Reasons
  }
}

function Resolve-InnoBooleanDirective {
  <#
  .SYNOPSIS
    Resolve a static Inno Setup yes/no directive, returning null for a dynamic expression
  .PARAMETER Value
    The serialized directive value from the setup header
  .PARAMETER Default
    The default value used by Inno Setup when the directive is omitted
  #>
  [OutputType([Nullable[bool]])]
  param (
    [AllowNull()]
    [AllowEmptyString()]
    [string]$Value,

    [Parameter(Mandatory, HelpMessage = 'The default value used by Inno Setup when the directive is omitted')]
    [bool]$Default
  )

  return (Get-InnoBooleanDirectiveInfo -Value $Value -Default $Default).Value
}

function Get-InnoAppsAndFeaturesEntryInfo {
  <#
  .SYNOPSIS
    Determine whether Inno Setup should create its own Apps & Features registry entry
  .PARAMETER HeaderValues
    The parsed Inno Setup header strings
  .PARAMETER HeaderFixedData
    Fixed-header option evidence used by Inno Setup versions before 5.3.10
  .PARAMETER StaticReturnValues
    Optional proven Pascal Script return values used by directive-check expressions.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The parsed Inno Setup header strings')]
    [AllowEmptyString()]
    [string[]]$HeaderValues,

    [Parameter(Mandatory, HelpMessage = 'The catalogued Inno Setup layout')]
    [pscustomobject]$Layout,

    [Parameter(HelpMessage = 'Fixed-header option evidence used by Inno Setup versions before 5.3.10')]
    [AllowNull()]
    [pscustomobject]$HeaderFixedData,

    [System.Collections.IDictionary]$StaticReturnValues = @{}
  )

  $CreateKeyIndex = $Layout.HeaderFields.CreateUninstallRegKey
  $UninstallableIndex = $Layout.HeaderFields.Uninstallable
  $CreateUninstallRegKey = if ($HeaderValues.Count -gt $CreateKeyIndex) { $HeaderValues[$CreateKeyIndex] } else { $null }
  $Uninstallable = if ($HeaderValues.Count -gt $UninstallableIndex) { $HeaderValues[$UninstallableIndex] } else { $null }

  # Inno writes an ARP entry only when the uninstall registry key is created
  # and an uninstaller is registered. In 5.3.8 and 5.3.10 respectively, these
  # values moved from option bits to expression-capable serialized strings.
  $CreateUninstallRegKeyInfo = if ($null -ne $Layout.LegacyCreateUninstallRegKeyOptionBit) {
    if ($null -ne $HeaderFixedData -and $null -ne $HeaderFixedData.LegacyCreateUninstallRegKey) {
      [pscustomobject]@{ Value = [bool]$HeaderFixedData.LegacyCreateUninstallRegKey; IsResolved = $true; IsDefault = $false; IsDynamic = $false }
    } else {
      [pscustomobject]@{ Value = $null; IsResolved = $false; IsDefault = $false; IsDynamic = $false }
    }
  } else {
    Get-InnoBooleanDirectiveInfo -Value $CreateUninstallRegKey -Default $true -StaticReturnValues $StaticReturnValues
  }
  $UninstallableInfo = if ($null -ne $Layout.LegacyUninstallableOptionBit) {
    if ($null -ne $HeaderFixedData -and $null -ne $HeaderFixedData.LegacyUninstallable) {
      [pscustomobject]@{ Value = [bool]$HeaderFixedData.LegacyUninstallable; IsResolved = $true; IsDefault = $false; IsDynamic = $false }
    } else {
      [pscustomobject]@{ Value = $null; IsResolved = $false; IsDefault = $false; IsDynamic = $false }
    }
  } else {
    Get-InnoBooleanDirectiveInfo -Value $Uninstallable -Default $true -StaticReturnValues $StaticReturnValues
  }

  if ($null -ne $Layout.LegacyCreateUninstallRegKeyOptionBit -and $CreateUninstallRegKeyInfo.IsResolved) {
    $CreateUninstallRegKey = $CreateUninstallRegKeyInfo.Value ? 'yes' : 'no'
  }
  if ($null -ne $Layout.LegacyUninstallableOptionBit -and $UninstallableInfo.IsResolved) {
    $Uninstallable = $UninstallableInfo.Value ? 'yes' : 'no'
  }
  $WritesAppsAndFeaturesEntry = if (
    ($CreateUninstallRegKeyInfo.IsResolved -and -not $CreateUninstallRegKeyInfo.Value) -or
    ($UninstallableInfo.IsResolved -and -not $UninstallableInfo.Value)
  ) {
    $false
  } elseif ($CreateUninstallRegKeyInfo.IsResolved -and $UninstallableInfo.IsResolved) {
    $true
  } else {
    $null
  }

  return [pscustomobject]@{
    WritesAppsAndFeaturesEntry    = $WritesAppsAndFeaturesEntry
    CreateUninstallRegKey         = $CreateUninstallRegKey
    Uninstallable                 = $Uninstallable
    CreatesUninstallRegistryKey   = $CreateUninstallRegKeyInfo.Value
    RegistersUninstaller          = $UninstallableInfo.Value
    CreateUninstallRegKeyResolved = $CreateUninstallRegKeyInfo.IsResolved
    UninstallableResolved         = $UninstallableInfo.IsResolved
    IsResolved                    = $null -ne $WritesAppsAndFeaturesEntry
    IsKnown                       = $CreateUninstallRegKeyInfo.IsResolved -and $UninstallableInfo.IsResolved
  }
}

function Get-InnoUnsupportedArchitectureList {
  <#
  .SYNOPSIS
    Get Windows architectures not supported by an Inno Setup architecture expression
  .PARAMETER Expression
    The effective ArchitecturesAllowed expression
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The effective ArchitecturesAllowed expression')]
    [AllowEmptyString()]
    [string]$Expression
  )

  if ([string]::IsNullOrWhiteSpace($Expression)) { return @() }

  @('x86', 'x64', 'arm64') | Where-Object {
    -not (Test-InnoArchitectureExpression -Expression $Expression -Architecture $_)
  }
}

function Get-InnoSupportedArchitectureList {
  <#
  .SYNOPSIS
    Get Windows architectures supported by an Inno Setup architecture expression
  .PARAMETER Expression
    The effective ArchitecturesAllowed expression
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The effective ArchitecturesAllowed expression')]
    [AllowEmptyString()]
    [string]$Expression
  )

  if ([string]::IsNullOrWhiteSpace($Expression)) { return @() }

  @('x86', 'x64', 'arm64') | Where-Object {
    Test-InnoArchitectureExpression -Expression $Expression -Architecture $_
  }
}

function Read-InnoHeaderFixedData {
  <#
  .SYNOPSIS
    Read selected fixed Inno Setup header fields from the decompressed header stream
  .PARAMETER Bytes
    The decompressed header stream bytes
  .PARAMETER Layout
    The supported Inno header layout
  .PARAMETER VersionNumber
    The numeric Inno Setup version
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The decompressed header stream bytes')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The supported Inno header layout')]
    [pscustomobject]$Layout
  )

  $Stream = [System.IO.MemoryStream]::new($Bytes, $false)
  $Reader = [System.IO.BinaryReader]::new($Stream)

  try {
    # Serialized variable-length strings precede a generation-specific fixed
    # tail. Consume them according to the selected source-backed layout first.
    switch ($Layout.StringEncoding) {
      'Unicode' {
        $null = Read-InnoReaderStrings -Reader $Reader -Count $Layout.HeaderStringCount -Encoding ([System.Text.Encoding]::Unicode)
        $null = Read-InnoReaderStrings -Reader $Reader -Count $Layout.HeaderAnsiStringCount -Encoding (Get-InnoAnsiEncoding)
      }
      'Ansi' {
        $AnsiCount = $Layout.HeaderStringCount + $Layout.HeaderAnsiStringCount
        $null = Read-InnoReaderStrings -Reader $Reader -Count $AnsiCount -Encoding (Get-InnoAnsiEncoding)
      }
      default { throw "Unsupported Inno Setup header string encoding: $($Layout.StringEncoding)" }
    }

    $FixedTailOffset = $Reader.BaseStream.Position
    # These offsets are relative to the fixed-tail start, not the beginning of
    # the decompressed block. Validate the furthest field before seeking.
    $RequiredOffsets = @(
      if ($null -ne $Layout.SlicesPerDiskOffset) {
        $Layout.SlicesPerDiskOffset + 3
      }
      $Layout.PrivilegesRequiredOffset
      $Layout.PrivilegesRequiredOverridesAllowedOffset
      $Layout.ArchitecturesAllowedOffset
      $Layout.ArchitecturesInstallIn64BitModeOffset
      $Layout.CompressMethodOffset
      if ($null -ne $Layout.LegacyHeaderOptionsOffset) {
        $Layout.LegacyHeaderOptionsOffset + $Layout.LegacyHeaderOptionsSize - 1
      }
    ) | Where-Object { $null -ne $_ }
    $LastRequiredOffset = ($RequiredOffsets | Measure-Object -Maximum).Maximum
    if ($null -ne $LastRequiredOffset -and $FixedTailOffset + $LastRequiredOffset -ge $Reader.BaseStream.Length) {
      throw 'The Inno Setup fixed header is truncated'
    }

    # Decode compiler enums and bitsets without evaluating script expressions;
    # unknown enum values remain explicit rather than receiving a guessed scope.
    $PrivilegesRequiredValue = $null
    $PrivilegesRequired = $null
    if ($null -ne $Layout.PrivilegesRequiredOffset) {
      $Reader.BaseStream.Seek($FixedTailOffset + $Layout.PrivilegesRequiredOffset, 'Begin') | Out-Null
      $PrivilegesRequiredValue = $Reader.ReadByte()
      $PrivilegesRequired = if ($PrivilegesRequiredValue -lt $Layout.PrivilegesRequiredNames.Count) {
        $Layout.PrivilegesRequiredNames[$PrivilegesRequiredValue]
      } else {
        "unknown:$PrivilegesRequiredValue"
      }
    }

    $Overrides = @()
    if ($null -ne $Layout.PrivilegesRequiredOverridesAllowedOffset) {
      $Reader.BaseStream.Seek($FixedTailOffset + $Layout.PrivilegesRequiredOverridesAllowedOffset, 'Begin') | Out-Null
      $OverridesValue = $Reader.ReadByte()
      if (($OverridesValue -band 0x01) -ne 0) { $Overrides += 'commandline' }
      if (($OverridesValue -band 0x02) -ne 0) { $Overrides += 'dialog' }
    }

    $ArchitecturesAllowedSet = $null
    $ArchitecturesInstallIn64BitModeSet = $null
    if ($Layout.ArchitecturesEncoding -eq 'PackedSet') {
      $Reader.BaseStream.Seek($FixedTailOffset + $Layout.ArchitecturesAllowedOffset, 'Begin') | Out-Null
      $ArchitecturesAllowedSet = $Reader.ReadByte()
      $Reader.BaseStream.Seek($FixedTailOffset + $Layout.ArchitecturesInstallIn64BitModeOffset, 'Begin') | Out-Null
      $ArchitecturesInstallIn64BitModeSet = $Reader.ReadByte()
    }

    $CompressMethodValue = $null
    $CompressMethod = $null
    if ($null -ne $Layout.CompressMethodOffset) {
      $Reader.BaseStream.Seek($FixedTailOffset + $Layout.CompressMethodOffset, 'Begin') | Out-Null
      $CompressMethodValue = $Reader.ReadByte()
      $CompressMethod = switch ($CompressMethodValue) {
        0 { 'Stored' }
        1 { 'Zlib' }
        2 { 'BZip2' }
        3 { 'Lzma' }
        4 { 'Lzma2' }
        5 { if ($Layout.CompressionCapabilities -split ',' -contains 'Zstd') { 'Zstd' } }
      }
      if (-not $CompressMethod) { throw "The Inno Setup compression method is invalid: $CompressMethodValue" }
    }

    # Read the exact source-backed packed-header field. Inno 1.x-3.x did not
    # serialize SlicesPerDisk and always used the catalogued default of one.
    $SlicesPerDisk = $Layout.SlicesPerDiskDefault
    if ($null -ne $Layout.SlicesPerDiskOffset) {
      $Reader.BaseStream.Seek($FixedTailOffset + $Layout.SlicesPerDiskOffset, 'Begin') | Out-Null
      $CandidateSlicesPerDisk = $Reader.ReadInt32()
      if ($CandidateSlicesPerDisk -ge 1 -and $CandidateSlicesPerDisk -le 26) {
        $SlicesPerDisk = $CandidateSlicesPerDisk
      } else {
        throw "The Inno Setup SlicesPerDisk value '$CandidateSlicesPerDisk' is outside the supported range 1..26"
      }
    }

    $LegacyCreateUninstallRegKey = $null
    $LegacyUninstallable = $null
    if ($null -ne $Layout.LegacyHeaderOptionsOffset) {
      # Packed Pascal sets use ordinal-numbered bits in little-endian byte order.
      # Read the complete historical set before testing the two ARP-related bits.
      $Reader.BaseStream.Seek($FixedTailOffset + $Layout.LegacyHeaderOptionsOffset, 'Begin') | Out-Null
      $HeaderOptions = $Reader.ReadBytes($Layout.LegacyHeaderOptionsSize)
      if ($HeaderOptions.Length -ne $Layout.LegacyHeaderOptionsSize) { throw 'The Inno Setup header options are truncated' }
      if ($null -ne $Layout.LegacyCreateUninstallRegKeyOptionBit) {
        $Bit = [int]$Layout.LegacyCreateUninstallRegKeyOptionBit
        $LegacyCreateUninstallRegKey = [bool]($HeaderOptions[$Bit -shr 3] -band (1 -shl ($Bit % 8)))
      }
      if ($null -ne $Layout.LegacyUninstallableOptionBit) {
        $Bit = [int]$Layout.LegacyUninstallableOptionBit
        $LegacyUninstallable = [bool]($HeaderOptions[$Bit -shr 3] -band (1 -shl ($Bit % 8)))
      }
    }

    return [pscustomobject]@{
      PrivilegesRequired                 = $PrivilegesRequired
      PrivilegesRequiredOverridesAllowed = $Overrides
      SupportsPrivilegeOverride          = [bool]$Overrides
      SupportsCommandLineScopeOverride   = $Overrides -contains 'commandline'
      ArchitecturesAllowedSet            = $ArchitecturesAllowedSet
      ArchitecturesInstallIn64BitModeSet = $ArchitecturesInstallIn64BitModeSet
      CompressMethod                     = $CompressMethod
      CompressMethodValue                = $CompressMethodValue
      SlicesPerDisk                      = $SlicesPerDisk
      LegacyCreateUninstallRegKey        = $LegacyCreateUninstallRegKey
      LegacyUninstallable                = $LegacyUninstallable
    }
  } finally {
    $Reader.Close()
    $Stream.Close()
  }
}

function Convert-InnoPrivilegeToScope {
  <#
  .SYNOPSIS
    Convert an Inno Setup PrivilegesRequired value to its default install scope
  .PARAMETER PrivilegesRequired
    The parsed PrivilegesRequired value
  #>
  [OutputType([string])]
  param (
    [AllowNull()]
    [string]$PrivilegesRequired
  )

  switch ($PrivilegesRequired) {
    'none' { 'user' }
    'lowest' { 'user' }
    'poweruser' { 'machine' }
    'admin' { 'machine' }
    default { $null }
  }
}

function Find-InnoConstantEnd {
  <#
  .SYNOPSIS
    Find the closing brace of an Inno Setup constant, including nested constants
  .PARAMETER Value
    The compiled directive value
  .PARAMETER StartIndex
    The zero-based index of the opening brace
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The compiled directive value')]
    [string]$Value,

    [Parameter(Mandatory, HelpMessage = 'The zero-based index of the opening brace')]
    [int]$StartIndex
  )

  $Depth = 1
  $Index = $StartIndex + 1
  while ($Index -lt $Value.Length) {
    if ($Value[$Index] -eq '{') {
      if ($Index + 1 -lt $Value.Length -and $Value[$Index + 1] -eq '{') {
        $Index += 2
        continue
      }
      $Depth++
    } elseif ($Value[$Index] -eq '}') {
      $Depth--
      if ($Depth -eq 0) { return $Index }
    }
    $Index++
  }

  return -1
}

function Get-InnoStaticStringInfo {
  <#
  .SYNOPSIS
    Decode literal braces and resolve only explicitly supplied static Inno constants
  .PARAMETER Value
    The raw compiled directive value
  .PARAMETER ConstantMap
    Static constant names and their manifest-safe replacement values
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The raw compiled directive value')]
    [AllowEmptyString()]
    [string]$Value,

    [Parameter(HelpMessage = 'Static constant names and their manifest-safe replacement values')]
    [System.Collections.IDictionary]$ConstantMap = [ordered]@{}
  )

  $Builder = [System.Text.StringBuilder]::new($Value.Length)
  $UnresolvedConstants = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  $Index = 0
  while ($Index -lt $Value.Length) {
    if ($Value[$Index] -ne '{') {
      $null = $Builder.Append($Value[$Index])
      $Index++
      continue
    }

    if ($Index + 1 -lt $Value.Length -and $Value[$Index + 1] -eq '{') {
      # ExpandConstEx2 treats doubled opening braces outside constants as one literal brace.
      $null = $Builder.Append('{')
      $Index += 2
      continue
    }

    $EndIndex = Find-InnoConstantEnd -Value $Value -StartIndex $Index
    if ($EndIndex -lt 0) {
      $null = $UnresolvedConstants.Add($Value.Substring($Index))
      $null = $Builder.Append($Value.Substring($Index))
      break
    }

    $ConstantText = $Value.Substring($Index, $EndIndex - $Index + 1)
    $ConstantName = $Value.Substring($Index + 1, $EndIndex - $Index - 1)
    if ($ConstantMap.Contains($ConstantName) -and $null -ne $ConstantMap[$ConstantName]) {
      $null = $Builder.Append([string]$ConstantMap[$ConstantName])
    } else {
      $null = $UnresolvedConstants.Add($ConstantText)
      $null = $Builder.Append($ConstantText)
    }
    $Index = $EndIndex + 1
  }

  $DecodedValue = $Builder.ToString()
  return [pscustomobject]@{
    Value               = $UnresolvedConstants.Count -eq 0 ? $DecodedValue : $null
    DecodedValue        = $DecodedValue
    IsResolved          = $UnresolvedConstants.Count -eq 0
    UnresolvedConstants = [string[]]@($UnresolvedConstants)
  }
}

function Get-InnoArchitectureConstantRequirement {
  <#
  .SYNOPSIS
    Identify required Inno constants that cannot be expanded on 32-bit Windows.
  .PARAMETER Values
    Named, always-expanded setup values. Keys identify the source field in the
    returned evidence and values contain the raw compiled Inno strings.
  .PARAMETER DefaultScope
    The compiled default install scope used to resolve auto* constants.
  .PARAMETER SupportsScopeOverride
    Whether command-line scope selection can avoid a machine-only auto*64 path.
  .OUTPUTS
    A requirement object containing direct evidence, scope-conditional evidence,
    required constant names, and unsupported operating-system architectures.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'Named setup values that Inno expands on every applicable installation path')]
    [System.Collections.IDictionary]$Values,

    [AllowNull()]
    [string]$DefaultScope,

    [switch]$SupportsScopeOverride
  )

  $DirectConstantNames = @{
    'commonpf64' = 'commonpf64'
    'pf64'       = 'commonpf64'
    'commoncf64' = 'commoncf64'
    'cf64'       = 'commoncf64'
    'dotnet2064' = 'dotnet2064'
    'dotnet4064' = 'dotnet4064'
  }
  $AutoConstantNames = @{
    'autopf64' = 'commonpf64'
    'autocf64' = 'commoncf64'
  }
  $Requirements = [Collections.Generic.List[object]]::new()
  $ConditionalRequirements = [Collections.Generic.List[object]]::new()
  $RequiredConstants = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

  foreach ($Field in $Values.GetEnumerator()) {
    $Value = [string]$Field.Value
    if ([string]::IsNullOrEmpty($Value)) { continue }

    $Index = 0
    while ($Index -lt $Value.Length) {
      $OpenIndex = $Value.IndexOf('{', $Index)
      if ($OpenIndex -lt 0) { break }
      if ($OpenIndex + 1 -lt $Value.Length -and $Value[$OpenIndex + 1] -eq '{') {
        # Inno treats doubled opening braces as literal text, so they cannot
        # impose an operating-system requirement.
        $Index = $OpenIndex + 2
        continue
      }

      $EndIndex = Find-InnoConstantEnd -Value $Value -StartIndex $OpenIndex
      if ($EndIndex -lt 0) { break }
      $RawConstant = $Value.Substring($OpenIndex + 1, $EndIndex - $OpenIndex - 1)
      $ConstantName = $RawConstant.Trim().ToLowerInvariant()
      $CanonicalName = $null
      $Reason = $null
      $IsScopeConditional = $false

      if ($DirectConstantNames.ContainsKey($ConstantName)) {
        $CanonicalName = $DirectConstantNames[$ConstantName]
        $Reason = 'The Inno runtime raises an internal error when this constant is expanded on 32-bit Windows.'
      } elseif ($ConstantName -match '^reg:(?<Root>hk(?:a|cr|cu|lm|u|cc)64)\\') {
        $CanonicalName = "reg:$($Matches.Root.ToUpperInvariant())"
        $Reason = 'The Inno runtime rejects the 64-bit registry view on 32-bit Windows.'
      } elseif ($AutoConstantNames.ContainsKey($ConstantName)) {
        # auto*64 becomes common*64 in administrative mode and user* in
        # non-administrative mode. A supported command-line scope override can
        # therefore keep x86 viable even when the default scope is machine.
        if ($DefaultScope -eq 'machine' -and -not $SupportsScopeOverride) {
          $CanonicalName = $AutoConstantNames[$ConstantName]
          $Reason = 'The auto*64 constant resolves to a common 64-bit folder in the installer''s fixed machine scope.'
        } elseif ($DefaultScope -ne 'user') {
          $CanonicalName = $AutoConstantNames[$ConstantName]
          $Reason = 'The auto*64 constant requires 64-bit Windows only when this installer runs in machine scope.'
          $IsScopeConditional = $true
        }
      }

      if ($CanonicalName) {
        $Evidence = [pscustomobject][ordered]@{
          Field             = [string]$Field.Key
          Constant          = "{$RawConstant}"
          CanonicalConstant = $CanonicalName
          RawValue          = $Value
          Reason            = $Reason
          ScopeConditional  = $IsScopeConditional
        }
        if ($IsScopeConditional) {
          $ConditionalRequirements.Add($Evidence)
        } else {
          $Requirements.Add($Evidence)
          $null = $RequiredConstants.Add($CanonicalName)
        }
      }
      $Index = $EndIndex + 1
    }
  }

  return [pscustomobject][ordered]@{
    Requires64BitWindows     = $Requirements.Count -gt 0
    RequiredConstants        = [string[]]@($RequiredConstants | Sort-Object)
    UnsupportedArchitectures = [string[]]@($Requirements.Count -gt 0 ? @('x86') : @())
    Evidence                 = [pscustomobject[]]$Requirements.ToArray()
    ConditionalEvidence      = [pscustomobject[]]$ConditionalRequirements.ToArray()
  }
}

function ConvertFrom-InnoEscapedString {
  <#
  .SYNOPSIS
    Decode escaped literal opening braces in an Inno Setup directive value
  .PARAMETER Value
    The raw compiled directive value
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The raw compiled directive value')]
    [AllowEmptyString()]
    [string]$Value
  )

  return (Get-InnoStaticStringInfo -Value $Value).DecodedValue
}

function Get-InnoDefaultDirectoryConstantMap {
  <#
  .SYNOPSIS
    Get deterministic Inno directory constants as WinGet environment-variable paths
  .PARAMETER DefaultScope
    The default administrative or non-administrative install scope
  .PARAMETER InstallIn64BitMode
    Whether every supported target architecture uses Inno 64-bit install mode
  #>
  [OutputType([System.Collections.IDictionary])]
  param (
    [AllowNull()]
    [string]$DefaultScope,

    [AllowNull()]
    [Nullable[bool]]$InstallIn64BitMode
  )

  # Map only deterministic built-in constants to WinGet-style environment paths.
  # Dynamic {code:*} constants are left unresolved elsewhere.
  $Map = [ordered]@{
    'win'           = '%SystemRoot%'
    'sysnative'     = '%SystemRoot%\System32'
    'sd'            = '%SystemDrive%'
    'localappdata'  = '%LocalAppData%'
    'userappdata'   = '%AppData%'
    'commonappdata' = '%ProgramData%'
    'userpf'        = '%LocalAppData%\Programs'
    'usercf'        = '%LocalAppData%\Programs\Common'
    'userfonts'     = '%LocalAppData%\Microsoft\Windows\Fonts'
    'commonfonts'   = '%SystemRoot%\Fonts'
    'commonpf32'    = '%ProgramFiles(x86)%'
    'pf32'          = '%ProgramFiles(x86)%'
    'commonpf64'    = '%ProgramFiles%'
    'pf64'          = '%ProgramFiles%'
    'commoncf32'    = '%ProgramFiles(x86)%\Common Files'
    'cf32'          = '%ProgramFiles(x86)%\Common Files'
    'commoncf64'    = '%ProgramFiles%\Common Files'
    'cf64'          = '%ProgramFiles%\Common Files'
  }

  # Generic Program Files constants depend on the install-mode expression and
  # are omitted when that expression is not statically uniform.
  if ($null -ne $InstallIn64BitMode) {
    $Map['commonpf'] = $Map[[bool]$InstallIn64BitMode ? 'commonpf64' : 'commonpf32']
    $Map['pf'] = $Map['commonpf']
    $Map['commoncf'] = $Map[[bool]$InstallIn64BitMode ? 'commoncf64' : 'commoncf32']
    $Map['cf'] = $Map['commoncf']
  }

  # auto* constants select user or common roots from the default scope. Unresolved
  # or dual defaults leave those constants unmapped.
  if ($DefaultScope -eq 'user') {
    foreach ($Name in @('autopf', 'autopf32', 'autopf64')) { $Map[$Name] = $Map['userpf'] }
    foreach ($Name in @('autocf', 'autocf32', 'autocf64')) { $Map[$Name] = $Map['usercf'] }
    $Map['autoappdata'] = $Map['userappdata']
    $Map['autofonts'] = $Map['userfonts']
  } elseif ($DefaultScope -eq 'machine') {
    $Map['autopf32'] = $Map['commonpf32']
    $Map['autopf64'] = $Map['commonpf64']
    $Map['autocf32'] = $Map['commoncf32']
    $Map['autocf64'] = $Map['commoncf64']
    if ($null -ne $InstallIn64BitMode) {
      $Map['autopf'] = $Map['commonpf']
      $Map['autocf'] = $Map['commoncf']
    }
    $Map['autoappdata'] = $Map['commonappdata']
    $Map['autofonts'] = $Map['commonfonts']
  }

  return $Map
}

function Get-InnoUninstallRegKeyBaseName {
  <#
  .SYNOPSIS
    Convert an expanded Inno AppId to the built-in uninstall registry key base name
  .PARAMETER AppId
    The statically expanded AppId
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The statically expanded AppId')]
    [string]$AppId
  )

  if ($AppId.Length -le 57 -or $AppId.ToCharArray().Where({ [int]$_ -gt 126 }, 'First').Count -gt 0) {
    return $AppId
  }

  $Crc32 = Get-BinaryCrc32 -Bytes ([System.Text.Encoding]::ASCII.GetBytes($AppId))
  return $AppId.Substring(0, 48) + '~' + $Crc32.ToString('x8')
}

function Get-InnoProductCode {
  <#
  .SYNOPSIS
    Get the built-in Inno Apps & Features key name used as the WinGet ProductCode
  .PARAMETER AppId
    The statically expanded AppId
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The statically expanded AppId')]
    [string]$AppId
  )

  return "$(Get-InnoUninstallRegKeyBaseName -AppId $AppId)_is1"
}

function Resolve-InnoDefaultDirectory {
  <#
  .SYNOPSIS
    Resolve the common deterministic directory constants used in DefaultDirName
  .PARAMETER Value
    The raw DefaultDirName value
  .PARAMETER DefaultScope
    Scope or elevation evidence used to classify user, machine, or conditional installation.
  .PARAMETER InstallIn64BitMode
    Target architecture evidence used to reproduce the installer payload or directory selection.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The raw DefaultDirName value')]
    [AllowEmptyString()]
    [string]$Value,

    [AllowNull()]
    [string]$DefaultScope,

    [AllowNull()]
    [Nullable[bool]]$InstallIn64BitMode
  )

  $ConstantMap = Get-InnoDefaultDirectoryConstantMap -DefaultScope $DefaultScope -InstallIn64BitMode $InstallIn64BitMode
  return (Get-InnoStaticStringInfo -Value $Value -ConstantMap $ConstantMap).Value
}

function Test-InnoResolvedValue {
  <#
  .SYNOPSIS
    Test whether an Inno Setup metadata string is deterministic enough to expose directly
  .PARAMETER Value
    The metadata value
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The metadata value')]
    [AllowEmptyString()]
    [string]$Value
  )

  if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
  if ($Value -match '\{code:') { return $false }
  if ($Value -match '^\{[A-Za-z]+:[^}]+\}$') { return $false }
  return $true
}

function Assert-InnoCatalogLayout {
  <#
  .SYNOPSIS
    Prove that a catalog layout consumes the file and location records coherently.
  .PARAMETER Path
    Installer path used to read the second metadata block once.
  .PARAMETER HeaderBlockInfo
    Validated first metadata block and exact following-block offset.
  .PARAMETER Header
    Parsed setup-header counts and first possible record offset.
  .PARAMETER Layout
    Exact, ambiguous, or nearest-older descriptor under validation.
  #>
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$HeaderBlockInfo,
    [Parameter(Mandatory)][pscustomobject]$Header,
    [Parameter(Mandatory)][pscustomobject]$Layout
  )

  $FileCount = [int]$Header.Counts.NumFileEntries
  $LocationCount = [int]$Header.Counts.NumFileLocationEntries
  if (($FileCount -eq 0) -ne ($LocationCount -eq 0)) {
    throw 'The Inno catalog layout produced inconsistent file and location counts'
  }
  if ($FileCount -eq 0) { return }

  # A fallback must prove every file-entry boundary and every location index,
  # not just a plausible leading string/count prefix.
  $FileEntries = @(Get-InnoFileEntries -Bytes $HeaderBlockInfo.Bytes -Layout $Layout -Count $FileCount `
      -FileLocationCount $LocationCount -SearchOffset $Header.SearchOffset
  )
  $PostFileInfo = Get-InnoPostFileRecordInfo -Bytes $HeaderBlockInfo.Bytes -Layout $Layout -Counts $Header.Counts -FileEntries $FileEntries
  if (-not $PostFileInfo.IsResolved -or $PostFileInfo.EndOffset -gt $HeaderBlockInfo.Bytes.LongLength) {
    throw 'The Inno catalog layout did not consume the post-file metadata tables coherently'
  }

  $Stream = [IO.File]::OpenRead($Path)
  $Reader = [IO.BinaryReader]::new($Stream)
  try {
    $LocationBlock = Read-InnoMetadataBlock -Reader $Reader -Offset $HeaderBlockInfo.NextOffset -Layout $Layout
  } finally {
    $Reader.Dispose()
    $Stream.Dispose()
  }
  $ExpectedLength = [long]$LocationCount * $Layout.FileLocationEntrySize
  if ($LocationBlock.Bytes.LongLength -ne $ExpectedLength) {
    throw "The Inno catalog layout expected a $ExpectedLength-byte location table but found $($LocationBlock.Bytes.LongLength) bytes"
  }
  for ($Index = 0; $Index -lt $LocationCount; $Index++) {
    $null = Read-InnoFileLocation -Bytes $LocationBlock.Bytes -Count $LocationCount -Index $Index -Layout $Layout
  }
}

function Resolve-InnoParsedLayout {
  <#
  .SYNOPSIS
    Parse the setup header and structurally validate a future-version fallback.
  .DESCRIPTION
    Exact layouts and source-defined signature aliases take one metadata pass.
    A nearest-older future-version fallback must additionally validate its
    file-entry chain and complete location table before exposing metadata.
  .PARAMETER Path
    Resolved installer path.
  .PARAMETER OffsetTable
    Validated loader offset table.
  .PARAMETER Layout
    Initial catalog selection from the setup-data signature.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$OffsetTable,
    [Parameter(Mandatory)][pscustomobject]$Layout
  )

  $HeaderBlockInfo = Get-InnoHeaderBlockInfo -Path $Path -Offset0 $OffsetTable.Offset0 -Layout $Layout
  $HeaderData = Read-InnoHeaderData -Bytes $HeaderBlockInfo.Bytes -Layout $Layout
  $ExtractionHeader = Get-InnoExtractionHeader -Bytes $HeaderBlockInfo.Bytes -Layout $Layout
  if ($Layout.LayoutResolution -eq 'NearestOlderPendingValidation') {
    Assert-InnoCatalogLayout -Path $Path -HeaderBlockInfo $HeaderBlockInfo -Header $ExtractionHeader -Layout $Layout
    $Layout.LayoutResolution = 'ValidatedNearestOlder'
  }
  return [pscustomobject]@{
    Layout            = $Layout
    HeaderBlockInfo   = $HeaderBlockInfo
    HeaderValues      = $HeaderData.Values
    CompiledCodeBytes = $HeaderData.CompiledCodeBytes
    ExtractionHeader  = $ExtractionHeader
  }
}

