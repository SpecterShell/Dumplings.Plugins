# SPDX-License-Identifier: GPL-3.0-or-later

function Get-QtInstallerFrameworkRouteHandler {
  <#
  .SYNOPSIS
    Resolve a catalog route to its implementation function.
  .PARAMETER Category
    Route category such as Trailer, Metadata, PackageIndex, Payload, Config, or Interface.
  .PARAMETER Route
    Catalog route identifier within the selected category.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)]
    [ValidateSet('Trailer', 'Metadata', 'PackageIndex', 'Payload', 'Config', 'Interface')]
    [string]$Category,

    [Parameter(Mandatory)]
    [string]$Route
  )

  $CategoryHandlers = $Script:QtInstallerFrameworkRouteHandlers[$Category]
  $Handler = if ($CategoryHandlers) { $CategoryHandlers[$Route] } else { $null }
  if ([string]::IsNullOrWhiteSpace([string]$Handler)) {
    throw "Qt Installer Framework route '$Category/$Route' has no implementation handler"
  }
  return [string]$Handler
}

$Script:QtInstallerFrameworkManagedLoaded = $false
$Script:QtInstallerFrameworkCliMarkers = [string[]]@('accept-licenses', 'default-answer', 'confirm-command', 'check-updates', 'create-offline', 'clear-cache')

function Import-QtInstallerFrameworkManaged {
  <#
  .SYNOPSIS
    Compile and load the managed Qt Installer Framework binary and metadata readers once per process.
  #>
  if ($Script:QtInstallerFrameworkManagedLoaded) { return }
  $SourceRoot = Join-Path $PSScriptRoot '../../Source/Managed/QtInstallerFramework'
  $SourceFiles = @(
    Join-Path $SourceRoot 'QtIfwBinaryReader.cs'
    Join-Path $SourceRoot 'QtIfwLauncherScanner.cs'
    Join-Path $SourceRoot 'QtIfwMetadataScanner.cs'
  )
  $null = Import-InstallerManagedSource -Path $SourceFiles -TypeName 'Dumplings.InstallerParsers.QtInstallerFramework.QtIfwBinaryReader'
  $Script:QtInstallerFrameworkManagedLoaded = $true
}

function Import-QtInstallerFrameworkSharpCompress {
  <#
  .SYNOPSIS
    Load SharpCompress for expanding Qt Installer Framework package archives
  #>
  Import-InstallerArchiveDependency
}

function Read-QtInstallerFrameworkBytes {
  <#
  .SYNOPSIS
    Read a bounded byte range from a Qt Installer Framework binary
  .PARAMETER Stream
    The file stream to read from
  .PARAMETER Offset
    The byte offset to read from
  .PARAMETER Count
    The number of bytes to read
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The file stream to read from')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The byte offset to read from')]
    [int64]$Offset,

    [Parameter(Mandatory, HelpMessage = 'The number of bytes to read')]
    [int64]$Count
  )

  if ($Count -gt $QTIFW_MAX_BYTE_ARRAY_LENGTH) {
    throw "Qt Installer Framework read range is too large: $Count bytes"
  }
  return , (Read-BinaryBytes -Stream $Stream -Offset $Offset -Count ([int]$Count))
}

function Find-QtInstallerFrameworkBytePattern {
  <#
  .SYNOPSIS
    Find a byte pattern in a bounded byte buffer
  .PARAMETER Bytes
    The byte buffer to scan
  .PARAMETER Pattern
    The byte pattern to find
  #>
  [OutputType([int[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The byte buffer to scan')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The byte pattern to find')]
    [byte[]]$Pattern
  )

  return [int[]]@(Find-BinaryPattern -Bytes $Bytes -Pattern $Pattern -Maximum 4096)
}

function Find-QtInstallerFrameworkMagicCookie {
  <#
  .SYNOPSIS
    Locate the Qt Installer Framework magic cookie near the end of a file
  .PARAMETER Stream
    The file stream to scan
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The file stream to scan')]
    [System.IO.Stream]$Stream
  )

  $SearchLength = [Math]::Min([int64]$QTIFW_MAX_COOKIE_SEARCH_BYTES, $Stream.Length)
  $SearchStart = $Stream.Length - $SearchLength
  $InstallerCookieOffsets = @(Find-BinaryPattern -Stream $Stream -Pattern $QTIFW_MAGIC_COOKIE -StartOffset $SearchStart -Length $SearchLength -Maximum 512 -Reverse)
  $DatCookieOffsets = @(Find-BinaryPattern -Stream $Stream -Pattern $QTIFW_MAGIC_COOKIE_DAT -StartOffset $SearchStart -Length $SearchLength -Maximum 512 -Reverse)
  $Candidates = @(
    foreach ($Offset in $InstallerCookieOffsets) {
      [pscustomobject]@{ Offset = $Offset; Kind = 'Executable' }
    }
    foreach ($Offset in $DatCookieOffsets) {
      [pscustomobject]@{ Offset = $Offset; Kind = 'Data' }
    }
  ) | Sort-Object -Property Offset -Descending

  if (-not $Candidates) { throw 'No Qt Installer Framework magic cookie was found near the end of the file' }
  return $Candidates[0]
}

