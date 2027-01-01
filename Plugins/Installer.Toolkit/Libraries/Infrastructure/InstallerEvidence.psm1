# SPDX-License-Identifier: MIT
Import-Module (Join-Path $PSScriptRoot 'InstallerDiagnostics.psm1') -Scope Local -ErrorAction Stop

# Condition projection and registry association evidence are shared parser mechanics.
# SPDX-License-Identifier: Apache-2.0

function Merge-InstallerConditionState {
  <#
  .SYNOPSIS
    Merge bounded True, False, and Unknown condition states.
  .PARAMETER State
    Child states to merge. Empty All and None groups are true; an empty Any group is false.
  .PARAMETER Operator
    All requires every child, Any requires one child, and None rejects every true child.
  #>
  [OutputType([string])]
  param (
    [AllowEmptyCollection()][ValidateSet('True', 'False', 'Unknown')][string[]]$State = @(),
    [Parameter(Mandatory)][ValidateSet('All', 'Any', 'None')][string]$Operator
  )

  switch ($Operator) {
    'All' {
      if ($State -contains 'False') { return 'False' }
      if ($State -contains 'Unknown') { return 'Unknown' }
      return 'True'
    }
    'Any' {
      if ($State -contains 'True') { return 'True' }
      if ($State -contains 'Unknown') { return 'Unknown' }
      return 'False'
    }
    'None' {
      if ($State -contains 'True') { return 'False' }
      if ($State -contains 'Unknown') { return 'Unknown' }
      return 'True'
    }
  }
}

function Resolve-InstallerBooleanExpression {
  <#
  .SYNOPSIS
    Evaluate a bounded Boolean expression using explicit three-valued identifier states.
  .DESCRIPTION
    Supports identifiers, true/false literals, !, &&, ||, and parentheses. Missing
    identifiers remain Unknown; this function never reads host registry, files, or platform
    state to fill missing evidence.
  .PARAMETER Expression
    The serialized Boolean expression.
  .PARAMETER IdentifierState
    Identifier-to-state dictionary. Values may be True/False/Unknown strings or objects with
    State and optional Reason/Reasons properties.
  .PARAMETER MaximumTokenCount
    Maximum number of lexical tokens accepted before evaluation is rejected.
  .PARAMETER MaximumDepth
    Maximum parenthesis and unary-negation recursion depth.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Expression,
    [Parameter(Mandatory)][System.Collections.IDictionary]$IdentifierState,
    [ValidateRange(1, 65536)][int]$MaximumTokenCount = 256,
    [ValidateRange(1, 1024)][int]$MaximumDepth = 32
  )

  $TokenMatches = [regex]::Matches($Expression, '\s*(?<Token>\&\&|\|\||!|\(|\)|[A-Za-z_][A-Za-z0-9_.:-]*)')
  $Tokens = [string[]]@($TokenMatches | ForEach-Object { $_.Groups['Token'].Value })
  $CompactExpression = [regex]::Replace($Expression, '\s+', '')
  if ($Tokens.Count -eq 0 -or ($Tokens -join '') -cne $CompactExpression -or $Tokens.Count -gt $MaximumTokenCount) {
    return [pscustomobject][ordered]@{
      State              = 'Unknown'
      Identifiers        = [string[]]@()
      UnknownIdentifiers = [string[]]@()
      Reasons            = [string[]]@("The Boolean expression contains unsupported syntax or exceeds the $MaximumTokenCount-token limit.")
    }
  }

  $Parser = [pscustomobject]@{ Index = 0; Depth = 0 }
  $Reasons = [Collections.Generic.List[string]]::new()
  $Identifiers = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $UnknownIdentifiers = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

  # Resolve dictionary keys explicitly because callers may provide case-sensitive dictionaries.
  $GetIdentifierValue = {
    param([string]$Name)
    foreach ($Key in $IdentifierState.Keys) {
      if ([string]$Key -ieq $Name) { return [pscustomobject]@{ Found = $true; Value = $IdentifierState[$Key] } }
    }
    return [pscustomobject]@{ Found = $false; Value = $null }
  }

  $ParseOr = $null
  $ParsePrimary = {
    $Parser.Depth++
    if ($Parser.Depth -gt $MaximumDepth) { throw "The Boolean expression exceeds the $MaximumDepth-level parser limit." }
    try {
      if ($Parser.Index -ge $Tokens.Count) { throw 'The Boolean expression ended unexpectedly.' }
      $Token = $Tokens[$Parser.Index++]
      if ($Token -eq '(') {
        $State = & $ParseOr
        if ($Parser.Index -ge $Tokens.Count -or $Tokens[$Parser.Index++] -ne ')') { throw 'The Boolean expression has an unmatched opening parenthesis.' }
        return $State
      }
      if ($Token -in @(')', '&&', '||')) { throw "Unexpected token '$Token' in the Boolean expression." }
      if ($Token -ieq 'true') { return 'True' }
      if ($Token -ieq 'false') { return 'False' }

      $null = $Identifiers.Add($Token)
      $Resolved = & $GetIdentifierValue $Token
      if (-not $Resolved.Found) {
        $null = $UnknownIdentifiers.Add($Token)
        $Reasons.Add("Identifier '$Token' has no static state.")
        return 'Unknown'
      }
      $Value = $Resolved.Value
      $State = if ($Value -is [string]) { [string]$Value } elseif ($Value.PSObject.Properties['State']) { [string]$Value.State } else { 'Unknown' }
      if ($State -notin @('True', 'False', 'Unknown')) {
        $Reasons.Add("Identifier '$Token' has unsupported state '$State'.")
        $State = 'Unknown'
      }
      foreach ($Reason in @($Value.PSObject.Properties['Reasons'] ? $Value.Reasons : $Value.PSObject.Properties['Reason'] ? $Value.Reason : @())) {
        if (-not [string]::IsNullOrWhiteSpace([string]$Reason)) { $Reasons.Add([string]$Reason) }
      }
      if ($State -eq 'Unknown') { $null = $UnknownIdentifiers.Add($Token) }
      return $State
    } finally {
      $Parser.Depth--
    }
  }
  $ParseNot = {
    if ($Parser.Index -lt $Tokens.Count -and $Tokens[$Parser.Index] -eq '!') {
      $Parser.Index++
      $Parser.Depth++
      if ($Parser.Depth -gt $MaximumDepth) { throw "The Boolean expression exceeds the $MaximumDepth-level parser limit." }
      try {
        $State = & $ParseNot
      } finally {
        $Parser.Depth--
      }
      return $State -eq 'True' ? 'False' : ($State -eq 'False' ? 'True' : 'Unknown')
    }
    return & $ParsePrimary
  }
  $ParseAnd = {
    $State = & $ParseNot
    while ($Parser.Index -lt $Tokens.Count -and $Tokens[$Parser.Index] -eq '&&') {
      $Parser.Index++
      $State = Merge-InstallerConditionState -State @($State, (& $ParseNot)) -Operator All
    }
    return $State
  }
  $ParseOr = {
    $State = & $ParseAnd
    while ($Parser.Index -lt $Tokens.Count -and $Tokens[$Parser.Index] -eq '||') {
      $Parser.Index++
      $State = Merge-InstallerConditionState -State @($State, (& $ParseAnd)) -Operator Any
    }
    return $State
  }

  try {
    $State = & $ParseOr
    if ($Parser.Index -ne $Tokens.Count) { throw "Unexpected token '$($Tokens[$Parser.Index])' in the Boolean expression." }
  } catch {
    $State = 'Unknown'
    $Reasons.Add($_.Exception.Message)
  }
  return [pscustomobject][ordered]@{
    State              = $State
    Identifiers        = [string[]]@($Identifiers | Sort-Object)
    UnknownIdentifiers = [string[]]@($UnknownIdentifiers | Sort-Object)
    Reasons            = [string[]]@($Reasons | Select-Object -Unique)
  }
}

# SPDX-License-Identifier: MIT
# Static Windows protocol and file-extension association helpers. These
# functions interpret explicit registry writes only; they never query or modify
# the local registry and never infer associations from arbitrary strings.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

function ConvertTo-InstallerClassRegistryWrite {
  <#
  .SYNOPSIS
    Normalize an explicit registry write beneath Windows Classes roots
  .PARAMETER RegistryWrite
    Static registry-write evidence containing Root, Key, Name, Value, and Type fields; the input object is not modified.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][psobject]$RegistryWrite)

  $Root = [string]$RegistryWrite.Root
  $Key = [string]$RegistryWrite.Key
  if ($Key -match '^(?<Root>HKEY_CLASSES_ROOT|HKCR|HKEY_LOCAL_MACHINE|HKLM|HKEY_CURRENT_USER|HKCU)\\?(?<Key>.*)$') {
    $Root = $Matches.Root
    $Key = $Matches.Key
  }
  $NormalizedRoot = switch -Regex ($Root) {
    '^(HKEY_CLASSES_ROOT|HKCR|0)$' { 'HKCR'; break }
    '^(HKEY_CURRENT_USER|HKCU|1)$' { 'HKCU'; break }
    '^(HKEY_LOCAL_MACHINE|HKLM|2)$' { 'HKLM'; break }
    default { return $null }
  }

  $RelativeKey = if ($NormalizedRoot -eq 'HKCR') {
    $Key -replace '^(?i:Software\\Classes\\?)', ''
  } elseif ($Key -match '^(?i:Software\\Classes\\)(?<Key>.+)$') {
    $Matches.Key
  } else {
    return $null
  }
  $RelativeKey = $RelativeKey.Trim('\\')
  if ([string]::IsNullOrWhiteSpace($RelativeKey)) { return $null }

  [pscustomobject]@{
    Root        = $NormalizedRoot
    RelativeKey = $RelativeKey
    Name        = $RegistryWrite.Name
    Value       = if ($RegistryWrite.PSObject.Properties['Value']) { $RegistryWrite.Value } elseif ($RegistryWrite.PSObject.Properties['Data']) { $RegistryWrite.Data } else { $null }
    Type        = $RegistryWrite.Type
    Source      = $RegistryWrite
  }
}

function Test-InstallerDefaultRegistryValueName {
  <#
  .SYNOPSIS
    Test whether a registry-write name denotes the key's default value.
  .PARAMETER Name
    Registry value name. Null, empty, `(Default)`, `@`, and `*` are treated as the default value.
  #>
  [OutputType([bool])]
  param([AllowNull()][object]$Name)
  return $null -eq $Name -or [string]::IsNullOrWhiteSpace([string]$Name) -or [string]$Name -in @('(Default)', '@', '*')
}