function ConvertTo-QtInstallerFrameworkRange {
  <#
  .SYNOPSIS
    Convert a Qt Installer Framework start and length pair to an object
  .PARAMETER Start
    The range start offset
  .PARAMETER Length
    The range length
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The range start offset')]
    [int64]$Start,

    [Parameter(Mandatory, HelpMessage = 'The range length')]
    [int64]$Length
  )

  [pscustomobject]@{
    Start  = $Start
    Length = $Length
    End    = $Start + $Length
  }
}

function Read-QtInstallerFrameworkRange {
  <#
  .SYNOPSIS
    Read a Qt Installer Framework qint64 start and length pair
  .PARAMETER Stream
    The file stream to read from
  .PARAMETER Offset
    The byte offset to read from
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The file stream to read from')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The byte offset to read from')]
    [int64]$Offset
  )

  ConvertTo-QtInstallerFrameworkRange -Start (Read-BinaryInteger -Size 8 -Signed -Stream $Stream -Offset $Offset) -Length (Read-BinaryInteger -Size 8 -Signed -Stream $Stream -Offset ($Offset + 8))
}

function Move-QtInstallerFrameworkRange {
  <#
  .SYNOPSIS
    Move a Qt Installer Framework range by a fixed offset
  .PARAMETER Range
    The range object to move
  .PARAMETER Offset
    The offset to add to the range start
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The range object to move')]
    [pscustomobject]$Range,

    [Parameter(Mandatory, HelpMessage = 'The offset to add to the range start')]
    [int64]$Offset
  )

  ConvertTo-QtInstallerFrameworkRange -Start ($Range.Start + $Offset) -Length $Range.Length
}

function Assert-QtInstallerFrameworkRange {
  <#
  .SYNOPSIS
    Validate that a Qt Installer Framework range stays inside the current file
  .PARAMETER Range
    The range object to validate
  .PARAMETER FileLength
    The total file length
  .PARAMETER Name
    A label used in error messages
  #>
  param (
    [Parameter(Mandatory, HelpMessage = 'The range object to validate')]
    [pscustomobject]$Range,

    [Parameter(Mandatory, HelpMessage = 'The total file length')]
    [int64]$FileLength,

    [Parameter(Mandatory, HelpMessage = 'A label used in error messages')]
    [string]$Name
  )

  if ($Range.Start -lt 0 -or $Range.Length -lt 0 -or $Range.End -gt $FileLength) {
    throw "Invalid Qt Installer Framework $Name range: start=$($Range.Start) length=$($Range.Length)"
  }
}

function Get-QtInstallerFrameworkMarkerName {
  <#
  .SYNOPSIS
    Convert a Qt Installer Framework magic marker to a readable name
  .PARAMETER Marker
    The magic marker value
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The magic marker value')]
    [int64]$Marker
  )

  switch ($Marker) {
    $QTIFW_MAGIC_MARKER_INSTALLER { 'Installer' }
    $QTIFW_MAGIC_MARKER_UNINSTALLER { 'Uninstaller' }
    $QTIFW_MAGIC_MARKER_UPDATER { 'Updater' }
    $QTIFW_MAGIC_MARKER_PACKAGE_MANAGER { 'PackageManager' }
    default { 'Unknown' }
  }
}

function Get-QtInstallerFrameworkBinaryLayout {
  <#
  .SYNOPSIS
    Read the source-compatible Qt Installer Framework binary-content trailer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  .PARAMETER Stream
    Optional caller-owned seekable stream. Its position is restored before return.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path,

    [System.IO.Stream]$Stream
  )

  process {
    Import-QtInstallerFrameworkManaged
    $File = Get-Item -Path $Path -Force -ErrorAction Stop
    $OwnsStream = -not $PSBoundParameters.ContainsKey('Stream')
    if ($OwnsStream) {
      $Stream = [System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    } elseif (-not $Stream.CanSeek) {
      throw 'The Qt Installer Framework analysis stream must be seekable'
    }
    try {
      return [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwBinaryReader]::ReadBinaryLayout(
        $Stream,
        $File.FullName,
        $QTIFW_MAX_COOKIE_SEARCH_BYTES,
        $QTIFW_MAX_META_RESOURCE_COUNT
      )
    } finally {
      if ($OwnsStream) { $Stream.Dispose() }
    }
  }
}