function Get-InstallerClassDefaultValue {
  <#
  .SYNOPSIS
    Read the last explicit default-value write for one normalized Classes key.
  .PARAMETER Defaults
    Last default value for each normalized root and case-insensitive Classes key.
  .PARAMETER Root
    Normalized HKCR, HKCU, or HKLM root to match.
  .PARAMETER RelativeKey
    Path relative to the selected Classes root.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][hashtable]$Defaults,
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$RelativeKey
  )
  $Value = $null
  if (-not $Defaults[$Root].TryGetValue($RelativeKey, [ref]$Value) -or $null -eq $Value) { return $null }
  $Text = [string]$Value
  if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
  return $Text
}

function Get-InstallerRegistryAssociationInfo {
  <#
  .SYNOPSIS
    Extract protocol and file-extension associations from explicit registry writes
  .DESCRIPTION
    Supports HKCR and HKLM/HKCU Software\Classes writes. Protocols require an
    explicit URL Protocol value. File extensions are resolved from their default
    ProgID and OpenWithProgids values, or from a command written directly below
    the extension key, with optional open-command and icon data.
  .PARAMETER RegistryWrite
    Objects with Root, Key, Name, Value, and optional Type properties.
  #>
  [OutputType([pscustomobject])]
  param ([AllowNull()][object[]]$RegistryWrite)

  $ClassWrites = @($RegistryWrite | ForEach-Object {
      if ($null -ne $_) { ConvertTo-InstallerClassRegistryWrite -RegistryWrite $_ }
    } | Where-Object { $_ })
  # Match PowerShell -ieq and retain even a final null or blank default. Keep
  # the original rows for ordered evidence and competing registrations.
  $Defaults = @{}
  $NamedValues = @{}
  foreach ($Root in 'HKCR', 'HKLM', 'HKCU') {
    $Defaults[$Root] = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::InvariantCultureIgnoreCase)
    $NamedValues[$Root] = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::InvariantCultureIgnoreCase)
  }
  $ExtensionEvidence = @{}
  foreach ($Write in $ClassWrites) {
    if (Test-InstallerDefaultRegistryValueName -Name $Write.Name) {
      $Defaults[$Write.Root][$Write.RelativeKey] = $Write.Value
    } else {
      $Names = $null
      if (-not $NamedValues[$Write.Root].TryGetValue($Write.RelativeKey, [ref]$Names)) {
        $Names = [Collections.Generic.List[string]]::new()
        $NamedValues[$Write.Root].Add($Write.RelativeKey, $Names)
      }
      $Names.Add([string]$Write.Name)
    }

    if ($Write.RelativeKey[0] -cne '.') { continue }
    $Boundary = $Write.RelativeKey.IndexOf('\')
    $FirstKey = if ($Boundary -lt 0) { $Write.RelativeKey } else { $Write.RelativeKey.Substring(0, $Boundary) }
    # Regex $ can also match before a final LF. Broaden the bucket, then
    # apply the exact regex to the original key when collecting evidence.
    $FirstKey = $FirstKey.TrimEnd([char]10)
    $BucketKey = "$($Write.Root)\$($FirstKey.Length)"
    $Bucket = $ExtensionEvidence[$BucketKey]
    if ($null -eq $Bucket) {
      $Bucket = @{
        Writes    = [Collections.Generic.List[object]]::new()
        ByKey     = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::OrdinalIgnoreCase)
        UseLength = $false
      }
      $ExtensionEvidence[$BucketKey] = $Bucket
    }
    $Bucket.Writes.Add($Write)
    # Regex case folding is culture-sensitive. Non-ASCII keys use the
    # ordered length bucket so no regex match is lost to ordinal comparison.
    if ($FirstKey -cmatch '[^\x00-\x7F]') {
      $Bucket.UseLength = $true
      $Bucket.ByKey = $null
    }
    if (-not $Bucket.UseLength) {
      $MatchesByKey = $null
      if (-not $Bucket.ByKey.TryGetValue($FirstKey, [ref]$MatchesByKey)) {
        $MatchesByKey = [Collections.Generic.List[object]]::new()
        $Bucket.ByKey.Add($FirstKey, $MatchesByKey)
      }
      $MatchesByKey.Add($Write)
    }
  }
  $Warnings = [System.Collections.Generic.List[string]]::new()
  $ProtocolAssociations = [System.Collections.Generic.List[object]]::new()
  $FileExtensionAssociations = [System.Collections.Generic.List[object]]::new()
  $SeenProtocols = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $SeenExtensions = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

  foreach ($Write in @($ClassWrites | Where-Object {
        $_.RelativeKey.IndexOf('\') -lt 0 -and [string]$_.Name -ieq 'URL Protocol'
      })) {
    $Protocol = $Write.RelativeKey.Trim()
    if ($Protocol -notmatch '^[A-Za-z][A-Za-z0-9+.-]{0,254}$') {
      $Warnings.Add("Ignored non-literal protocol key '$Protocol'.")
      continue
    }
    $Identity = "$($Write.Root)`0$Protocol"
    if (-not $SeenProtocols.Add($Identity)) { continue }
    $Command = Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Write.Root -RelativeKey "$Protocol\shell\open\command"
    if ([string]::IsNullOrWhiteSpace($Command)) { $Warnings.Add("Protocol '$Protocol' has URL Protocol evidence but no literal open command.") }
    $ProtocolAssociations.Add([pscustomobject]@{
        Protocol    = $Protocol.ToLowerInvariant()
        Root        = $Write.Root
        Description = Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Write.Root -RelativeKey $Protocol
        Command     = $Command
        DefaultIcon = Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Write.Root -RelativeKey "$Protocol\DefaultIcon"
        Evidence    = @($Write.Source)
      })
  }

  $ExtensionKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Write in $ClassWrites) {
    if ($Write.RelativeKey -match '^(?<Extension>\.[^\\]+)(?:\\OpenWithProgids)?$') {
      $null = $ExtensionKeys.Add("$($Write.Root)`0$($Matches.Extension)")
    }
  }
  foreach ($Identity in $ExtensionKeys) {
    $Parts = $Identity -split [char]0, 2
    $Root = $Parts[0]
    $Extension = $Parts[1]
    if ($Extension -notmatch '^\.[A-Za-z0-9][A-Za-z0-9._+-]{0,254}$') {
      $Warnings.Add("Ignored non-literal file extension key '$Extension'.")
      continue
    }
    if (-not $SeenExtensions.Add($Identity)) { continue }
    $ProgIds = [System.Collections.Generic.List[string]]::new()
    $DefaultProgId = Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Root -RelativeKey $Extension
    if ($DefaultProgId) { $ProgIds.Add($DefaultProgId) }
    $Names = $null
    if ($NamedValues[$Root].TryGetValue("$Extension\OpenWithProgids", [ref]$Names)) {
      foreach ($ProgId in $Names) {
        if (-not $ProgIds.Contains($ProgId)) { $ProgIds.Add($ProgId) }
      }
    }
    $PrimaryProgId = if ($ProgIds.Count) { $ProgIds[0] }
    # Some installers register verbs directly below .ext instead of creating a separate ProgID.
    # Preserve that valid shell association and warn only when neither registration form is complete.
    $DirectCommand = Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Root -RelativeKey "$Extension\shell\open\command"
    $DirectIcon = Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Root -RelativeKey "$Extension\DefaultIcon"
    if (-not $PrimaryProgId -and -not $DirectCommand) {
      $Warnings.Add("File extension '$Extension' has neither a literal ProgID nor a direct open command.")
    }
    $FirstKey = $Extension.TrimEnd([char]10)
    $Bucket = $ExtensionEvidence["$Root\$($FirstKey.Length)"]
    $Candidates = $null
    if ($Bucket.UseLength) {
      $Candidates = $Bucket.Writes
    } else {
      $null = $Bucket.ByKey.TryGetValue($FirstKey, [ref]$Candidates)
    }
    $EvidencePattern = [regex]::new("^(?i:$([regex]::Escape($Extension)))(?:\\|$)")
    $FileExtensionAssociations.Add([pscustomobject]@{
        FileExtension = $Extension.TrimStart('.').ToLowerInvariant()
        Extension     = $Extension.ToLowerInvariant()
        Root          = $Root
        DefaultProgId = $DefaultProgId
        ProgIds       = @($ProgIds)
        Description   = if ($PrimaryProgId) { Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Root -RelativeKey $PrimaryProgId } else { $null }
        Command       = if ($PrimaryProgId) { Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Root -RelativeKey "$PrimaryProgId\shell\open\command" } else { $DirectCommand }
        DefaultIcon   = if ($PrimaryProgId) { Get-InstallerClassDefaultValue -Defaults $Defaults -Root $Root -RelativeKey "$PrimaryProgId\DefaultIcon" } else { $DirectIcon }
        Evidence      = @(foreach ($Candidate in $Candidates) {
            if ($EvidencePattern.IsMatch($Candidate.RelativeKey)) { $Candidate.Source }
          })
      })
  }

  [pscustomobject]@{
    Protocols                 = @($ProtocolAssociations | Select-Object -ExpandProperty Protocol -Unique | Sort-Object)
    FileExtensions            = @($FileExtensionAssociations | Select-Object -ExpandProperty FileExtension -Unique | Sort-Object)
    ProtocolAssociations      = @($ProtocolAssociations)
    FileExtensionAssociations = @($FileExtensionAssociations)
    RegistryWrites            = @($ClassWrites | ForEach-Object Source)
    Diagnostics               = @(Merge-InstallerDiagnostics -Diagnostic @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings) -Source 'InstallerEvidence' -Kind Incomplete -Areas Metadata))
  }
}

function Get-InstallerArpEvidence {
  <#
  .SYNOPSIS
    Normalize static Uninstall registry writes into structured Apps & Features evidence.
  .DESCRIPTION
    Groups explicit registry writes by normalized hive (HKLM/HKCU), registry view
    (recognizing WOW6432Node as 32-bit), and Uninstall subkey (GUID or non-GUID).
    Classifies entries hidden by SystemComponent, ParentKeyName, or missing DisplayName,
    and reports dual-hive ambiguity when the same ProductCode appears visible in both
    HKLM and HKCU. Strictly emits static evidence without reading the host registry or
    making manifest-mutation decisions.
  .PARAMETER RegistryWrite
    Static registry-write evidence objects containing Root/Hive, Key, Name, Value/Data,
    and optional View/RegistryView properties.
  .PARAMETER DefaultInstallerType
    InstallerType recorded on projected ManifestEntry objects (defaults to 'exe').
  .PARAMETER Source
    Diagnostic source label for any emitted ambiguity diagnostics.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [AllowNull()][object[]]$RegistryWrite,
    [string]$DefaultInstallerType = 'exe',
    [string]$Source = 'InstallerEvidence'
  )

  $GetField = {
    param($Record, [string]$FieldName)
    if ($Record -is [Collections.IDictionary]) {
      foreach ($Key in $Record.Keys) {
        if ([string]$Key -ieq $FieldName) { return $Record[$Key] }
      }
      return $null
    }
    $Prop = $Record.PSObject.Properties[$FieldName]
    if ($null -ne $Prop) { return $Prop.Value }
    return $null
  }
  $HasField = {
    param($Record, [string]$FieldName)
    if ($Record -is [Collections.IDictionary]) {
      foreach ($Key in $Record.Keys) {
        if ([string]$Key -ieq $FieldName) { return $true }
      }
      return $false
    }
    return $null -ne $Record.PSObject.Properties[$FieldName]
  }

  $GroupedWrites = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Write in @($RegistryWrite)) {
    if ($null -eq $Write) { continue }
    $RawRootVal = & $GetField $Write 'Root'
    $RawHiveVal = & $GetField $Write 'Hive'
    $RawRoot = if (-not [string]::IsNullOrWhiteSpace([string]$RawRootVal)) {
      [string]$RawRootVal
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$RawHiveVal)) {
      [string]$RawHiveVal
    } else {
      ''
    }
    $RawKeyVal = & $GetField $Write 'Key'
    $RawKey = if ($null -ne $RawKeyVal) { [string]$RawKeyVal } else { '' }
    if ($RawKey -match '^(?<Root>HKEY_LOCAL_MACHINE|HKLM|HKEY_CURRENT_USER|HKCU|HKEY_AUTO|SHCTX)\\?(?<Key>.*)$') {
      if ([string]::IsNullOrWhiteSpace($RawRoot)) { $RawRoot = $Matches.Root }
      $RawKey = $Matches.Key
    }
    $NormalizedRoot = switch -Regex ($RawRoot.Trim()) {
      '^(?i:HKEY_CURRENT_USER|HKCU|1)$' { 'HKCU'; break }
      '^(?i:HKEY_LOCAL_MACHINE|HKLM|2)$' { 'HKLM'; break }
      '^(?i:SHCTX|HKEY_AUTO|AUTO)$' { 'SHCTX'; break }
      default { $null }
    }
    if ($null -eq $NormalizedRoot) { continue }

    $TrimmedKey = $RawKey.Trim('\')
    if ($TrimmedKey -notmatch '^(?i:Software\\(?<Wow>WOW6432Node\\)?Microsoft\\Windows\\CurrentVersion\\Uninstall\\)(?<ProductCode>[^\\]+)$') {
      continue
    }
    $ProductCode = $Matches.ProductCode
    $RawRegistryView = & $GetField $Write 'RegistryView'
    $RawView = & $GetField $Write 'View'
    $ExplicitView = if (-not [string]::IsNullOrWhiteSpace([string]$RawRegistryView)) {
      [string]$RawRegistryView
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$RawView)) {
      [string]$RawView
    } else {
      $null
    }
    $IsWow64 = -not [string]::IsNullOrEmpty($Matches.Wow)
    $View = if ($IsWow64) {
      '32-bit'
    } elseif (-not [string]::IsNullOrWhiteSpace($ExplicitView)) {
      $ExplicitView
    } else {
      'default'
    }
    $GroupKey = "$NormalizedRoot`0$View`0$ProductCode"
    if (-not $GroupedWrites.Contains($GroupKey)) {
      $GroupedWrites.Add($GroupKey, [pscustomobject]@{
          Root         = $NormalizedRoot
          View         = $View
          ExplicitView = $ExplicitView
          IsWow64      = $IsWow64
          ProductCode  = $ProductCode
          Key          = $TrimmedKey
          Writes       = [Collections.Generic.List[object]]::new()
        })
    }
    $GroupedWrites[$GroupKey].Writes.Add($Write)
  }

  $Entries = [Collections.Generic.List[object]]::new()
  $VisibleEntries = [Collections.Generic.List[object]]::new()
  $HiddenEntries = [Collections.Generic.List[object]]::new()
  $VisibleHivesByCode = [Collections.Generic.Dictionary[string, Collections.Generic.HashSet[string]]]::new([StringComparer]::OrdinalIgnoreCase)

  foreach ($Group in $GroupedWrites.Values) {
    $Values = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Write in $Group.Writes) {
      $NameVal = & $GetField $Write 'Name'
      $Name = if ($null -ne $NameVal) { [string]$NameVal } else { '' }
      if ([string]::IsNullOrWhiteSpace($Name)) { continue }
      $Value = if (& $HasField $Write 'Value') {
        & $GetField $Write 'Value'
      } elseif (& $HasField $Write 'Data') {
        & $GetField $Write 'Data'
      } else {
        $null
      }
      $Values[$Name] = $Value
    }

    $HasSystemComponent = $false
    if ($Values.ContainsKey('SystemComponent')) {
      $RawSystemComponent = ([string]$Values['SystemComponent']).Trim()
      if ($RawSystemComponent.StartsWith('#', [StringComparison]::Ordinal)) {
        $RawSystemComponent = $RawSystemComponent.Substring(1).Trim()
      }
      [long]$SystemComponentNum = 0
      if ($RawSystemComponent -match '^(?i)0x([0-9a-f]+)$') {
        $HasSystemComponent = [long]::TryParse($Matches[1], [Globalization.NumberStyles]::AllowHexSpecifier, [Globalization.CultureInfo]::InvariantCulture, [ref]$SystemComponentNum) -and $SystemComponentNum -ne 0
      } elseif ([long]::TryParse($RawSystemComponent, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$SystemComponentNum)) {
        $HasSystemComponent = $SystemComponentNum -ne 0
      }
    }
    $ParentKeyName = if ($Values.ContainsKey('ParentKeyName') -and -not [string]::IsNullOrWhiteSpace([string]$Values['ParentKeyName'])) {
      [string]$Values['ParentKeyName']
    } else {
      $null
    }
    $DisplayName = if ($Values.ContainsKey('DisplayName') -and -not [string]::IsNullOrWhiteSpace([string]$Values['DisplayName'])) {
      [string]$Values['DisplayName']
    } else {
      $null
    }
    $HiddenReason = if ($HasSystemComponent) {
      'SystemComponent'
    } elseif ($null -ne $ParentKeyName) {
      'ParentKeyName'
    } elseif ($null -eq $DisplayName) {
      'MissingDisplayName'
    } else {
      $null
    }
    $IsVisible = $null -eq $HiddenReason

    $ManifestOrdered = [ordered]@{ ProductCode = $Group.ProductCode }
    if (-not [string]::IsNullOrWhiteSpace($DefaultInstallerType)) {
      $ManifestOrdered['InstallerType'] = $DefaultInstallerType
    }
    foreach ($Field in 'DisplayName', 'DisplayVersion', 'Publisher') {
      if ($Values.ContainsKey($Field) -and -not [string]::IsNullOrWhiteSpace([string]$Values[$Field])) {
        $ManifestOrdered[$Field] = [string]$Values[$Field]
      }
    }

    $Record = [pscustomobject][ordered]@{
      ProductCode          = $Group.ProductCode
      Root                 = $Group.Root
      View                 = $Group.View
      RegistryView         = if ($Group.IsWow64) { '32-bit' } else { $Group.ExplicitView }
      Scope                = if ($Group.Root -ceq 'HKLM') { 'machine' } elseif ($Group.Root -ceq 'HKCU') { 'user' } else { $null }
      Key                  = $Group.Key
      DisplayName          = $DisplayName
      DisplayVersion       = if ($Values.ContainsKey('DisplayVersion') -and -not [string]::IsNullOrWhiteSpace([string]$Values['DisplayVersion'])) { [string]$Values['DisplayVersion'] } else { $null }
      Publisher            = if ($Values.ContainsKey('Publisher') -and -not [string]::IsNullOrWhiteSpace([string]$Values['Publisher'])) { [string]$Values['Publisher'] } else { $null }
      InstallLocation      = if ($Values.ContainsKey('InstallLocation') -and -not [string]::IsNullOrWhiteSpace([string]$Values['InstallLocation'])) { [string]$Values['InstallLocation'] } else { $null }
      UninstallString      = if ($Values.ContainsKey('UninstallString') -and -not [string]::IsNullOrWhiteSpace([string]$Values['UninstallString'])) { [string]$Values['UninstallString'] } else { $null }
      QuietUninstallString = if ($Values.ContainsKey('QuietUninstallString') -and -not [string]::IsNullOrWhiteSpace([string]$Values['QuietUninstallString'])) { [string]$Values['QuietUninstallString'] } else { $null }
      DisplayIcon          = if ($Values.ContainsKey('DisplayIcon') -and -not [string]::IsNullOrWhiteSpace([string]$Values['DisplayIcon'])) { [string]$Values['DisplayIcon'] } else { $null }
      SystemComponent      = $HasSystemComponent
      ParentKeyName        = $ParentKeyName
      IsVisible            = $IsVisible
      HiddenReason         = $HiddenReason
      ManifestEntry        = [pscustomobject]$ManifestOrdered
      Values               = $Values
      RegistryWrites       = @($Group.Writes.ToArray())
    }
    $Entries.Add($Record)
    if ($IsVisible) {
      $VisibleEntries.Add($Record)
      if ($Group.Root -in 'HKLM', 'HKCU') {
        $Hives = $null
        if (-not $VisibleHivesByCode.TryGetValue($Group.ProductCode, [ref]$Hives)) {
          $Hives = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          $VisibleHivesByCode.Add($Group.ProductCode, $Hives)
        }
        $null = $Hives.Add($Group.Root)
      }
    } else {
      $HiddenEntries.Add($Record)
    }
  }

  $Diagnostics = [Collections.Generic.List[object]]::new()
  $ConflictCodes = [Collections.Generic.List[string]]::new()
  foreach ($Pair in $VisibleHivesByCode.GetEnumerator()) {
    if ($Pair.Value.Count -gt 1) {
      $ConflictCodes.Add($Pair.Key)
      $Diagnostics.Add((New-InstallerDiagnostic `
            -Id 'InstallerEvidence.Arp.DualHiveAmbiguity' `
            -Source $Source `
            -Message "Visible Uninstall entry '$($Pair.Key)' is written to both HKLM and HKCU; scope and ARP provenance remain ambiguous without runtime evidence." `
            -Kind Ambiguous `
            -Areas Metadata `
            -AffectedFields @('Scope', 'AppsAndFeaturesEntries') `
            -Evidence ([ordered]@{ ProductCode = $Pair.Key; Hives = @($Pair.Value | Sort-Object) })))
    }
  }

  $ProductCodes = [Collections.Generic.List[string]]::new()
  $SeenCodes = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Entry in $VisibleEntries) {
    if ($SeenCodes.Add($Entry.ProductCode)) { $ProductCodes.Add($Entry.ProductCode) }
  }

  [pscustomobject][ordered]@{
    Entries               = @($Entries.ToArray())
    VisibleEntries        = @($VisibleEntries.ToArray())
    HiddenEntries         = @($HiddenEntries.ToArray())
    ProductCodes          = [string[]]$ProductCodes.ToArray()
    HasDualHiveConflict   = $ConflictCodes.Count -gt 0
    DualHiveProductCodes  = [string[]]$ConflictCodes.ToArray()
    Diagnostics           = @(Merge-InstallerDiagnostics -Diagnostic @($Diagnostics.ToArray()))
  }
}

function New-InstallerArpEntry {
  <#
  .SYNOPSIS
    Construct a canonical, family-agnostic Apps & Features entry record.
  .PARAMETER ProductCode
    Visible Apps & Features uninstall key / ProductCode.
  .PARAMETER NativeProductCode
    Optional native installer ProductCode when distinct from the visible ARP key (for provenance).
  .PARAMETER UpgradeCode
    Evidenced UpgradeCode for the selected product identity.
  .PARAMETER DisplayName
    Visible ARP DisplayName.
  .PARAMETER DisplayVersion
    Visible ARP DisplayVersion.
  .PARAMETER DisplayVersionSource
    Provenance of DisplayVersion ('Arp', 'PropertyTable', 'PEFallback', 'PackageMetadata', 'Unknown').
  .PARAMETER Publisher
    Visible ARP Publisher.
  .PARAMETER InstallerType
    Actual technology of the visible ARP entry (for example 'msi', 'wix', 'exe', 'inno', 'nullsoft', 'burn').
  .PARAMETER Hive
    Optional registry hive ('HKLM', 'HKCU', etc.).
  .PARAMETER RegistryView
    Optional registry view ('64-bit', '32-bit', 'default').
  .PARAMETER Scope
    Optional install scope ('user', 'machine').
  .PARAMETER VariantKey
    Optional variant identifier for mutually exclusive variants (such as LCID or locale).
  .PARAMETER IsVisible
    Whether this ARP entry is visible in Apps & Features.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory value object with no external side effects.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [AllowNull()][AllowEmptyString()][string]$ProductCode,
    [AllowNull()][AllowEmptyString()][string]$NativeProductCode,
    [AllowNull()][AllowEmptyString()][string]$UpgradeCode,
    [AllowNull()][AllowEmptyString()][string]$DisplayName,
    [AllowNull()][AllowEmptyString()][string]$DisplayVersion,
    [ValidateSet('Arp', 'PropertyTable', 'PEFallback', 'PackageMetadata', 'Unknown')]
    [string]$DisplayVersionSource = 'Arp',
    [AllowNull()][AllowEmptyString()][string]$Publisher,
    [AllowNull()][AllowEmptyString()][string]$InstallerType,
    [AllowNull()][AllowEmptyString()][string]$Hive,
    [AllowNull()][AllowEmptyString()][string]$RegistryView,
    [AllowNull()][AllowEmptyString()][string]$Scope,
    [AllowNull()][AllowEmptyString()][string]$VariantKey,
    [bool]$IsVisible = $true
  )

  $Normalize = {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { $null } else { $Value.Trim() }
  }
  $NormType = & $Normalize $InstallerType
  if ($null -ne $NormType) { $NormType = $NormType.ToLowerInvariant() }
  $NormScope = & $Normalize $Scope
  if ($null -ne $NormScope) { $NormScope = $NormScope.ToLowerInvariant() }

  [pscustomobject][ordered]@{
    PSTypeName           = 'Dumplings.Installer.ArpEntry'
    ProductCode          = & $Normalize $ProductCode
    NativeProductCode    = & $Normalize $NativeProductCode
    UpgradeCode          = & $Normalize $UpgradeCode
    DisplayName          = & $Normalize $DisplayName
    DisplayVersion       = & $Normalize $DisplayVersion
    DisplayVersionSource = $DisplayVersionSource
    Publisher            = & $Normalize $Publisher
    InstallerType        = $NormType
    Hive                 = & $Normalize $Hive
    RegistryView         = & $Normalize $RegistryView
    Scope                = $NormScope
    VariantKey           = & $Normalize $VariantKey
    IsVisible            = $IsVisible
  }
}

function New-InstallerArpProfile {
  <#
  .SYNOPSIS
    Construct a canonical, family-agnostic ARP profile for an installer inspection result.
  .PARAMETER State
    Visibility conclusion for the selected installer slice: Present, None, Hidden, or Unknown.
  .PARAMETER IdentityMode
    ProductCode stability/variant mode: Single, RandomPerInstall, MultiVariant, or Unknown.
  .PARAMETER OwnerKind
    Ownership of the evidenced ARP entry: Product, NestedPayload, or Unknown.
  .PARAMETER Source
    Parser or component name that established this ARP profile.
  .PARAMETER Entries
    Canonical ArpEntry objects describing the visible product-owned ARP entries.
  .PARAMETER UnresolvedFields
    ARP field names whose values could not be statically resolved.
  .PARAMETER Evidence
    Optional structured provenance metadata.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory value object with no external side effects.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [ValidateSet('Present', 'None', 'Hidden', 'Unknown')]
    [string]$State,

    [ValidateSet('Single', 'RandomPerInstall', 'MultiVariant', 'Unknown')]
    [string]$IdentityMode,

    [ValidateSet('Product', 'NestedPayload', 'Unknown')]
    [string]$OwnerKind,

    [AllowNull()][AllowEmptyString()][string]$Source,

    [AllowNull()][AllowEmptyCollection()][object[]]$Entries = @(),

    [AllowNull()][AllowEmptyCollection()][string[]]$UnresolvedFields = @(),

    [AllowNull()]$Evidence
  )

  if (-not $PSBoundParameters.ContainsKey('IdentityMode') -or [string]::IsNullOrWhiteSpace($IdentityMode)) {
    $IdentityMode = if ($State -ceq 'Present') { 'Single' } else { 'Unknown' }
  }
  if (-not $PSBoundParameters.ContainsKey('OwnerKind') -or [string]::IsNullOrWhiteSpace($OwnerKind)) {
    $OwnerKind = if ($State -ceq 'Present') { 'Product' } else { 'Unknown' }
  }

  $NormalizedEntries = [Collections.Generic.List[object]]::new()
  foreach ($Item in @($Entries)) {
    if ($null -eq $Item) { continue }
    if ($Item.PSObject.TypeNames -contains 'Dumplings.Installer.ArpEntry') {
      $NormalizedEntries.Add($Item)
    } elseif ($Item -is [Collections.IDictionary]) {
      $EntryArgs = @{}
      foreach ($Key in @('ProductCode', 'NativeProductCode', 'UpgradeCode', 'DisplayName', 'DisplayVersion', 'DisplayVersionSource', 'Publisher', 'InstallerType', 'Hive', 'RegistryView', 'Scope', 'VariantKey', 'IsVisible')) {
        if ($Item.Contains($Key) -and $null -ne $Item[$Key]) { $EntryArgs[$Key] = $Item[$Key] }
      }
      $NormalizedEntries.Add((New-InstallerArpEntry @EntryArgs))
    } else {
      $EntryArgs = @{}
      foreach ($Key in @('ProductCode', 'NativeProductCode', 'UpgradeCode', 'DisplayName', 'DisplayVersion', 'DisplayVersionSource', 'Publisher', 'InstallerType', 'Hive', 'RegistryView', 'Scope', 'VariantKey', 'IsVisible')) {
        $Prop = $Item.PSObject.Properties[$Key]
        if ($null -ne $Prop -and $null -ne $Prop.Value) { $EntryArgs[$Key] = $Prop.Value }
      }
      $NormalizedEntries.Add((New-InstallerArpEntry @EntryArgs))
    }
  }

  $UnresolvedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $UnresolvedList = [Collections.Generic.List[string]]::new()
  foreach ($Field in @($UnresolvedFields)) {
    $Trimmed = [string]$Field
    if (-not [string]::IsNullOrWhiteSpace($Trimmed) -and $UnresolvedSet.Add($Trimmed.Trim())) {
      $UnresolvedList.Add($Trimmed.Trim())
    }
  }

  [pscustomobject][ordered]@{
    PSTypeName       = 'Dumplings.Installer.ArpProfile'
    ContractVersion  = 1
    State            = $State
    IdentityMode     = $IdentityMode
    OwnerKind        = $OwnerKind
    Source           = if ([string]::IsNullOrWhiteSpace($Source)) { $null } else { $Source.Trim() }
    Entries          = [object[]]@($NormalizedEntries.ToArray())
    UnresolvedFields = [string[]]@($UnresolvedList.ToArray())
    Evidence         = $Evidence
  }
}

function Test-InstallerArpProfile {
  <#
  .SYNOPSIS
    Validate whether an object satisfies the ContractVersion 1 ArpProfile contract.
  .PARAMETER InputObject
    Object to validate.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([AllowNull()]$InputObject)

  if ($null -eq $InputObject) { return $false }
  $Props = $InputObject.PSObject.Properties
  if (-not $Props['ContractVersion'] -or $Props['ContractVersion'].Value -ne 1) { return $false }
  if (-not $Props['State'] -or [string]$Props['State'].Value -cnotin @('Present', 'None', 'Hidden', 'Unknown')) { return $false }
  if (-not $Props['IdentityMode'] -or [string]$Props['IdentityMode'].Value -cnotin @('Single', 'RandomPerInstall', 'MultiVariant', 'Unknown')) { return $false }
  if (-not $Props['OwnerKind'] -or [string]$Props['OwnerKind'].Value -cnotin @('Product', 'NestedPayload', 'Unknown')) { return $false }
  if (-not $Props['Entries']) { return $false }
  if (-not $Props['UnresolvedFields']) { return $false }
  $RawUnresolved = $Props['UnresolvedFields'].Value
  if ($null -ne $RawUnresolved -and $RawUnresolved -is [Collections.IDictionary]) { return $false }
  $RawEntries = $Props['Entries'].Value
  if ($null -ne $RawEntries -and ($RawEntries -is [string] -or $RawEntries -is [Collections.IDictionary])) { return $false }
  if ($null -ne $RawEntries) {
    foreach ($Entry in @($RawEntries)) {
      if ($null -eq $Entry -or $Entry -is [string]) { return $false }
      if (-not ($Entry.PSObject.TypeNames -contains 'Dumplings.Installer.ArpEntry')) {
        if (-not $Entry.PSObject.Properties['ProductCode'] -or -not $Entry.PSObject.Properties['InstallerType']) { return $false }
      }
    }
  }
  return $true
}

Export-ModuleMember -Function Merge-InstallerConditionState, Resolve-InstallerBooleanExpression, Get-InstallerRegistryAssociationInfo, Get-InstallerArpEvidence, New-InstallerArpEntry, New-InstallerArpProfile, Test-InstallerArpProfile