function Read-QtInstallerFrameworkByteArray {
  <#
  .SYNOPSIS
    Read a Qt Installer Framework length-prefixed byte array from a file stream
  .PARAMETER Stream
    The file stream to read from
  .PARAMETER Cursor
    The current read cursor, updated after the read
  .PARAMETER MaximumOffset
    Exclusive end offset of the enclosing trailer, index, or record segment. The
    reader validates the complete length-prefixed value before allocating it.
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The file stream to read from')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The current read cursor, updated after the read')]
    [ref]$Cursor,

    [Parameter(Mandatory, HelpMessage = 'The exclusive end offset of the enclosing segment')]
    [long]$MaximumOffset
  )

  if ($Cursor.Value -lt 0 -or $Cursor.Value + 8 -gt $MaximumOffset) {
    throw 'The Qt Installer Framework byte-array length is outside its enclosing segment'
  }
  $Length = Read-BinaryInteger -Size 8 -Signed -Stream $Stream -Offset $Cursor.Value
  if ($Length -lt 0 -or $Length -gt $QTIFW_MAX_BYTE_ARRAY_LENGTH) {
    throw "Invalid Qt Installer Framework byte-array length: $Length"
  }
  if ($Length -gt $MaximumOffset - $Cursor.Value - 8) {
    throw 'The Qt Installer Framework byte array extends beyond its enclosing segment'
  }
  $Cursor.Value += 8
  $Bytes = Read-QtInstallerFrameworkBytes -Stream $Stream -Offset $Cursor.Value -Count $Length
  $Cursor.Value += $Length
  return , $Bytes
}

function Get-QtInstallerFrameworkResourceCollection {
  <#
  .SYNOPSIS
    Read IFW resource collection records from the binary-content resource index
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  .PARAMETER Layout
    The parsed IFW binary-content layout
  .PARAMETER Stream
    Optional caller-owned seekable stream. Its position is restored before return.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The parsed IFW binary-content layout')]
    [pscustomobject]$Layout,

    [System.IO.Stream]$Stream
  )

  Import-QtInstallerFrameworkManaged
  $OwnsStream = -not $PSBoundParameters.ContainsKey('Stream')
  if ($OwnsStream) { $Stream = [System.IO.File]::Open((Get-Item -Path $Path -Force).FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite) }
  try {
    return [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwBinaryReader]::ReadResourceCollections(
      $Stream,
      [int64]$Layout.ResourceCollectionsSegment.Start,
      [int64]$Layout.ResourceCollectionsSegment.Length,
      [int64]$Layout.EndOfExecutable,
      $QTIFW_MAX_RESOURCE_COLLECTION_COUNT,
      $QTIFW_MAX_RESOURCE_COUNT,
      $QTIFW_MAX_BYTE_ARRAY_LENGTH
    )
  } finally {
    if ($OwnsStream) { $Stream.Dispose() }
  }
}

function Get-QtInstallerFrameworkLegacyComponentCollection {
  <#
  .SYNOPSIS
    Read the component and archive index emitted by Qt IFW 1.x.
  .PARAMETER Path
    Path to the Qt IFW binary.
  .PARAMETER Layout
    Validated common trailer layout whose primary segment is a ComponentIndex.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [System.IO.Stream]$Stream
  )

  Import-QtInstallerFrameworkManaged
  $OwnsStream = -not $PSBoundParameters.ContainsKey('Stream')
  if ($OwnsStream) { $Stream = [System.IO.File]::Open((Get-Item -Path $Path -Force).FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite) }
  try {
    return [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwBinaryReader]::ReadLegacyComponentCollections(
      $Stream,
      [int64]$Layout.ComponentIndexSegment.Start,
      [int64]$Layout.ComponentIndexSegment.Length,
      [int64]$Layout.EndOfExecutable,
      $QTIFW_MAX_COMPONENT_COUNT,
      $QTIFW_MAX_RESOURCE_COUNT,
      $QTIFW_MAX_BYTE_ARRAY_LENGTH
    )
  } finally {
    if ($OwnsStream) { $Stream.Dispose() }
  }
}

function Read-QtInstallerFrameworkXml {
  <#
  .SYNOPSIS
    Read bounded Qt XML without DTDs or external entity resolution.
  .PARAMETER Content
    Raw XML text from a validated resource.
  .PARAMETER Path
    Resolved local XML file path. The helper owns and closes its input stream.
  .PARAMETER MaximumCharacters
    Maximum decoded document length, including markup.
  #>
  [OutputType([xml])]
  [CmdletBinding()]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Content')][AllowEmptyString()][string]$Content,
    [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory)][ValidateRange(1, [long]::MaxValue)][long]$MaximumCharacters
  )
  if ($PSCmdlet.ParameterSetName -eq 'Path') {
    return , (Read-InstallerXmlDocument -Path $Path -MaximumBytes $MaximumCharacters -MaximumCharacters $MaximumCharacters)
  }
  return , (ConvertFrom-InstallerXml -Content $Content -MaximumCharacters $MaximumCharacters)
}

function ConvertFrom-QtInstallerFrameworkOperationXml {
  <#
  .SYNOPSIS
    Decode the XML envelope serialized by KDUpdater::UpdateOperation::toXml.
  .PARAMETER Xml
    Bounded UTF-8 operation XML read from the performed-operations segment.
  .OUTPUTS
    Arguments used for the operation, arguments before the optional UNDOOPERATION marker, and typed value evidence. Complex QVariant values remain encoded because decoding Qt's QDataStream representation is unnecessary for effect projection.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][AllowEmptyString()][string]$Xml)

  $Document = Read-QtInstallerFrameworkXml -Content $Xml -MaximumCharacters $QTIFW_MAX_OPERATION_BYTES

  if ($Document.DocumentElement.LocalName -cne 'operation') {
    throw "The Qt Installer Framework performed-operation XML root is '$($Document.DocumentElement.LocalName)', expected 'operation'"
  }

  $Arguments = [Collections.Generic.List[string]]::new()
  foreach ($Node in @($Document.SelectNodes('/operation/arguments/argument'))) {
    $Arguments.Add([string]$Node.InnerText)
  }
  $UndoIndex = $Arguments.IndexOf('UNDOOPERATION')
  $PerformArguments = if ($UndoIndex -ge 0) { @($Arguments.GetRange(0, $UndoIndex)) } else { @($Arguments) }

  $Values = [ordered]@{}
  $ValueRecords = [Collections.Generic.List[object]]::new()
  foreach ($Node in @($Document.SelectNodes('/operation/values/value'))) {
    $Name = [string]$Node.GetAttribute('name')
    $Type = [string]$Node.GetAttribute('type')
    $Text = [string]$Node.InnerText
    $IsEncoded = $Type -in @('QByteArray', 'QStringList', 'QVariant', 'QVariantHash', 'QVariantList', 'QVariantMap')
    $Value = if ($IsEncoded) {
      $Text
    } else {
      switch -Regex ($Type) {
        '^(bool|Boolean)$' { $Text -ceq 'true'; break }
        '^(char|short|int|long|long long|qlonglong|qint\d+|uchar|ushort|uint|ulong|ulong long|qulonglong|quint\d+)$' {
          $ParsedInteger = [long]0
          if ([long]::TryParse($Text, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedInteger)) { $ParsedInteger } else { $Text }
          break
        }
        '^(double|float)$' {
          $ParsedNumber = [double]0
          if ([double]::TryParse($Text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedNumber)) { $ParsedNumber } else { $Text }
          break
        }
        default { $Text }
      }
    }
    if (-not [string]::IsNullOrWhiteSpace($Name)) { $Values[$Name] = $Value }
    $ValueRecords.Add([pscustomobject][ordered]@{
        Name      = $Name
        Type      = $Type
        Value     = $Value
        IsEncoded = $IsEncoded
        RawText   = $Text
      })
  }

  [pscustomobject][ordered]@{
    Arguments        = [string[]]$Arguments.ToArray()
    PerformArguments = [string[]]$PerformArguments
    IsUndoOperation  = $UndoIndex -ge 0
    Values           = $Values
    ValueRecords     = [object[]]$ValueRecords.ToArray()
  }
}

function Resolve-QtInstallerFrameworkRegistryTarget {
  <#
  .SYNOPSIS
    Normalize a QSettings native-format path and key into a Windows registry value target.
  .PARAMETER Path
    Registry hive plus key path used to construct QSettingsWrapper.
  .PARAMETER Key
    QSettings key. Slash-delimited groups become registry subkeys and the final segment becomes the value name.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Key
  )

  if ($Path -notmatch '^(?<Root>HKEY_LOCAL_MACHINE|HKLM|HKEY_CURRENT_USER|HKCU|HKEY_CLASSES_ROOT|HKCR)[\\/]*(?<Key>.*)$') { return $null }
  $MatchedRoot = [string]$Matches.Root
  $MatchedKey = [string]$Matches.Key
  $Root = switch -Regex ($MatchedRoot) {
    '^(HKEY_LOCAL_MACHINE|HKLM)$' { 'HKLM'; break }
    '^(HKEY_CURRENT_USER|HKCU)$' { 'HKCU'; break }
    '^(HKEY_CLASSES_ROOT|HKCR)$' { 'HKCR'; break }
  }
  $RegistryKey = $MatchedKey.Replace('/', '\').Trim('\')
  $KeyParts = @($Key -split '[\\/]' | Where-Object { $_ -cne '' })
  if ($KeyParts.Count -eq 0) { return $null }
  if ($KeyParts.Count -gt 1) {
    $RegistryKey = @($RegistryKey, ($KeyParts[0..($KeyParts.Count - 2)] -join '\')) | Where-Object { $_ } | Join-String -Separator '\'
  }
  [pscustomobject][ordered]@{
    Root = $Root
    Key  = $RegistryKey
    Name = if ($KeyParts[-1] -ceq 'Default') { '' } else { $KeyParts[-1] }
  }
}

function New-QtInstallerFrameworkRegistryEffect {
  <#
  .SYNOPSIS
    Create normalized static registry-write evidence for a performed Qt IFW operation.
  .PARAMETER Operation
    Decoded operation that produced the write.
  .PARAMETER Root
    Normalized registry root.
  .PARAMETER Key
    Registry key relative to the root.
  .PARAMETER Name
    Registry value name; an empty string denotes the default value.
  .PARAMETER Value
    Literal value written by the operation.
  .PARAMETER Type
    Best available registry value type.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][psobject]$Operation,
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$Key,
    [AllowEmptyString()][string]$Name = '',
    [AllowNull()][object]$Value,
    [string]$Type = 'String'
  )

  [pscustomobject][ordered]@{
    Category       = 'Registry'
    Action         = 'SetValue'
    Root           = $Root
    Key            = $Key.Replace('/', '\').Trim('\')
    Name           = $Name
    Value          = $Value
    Type           = $Type
    OperationIndex = $Operation.Index
    OperationName  = $Operation.Name
  }
}

function ConvertTo-QtInstallerFrameworkOperationEffect {
  <#
  .SYNOPSIS
    Project one decoded performed operation into source-defined system effects.
  .PARAMETER Operation
    Operation returned by Get-QtInstallerFrameworkOperation.
  .PARAMETER Scope
    Installed scope used by Qt IFW when selecting HKCU or HKLM for scope-sensitive operations.
  .OUTPUTS
    Effect objects and warnings. Unknown operations remain available in Operations and are reported rather than guessed.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][psobject]$Operation,
    [ValidateSet('user', 'machine')][string]$Scope = 'user'
  )

  $Arguments = [string[]]@($Operation.PerformArguments)
  $Effects = [Collections.Generic.List[object]]::new()
  $Warnings = [Collections.Generic.List[object]]::new()
  $ScopedRoot = if ($Scope -eq 'machine') { 'HKLM' } else { 'HKCU' }
  $AddFileEffect = {
    param([string]$Action, [hashtable]$Properties)
    $Effect = [ordered]@{
      Category       = 'FileSystem'
      Action         = $Action
      OperationIndex = $Operation.Index
      OperationName  = $Operation.Name
    }
    foreach ($Pair in $Properties.GetEnumerator()) { $Effect[$Pair.Key] = $Pair.Value }
    $Effects.Add([pscustomobject]$Effect)
  }

  switch -CaseSensitive ($Operation.Name) {
    'Copy' { if ($Arguments.Count -ge 2) { & $AddFileEffect 'CopyFile' @{ SourcePath = $Arguments[0]; DestinationPath = $Arguments[1] } } }
    'Move' { if ($Arguments.Count -ge 2) { & $AddFileEffect 'MoveFile' @{ SourcePath = $Arguments[0]; DestinationPath = $Arguments[1] } } }
    'SimpleMoveFile' { if ($Arguments.Count -ge 2) { & $AddFileEffect 'MoveFile' @{ SourcePath = $Arguments[0]; DestinationPath = $Arguments[1] } } }
    'Delete' { if ($Arguments.Count -ge 1) { & $AddFileEffect 'DeleteFile' @{ Path = $Arguments[0] } } }
    'Mkdir' { if ($Arguments.Count -ge 1) { & $AddFileEffect 'CreateDirectory' @{ Path = $Arguments[0] } } }
    'Rmdir' { if ($Arguments.Count -ge 1) { & $AddFileEffect 'RemoveDirectory' @{ Path = $Arguments[0] } } }
    'CopyDirectory' { if ($Arguments.Count -ge 2) { & $AddFileEffect 'CopyDirectory' @{ SourcePath = $Arguments[0]; DestinationPath = $Arguments[1]; ForceOverwrite = $Arguments.Count -gt 2 -and $Arguments[2] -ceq 'forceOverwrite' } } }
    'CreateLink' { if ($Arguments.Count -ge 2) { & $AddFileEffect 'CreateLink' @{ Path = $Arguments[0]; TargetPath = $Arguments[1] } } }
    'Extract' { if ($Arguments.Count -ge 2) { & $AddFileEffect 'ExtractArchive' @{ ArchivePath = $Arguments[0]; DestinationPath = $Arguments[1] } } }
    'AppendFile' { if ($Arguments.Count -ge 1) { & $AddFileEffect 'AppendFile' @{ Path = $Arguments[0] } } }
    'PrependFile' { if ($Arguments.Count -ge 1) { & $AddFileEffect 'PrependFile' @{ Path = $Arguments[0] } } }
    'Replace' { if ($Arguments.Count -ge 1) { & $AddFileEffect 'ReplaceText' @{ Path = $Arguments[0] } } }
    'LineReplace' { if ($Arguments.Count -ge 1) { & $AddFileEffect 'ReplaceLine' @{ Path = $Arguments[0] } } }
    'Settings' {
      $SettingsArguments = [ordered]@{}
      foreach ($Argument in $Arguments) {
        $Separator = $Argument.IndexOf('=')
        if ($Separator -gt 0) { $SettingsArguments[$Argument.Substring(0, $Separator)] = $Argument.Substring($Separator + 1) }
      }
      if ($SettingsArguments.path) {
        & $AddFileEffect 'ModifySettingsFile' @{
          Path       = $SettingsArguments.path
          Method     = $SettingsArguments.method
          SettingKey = $SettingsArguments.key
          Value      = $SettingsArguments.value
        }
      }
    }
    'CreateShortcut' {
      if ($Arguments.Count -ge 2) {
        $Shortcut = [pscustomobject][ordered]@{
          Category        = 'Shortcut'
          Action          = 'CreateShortcut'
          TargetPath      = $Arguments[0]
          ShortcutPath    = $Arguments[1]
          TargetArguments = if ($Arguments.Count -gt 2) { $Arguments[2] } else { $null }
          OperationIndex  = $Operation.Index
          OperationName   = $Operation.Name
        }
        $Effects.Add($Shortcut)
        & $AddFileEffect 'CreateShortcut' @{ Path = $Arguments[1]; TargetPath = $Arguments[0] }
      }
    }
    'RegisterFileType' {
      $MutableArguments = [Collections.Generic.List[string]]::new()
      foreach ($Argument in $Arguments) { $MutableArguments.Add($Argument) }
      $ProgId = $null
      for ($Index = $MutableArguments.Count - 1; $Index -ge 0; $Index--) {
        if ($MutableArguments[$Index].StartsWith('ProgId=', [StringComparison]::Ordinal)) {
          $ProgId = $MutableArguments[$Index].Substring(7)
          $MutableArguments.RemoveAt($Index)
        }
      }
      if ($MutableArguments.Count -ge 2) {
        $Extension = $MutableArguments[0].TrimStart('.')
        if ([string]::IsNullOrWhiteSpace($ProgId)) { $ProgId = "${Extension}_auto_file" }
        $ClassesRoot = 'Software\Classes'
        $ExtensionKey = "$ClassesRoot\.$Extension"
        $ProgIdKey = "$ClassesRoot\$ProgId"
        $ApplicationKey = "$ClassesRoot\Applications\$ProgId"
        $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $ScopedRoot -Key $ExtensionKey -Value $ProgId))
        $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $ScopedRoot -Key "$ExtensionKey\OpenWithProgIds" -Name $ProgId -Value ''))
        $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $ScopedRoot -Key "$ProgIdKey\shell\Open\Command" -Value $MutableArguments[1]))
        $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $ScopedRoot -Key "$ApplicationKey\shell\Open\Command" -Value $MutableArguments[1]))
        if ($MutableArguments.Count -gt 2 -and $MutableArguments[2]) { $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $ScopedRoot -Key $ProgIdKey -Value $MutableArguments[2])) }
        if ($MutableArguments.Count -gt 3 -and $MutableArguments[3]) { $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $ScopedRoot -Key $ExtensionKey -Name 'Content Type' -Value $MutableArguments[3])) }
        if ($MutableArguments.Count -gt 4 -and $MutableArguments[4]) { $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $ScopedRoot -Key "$ProgIdKey\DefaultIcon" -Value $MutableArguments[4])) }
      }
    }
    'EnvironmentVariable' {
      if ($Arguments.Count -ge 2) {
        $Persistent = $Arguments.Count -lt 3 -or $Arguments[2] -ceq 'true'
        $SystemWide = $Arguments.Count -gt 3 -and $Arguments[3] -ceq 'true'
        if ($Persistent) {
          $Root = if ($SystemWide) { 'HKLM' } else { 'HKCU' }
          $Key = if ($SystemWide) { 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' } else { 'Environment' }
          $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $Root -Key $Key -Name $Arguments[0] -Value $Arguments[1] -Type 'StringOrExpandString'))
        } else {
          $Effects.Add([pscustomobject][ordered]@{ Category = 'Environment'; Action = 'SetProcessVariable'; Name = $Arguments[0]; Value = $Arguments[1]; OperationIndex = $Operation.Index; OperationName = $Operation.Name })
        }
      }
    }
    'GlobalConfig' {
      $Target = $null
      $Value = $null
      if ($Arguments.Count -eq 3) {
        $Target = Resolve-QtInstallerFrameworkRegistryTarget -Path $Arguments[0] -Key $Arguments[1]
        $Value = $Arguments[2]
        if (-not $Target) { & $AddFileEffect 'ModifyNativeSettings' @{ Path = $Arguments[0]; SettingKey = $Arguments[1]; Value = $Value } }
      } elseif ($Arguments.Count -eq 4 -or $Arguments.Count -eq 5) {
        $Offset = if ($Arguments.Count -eq 5) { 1 } else { 0 }
        $Root = if ($Arguments.Count -eq 5 -and $Arguments[0] -ceq 'SystemScope') { 'HKLM' } else { 'HKCU' }
        $BasePath = "$Root\Software\$($Arguments[$Offset])\$($Arguments[$Offset + 1])"
        $Target = Resolve-QtInstallerFrameworkRegistryTarget -Path $BasePath -Key $Arguments[$Offset + 2]
        $Value = $Arguments[$Offset + 3]
      }
      if ($Target) { $Effects.Add((New-QtInstallerFrameworkRegistryEffect -Operation $Operation -Root $Target.Root -Key $Target.Key -Name $Target.Name -Value $Value)) }
    }
    'Execute' {
      if ($Arguments.Count -ge 1) {
        $Effects.Add([pscustomobject][ordered]@{ Category = 'Process'; Action = 'Execute'; Path = $Arguments[0]; Arguments = [string[]]@($Arguments | Select-Object -Skip 1); OperationIndex = $Operation.Index; OperationName = $Operation.Name })
        $Warnings.Add("Qt IFW operation $($Operation.Index) executes '$($Arguments[0])'; its side effects require payload inspection or VM validation.")
      }
    }
    default {
      $Warnings.Add("Qt IFW performed operation '$($Operation.Name)' is preserved but has no static effect projection.")
    }
  }

  if ($Effects.Count -eq 0 -and $Arguments.Count -eq 0) {
    $Warnings.Add("Qt IFW performed operation '$($Operation.Name)' has no usable arguments.")
  }
  [pscustomobject][ordered]@{
    Effects     = [object[]]$Effects.ToArray()
    Diagnostics = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings.ToArray()) -Source 'QtInstallerFramework' -Kind Incomplete -Areas Metadata)
  }
}

function Get-QtInstallerFrameworkOperationEffectInfo {
  <#
  .SYNOPSIS
    Aggregate decoded Qt IFW operations into system-effect collections.
  .PARAMETER Operation
    Decoded performed operations.
  .PARAMETER Scope
    Installed scope used for scope-sensitive registry operations.
  #>
  [OutputType([pscustomobject])]
  param (
    [AllowNull()][object[]]$Operation,
    [ValidateSet('user', 'machine')][string]$Scope = 'user'
  )

  $Effects = [Collections.Generic.List[object]]::new()
  $Warnings = [Collections.Generic.List[object]]::new()
  foreach ($Item in @($Operation)) {
    $Projection = ConvertTo-QtInstallerFrameworkOperationEffect -Operation $Item -Scope $Scope
    foreach ($Effect in @($Projection.Effects)) { $Effects.Add($Effect) }
    foreach ($Warning in @($Projection.Diagnostics)) { $Warnings.Add($Warning) }
    $Item | Add-Member -NotePropertyName Effects -NotePropertyValue ([object[]]@($Projection.Effects)) -Force
    $Item | Add-Member -NotePropertyName Diagnostics -NotePropertyValue ([object[]]@($Projection.Diagnostics)) -Force
  }

  [pscustomobject][ordered]@{
    Effects            = [object[]]$Effects.ToArray()
    FileSystemEffects  = [object[]]@($Effects | Where-Object Category -CEQ 'FileSystem')
    RegistryWrites     = [object[]]@($Effects | Where-Object Category -CEQ 'Registry')
    ShortcutEffects    = [object[]]@($Effects | Where-Object Category -CEQ 'Shortcut')
    EnvironmentEffects = [object[]]@($Effects | Where-Object Category -CEQ 'Environment')
    ExecutionEffects   = [object[]]@($Effects | Where-Object Category -CEQ 'Process')
    Diagnostics        = @(Merge-InstallerDiagnostics -Diagnostic @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings) -Source 'QtInstallerFramework' -Kind Incomplete -Areas Metadata))
  }
}

function Get-QtInstallerFrameworkOperation {
  <#
  .SYNOPSIS
    Read the performed-operation records stored in a Qt IFW maintenance content block.
  .PARAMETER Path
    Path to the Qt IFW executable or DAT binary.
  .PARAMETER Layout
    Validated binary-content layout containing the absolute operations segment.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [System.IO.Stream]$Stream
  )

  $Segment = $Layout.OperationsSegment
  if ($Segment.Length -eq 0) { return @() }
  Import-QtInstallerFrameworkManaged

  $OwnsStream = -not $PSBoundParameters.ContainsKey('Stream')
  if ($OwnsStream) { $Stream = [IO.File]::Open((Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite) }
  try {
    $RawOperations = [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwBinaryReader]::ReadOperations(
      $Stream,
      [int64]$Segment.Start,
      [int64]$Segment.Length,
      $QTIFW_MAX_OPERATION_COUNT,
      $QTIFW_MAX_OPERATION_BYTES,
      $QTIFW_MAX_BYTE_ARRAY_LENGTH
    )
    if ($RawOperations.Length -eq 0) { return @() }

    $Operations = [Collections.Generic.List[object]]::new($RawOperations.Length)
    foreach ($RawOp in $RawOperations) {
      $Decoded = ConvertFrom-QtInstallerFrameworkOperationXml -Xml $RawOp.RawXml
      $Operations.Add([pscustomobject][ordered]@{
          Index            = $RawOp.Index
          Name             = $RawOp.Name
          Arguments        = [string[]]$Decoded.Arguments
          PerformArguments = [string[]]$Decoded.PerformArguments
          IsUndoOperation  = $Decoded.IsUndoOperation
          Values           = $Decoded.Values
          ValueRecords     = [object[]]$Decoded.ValueRecords
          RawXml           = $RawOp.RawXml
          Data             = $RawOp.RawXml
        })
    }
    return $Operations.ToArray()
  } finally {
    if ($OwnsStream) { $Stream.Dispose() }
  }
}

function Expand-QtInstallerFrameworkCompressedRccData {
  <#
  .SYNOPSIS
    Expand qCompress payloads used by compressed Qt RCC resources
  .PARAMETER Data
    The qCompress byte payload
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The qCompress byte payload')]
    [byte[]]$Data
  )

  Import-QtInstallerFrameworkManaged
  return , ([Dumplings.InstallerParsers.QtInstallerFramework.QtIfwRccReader]::DecompressQCompress($Data, $QTIFW_MAX_BYTE_ARRAY_LENGTH))
}

function Read-QtInstallerFrameworkRccName {
  <#
  .SYNOPSIS
    Read a Qt RCC UTF-16BE resource name by offset
  .PARAMETER Bytes
    The RCC byte buffer
  .PARAMETER NamesOffset
    The RCC names section offset
  .PARAMETER NameOffset
    The resource name offset inside the names section
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The RCC byte buffer')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The RCC names section offset')]
    [int]$NamesOffset,

    [Parameter(Mandatory, HelpMessage = 'The resource name offset inside the names section')]
    [uint32]$NameOffset
  )

  $Offset = $NamesOffset + [int]$NameOffset
  $Length = Read-BinaryInteger -Size 2 -Endian BigEndian -Bytes $Bytes -Offset $Offset
  $StringOffset = $Offset + 6
  $ByteLength = [int]$Length * 2
  if ($StringOffset + $ByteLength -gt $Bytes.Length) { throw 'The Qt RCC name is truncated' }
  return [System.Text.Encoding]::BigEndianUnicode.GetString($Bytes, $StringOffset, $ByteLength)
}

function Get-QtInstallerFrameworkRccResource {
  <#
  .SYNOPSIS
    Extract file resources from a Qt RCC binary buffer
  .PARAMETER Bytes
    The RCC byte buffer
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The RCC byte buffer')]
    [byte[]]$Bytes
  )

  Import-QtInstallerFrameworkManaged
  return [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwRccReader]::ParseRcc($Bytes, $QTIFW_MAX_RESOURCE_COUNT, $QTIFW_MAX_BYTE_ARRAY_LENGTH)
}

function ConvertFrom-QtInstallerFrameworkXmlBytes {
  <#
  .SYNOPSIS
    Extract XML documents from Qt Installer Framework metadata bytes
  .PARAMETER Bytes
    The metadata bytes to inspect
  .PARAMETER Source
    The source label for the bytes
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The metadata bytes to inspect')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The source label for the bytes')]
    [string]$Source
  )

  Import-QtInstallerFrameworkManaged
  return [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwMetadataScanner]::ScanXmlBytes(
    $Bytes,
    $Source,
    $QTIFW_MAX_RESOURCE_COUNT,
    $QTIFW_MAX_BYTE_ARRAY_LENGTH,
    $QTIFW_MAX_XML_SCAN_BYTES
  )
}

function ConvertFrom-QtInstallerFrameworkTextData {
  <#
  .SYNOPSIS
    Extract bounded text evidence from Qt Installer Framework metadata bytes
  .PARAMETER Bytes
    The metadata bytes to inspect
  .PARAMETER Source
    The source label for the bytes
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The metadata bytes to inspect')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The source label for the bytes')]
    [string]$Source
  )

  Import-QtInstallerFrameworkManaged
  return [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwMetadataScanner]::ScanTextBytes(
    $Bytes,
    $Source,
    $QTIFW_MAX_RESOURCE_COUNT,
    $QTIFW_MAX_BYTE_ARRAY_LENGTH,
    $QTIFW_MAX_TEXT_EVIDENCE_BYTES
  )
}

