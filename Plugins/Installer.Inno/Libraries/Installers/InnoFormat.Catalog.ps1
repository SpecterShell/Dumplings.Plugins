# SPDX-License-Identifier: GPL-3.0-or-later

function Copy-InnoCatalogMap {
  <#
  .SYNOPSIS
    Copy a catalog dictionary into an independently mutable ordered dictionary.
  .PARAMETER InputObject
    Catalog dictionary whose scalar and array values are copied.
  #>
  [OutputType([System.Collections.Specialized.OrderedDictionary])]
  param ([Parameter(Mandatory)][System.Collections.IDictionary]$InputObject)

  $Result = [ordered]@{}
  foreach ($Key in $InputObject.Keys) {
    $Value = $InputObject[$Key]
    $Result[$Key] = if ($Value -is [array]) { @($Value) } else { $Value }
  }
  return $Result
}

function Test-InnoCatalogDelta {
  <#
  .SYNOPSIS
    Test whether one declarative catalog delta applies to a format row.
  .PARAMETER Delta
    Delta containing optional version, edition, and character-mode selectors.
  .PARAMETER Format
    Exact catalog format row being resolved.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][System.Collections.IDictionary]$Delta,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Format
  )

  $Version = [int]$Format.InternalStructureVersion
  if ($Delta.Contains('MinimumVersion') -and $Version -lt [int]$Delta.MinimumVersion) { return $false }
  if ($Delta.Contains('MaximumVersion') -and $Version -gt [int]$Delta.MaximumVersion) { return $false }
  if ($Delta.Contains('CharacterMode') -and $Format.CharacterMode -cne $Delta.CharacterMode) { return $false }
  if ($Delta.Contains('EditionId') -and $Format.EditionId -cne $Delta.EditionId) { return $false }
  return $true
}

function ConvertTo-InnoCatalogReleaseNumber {
  param ([int]$InternalStructureVersion)
  # Seven-series rows append two digits for the setup-data revision.
  if ($InternalStructureVersion -ge 700000) { return [int][Math]::Floor($InternalStructureVersion / 100) }
  return $InternalStructureVersion
}

function Resolve-InnoCatalogFormat {
  <#
  .SYNOPSIS
    Resolve one exact catalog row into a complete parser layout.
  .DESCRIPTION
    Applies ordered record deltas to the selected format and projects named
    count, header-field, and file-entry schemas. Parsing functions consume the
    resolved properties and do not make version-threshold layout decisions.
  .PARAMETER Format
    Exact format row from InnoFormatCatalog.psd1.
  .PARAMETER LayoutResolution
    Evidence describing exact, ambiguous, or validated-nearest selection.
  .PARAMETER CandidateIds
    Exact format IDs that shared the observed signature and loader family.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][System.Collections.IDictionary]$Format,
    [string]$LayoutResolution = 'Exact',
    [string[]]$CandidateIds = @([string]$Format.Id)
  )

  $Resolved = Copy-InnoCatalogMap -InputObject $Format
  foreach ($DeltaGroupName in 'RouteDeltas', 'HeaderContentDeltas', 'RecordDeltas', 'RecordFamilyDeltas', 'HeaderFixedDeltas') {
    foreach ($Delta in $Script:InnoFormatCatalog[$DeltaGroupName]) {
      if (-not (Test-InnoCatalogDelta -Delta $Delta -Format $Format)) { continue }
      foreach ($Key in $Delta.Set.Keys) { $Resolved[$Key] = $Delta.Set[$Key] }
    }
  }

  # Inno 5.3.3 and later place SlicesPerDisk immediately before the two
  # one-byte uninstall-log and directory-warning enums. Inno 4.x has two
  # additional enums in that interval, so its exact offsets remain catalogued.
  if ($null -eq $Resolved.SlicesPerDiskOffset -and
    $null -ne $Resolved.PrivilegesRequiredOffset -and
    [int]$Resolved.PrivilegesRequiredOffset -ge 6) {
    $Resolved.SlicesPerDiskOffset = [int]$Resolved.PrivilegesRequiredOffset - 6
    $Resolved.SlicesPerDiskDefault = $null
    $Resolved.SupportsExternalDiskSlices = $true
  }

  $Resolved.VersionNumber = ConvertTo-InnoCatalogReleaseNumber $Format.InternalStructureVersion
  $Resolved.Edition = [string]$Script:InnoFormatCatalog.Editions[$Format.EditionId]
  $Resolved.StringEncoding = [string]$Format.CharacterMode
  $Resolved.HeaderCountNames = [string[]]@($Script:InnoFormatCatalog.HeaderCountSchemas[$Format.HeaderCountSchema])
  $Resolved.HeaderFields = [pscustomobject](Copy-InnoCatalogMap -InputObject $Script:InnoFormatCatalog.HeaderFieldSchemas[$Format.HeaderFieldSchema])
  $Resolved.FileEntryFields = [string[]]@($Script:InnoFormatCatalog.FileEntrySchemas[$Format.FileEntrySchema])
  if ($null -ne $Resolved.CompiledCodeStringIndex -and [int]$Resolved.CompiledCodeStringIndex -lt 0) {
    $Resolved.CompiledCodeStringIndex = [int]$Format.HeaderStringCount + [int]$Format.HeaderAnsiStringCount + [int]$Resolved.CompiledCodeStringIndex
  }
  $RecordFamilies = [ordered]@{}
  foreach ($Family in 'Language', 'CustomMessage', 'Permission', 'Type', 'Component', 'Task', 'Dir', 'ISSigKey', 'Icon', 'Ini', 'Registry', 'Delete', 'Run') {
    $SchemaProperty = "${Family}RecordSchema"
    $SchemaId = [string]$Resolved[$SchemaProperty]
    if ([string]::IsNullOrWhiteSpace($SchemaId) -or -not $Script:InnoFormatCatalog.RecordFamilySchemas.Contains($SchemaId)) {
      throw "Inno catalog format '$($Format.Id)' does not resolve a $Family record schema"
    }
    $Schema = Copy-InnoCatalogMap -InputObject $Script:InnoFormatCatalog.RecordFamilySchemas[$SchemaId]
    $Schema.Id = $SchemaId
    $Schema.CountField = switch ($Family) {
      'Language' { 'NumLanguageEntries' }
      'CustomMessage' { 'NumCustomMessageEntries' }
      'Permission' { 'NumPermissionEntries' }
      'Type' { 'NumTypeEntries' }
      'Component' { 'NumComponentEntries' }
      'Task' { 'NumTaskEntries' }
      'Dir' { 'NumDirEntries' }
      'ISSigKey' { 'NumISSigKeyEntries' }
      'Icon' { 'NumIconEntries' }
      'Ini' { 'NumIniEntries' }
      'Registry' { 'NumRegistryEntries' }
      'Delete' { $null }
      'Run' { $null }
    }
    # ANSI editions serialize both the nominal String and AnsiString fields
    # with the active ANSI code page. Unicode editions retain the split.
    if ($Format.CharacterMode -eq 'Ansi') {
      $Schema.AnsiFields = [string[]]@($Schema.Fields) + [string[]]@($Schema.AnsiFields)
      $Schema.Fields = [string[]]@()
    } else {
      $Schema.Fields = [string[]]@($Schema.Fields)
      $Schema.AnsiFields = [string[]]@($Schema.AnsiFields)
    }
    $RecordFamilies[$Family] = [pscustomobject]$Schema
  }
  $Resolved.RecordFamilies = [pscustomobject]$RecordFamilies
  $Resolved.FileLocationFlagNames = [string[]]@($Script:InnoFormatCatalog.FileLocationFlagSchemas[$Resolved.FileLocationFlagSchema])
  $Resolved.FileLocationFlagSize = [int][Math]::Ceiling($Resolved.FileLocationFlagNames.Count / 8)
  $Resolved.EncryptionHeaderSize = $Resolved.HasEncryptionHeader ? $Script:INNO_ENCRYPTION_HEADER_SIZE_6500 : 0
  $Resolved.FileLocationDigestAlgorithm = [string]$Format.ChecksumRoute
  $Resolved.FileLocationDigestSize = switch ($Format.ChecksumRoute) {
    'Adler32' { 4 }
    'CRC32' { 4 }
    'MD5' { 16 }
    'SHA1' { 20 }
    'SHA256' { 32 }
    default { throw "Unsupported Inno file-location checksum route: $($Format.ChecksumRoute)" }
  }
  $Resolved.FileLocationEntrySize = if ($Format.FileLocationSchema -eq 'location-adler') {
    41
  } else {
    8 + [int]$Resolved.FileLocationStartOffsetSize + 24 + [int]$Resolved.FileLocationDigestSize + 8 + 8 +
    $Resolved.FileLocationFlagSize + ($Resolved.FileLocationHasSign ? 1 : 0)
  }
  $Resolved.UsesLegacyCallInstructionTransform = $Format.CallTransformRoute -ne 'relative24-v3'
  $Resolved.LayoutResolution = $LayoutResolution
  $Resolved.CandidateIds = [string[]]@($CandidateIds)
  $Resolved.SupportStatus = $Format.Supported ? 'Supported' : 'Unsupported'
  return [pscustomobject]$Resolved
}

function Copy-InnoResolvedCatalogFormat {
  <#
  .SYNOPSIS
    Clone one pre-resolved Inno catalog descriptor for a parser operation.
  .DESCRIPTION
    Catalog descriptors are resolved on first use in this module. Each
    parse receives its own top-level object so fallback validation can update
    LayoutResolution without changing the shared descriptor or another parse.
  .PARAMETER Format
    Immutable module-scoped descriptor to clone.
  .PARAMETER LayoutResolution
    Selection evidence for this parse.
  .PARAMETER CandidateIds
    Catalog rows considered for the observed signature.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][pscustomobject]$Format,
    [Parameter(Mandatory)][string]$LayoutResolution,
    [Parameter(Mandatory)][string[]]$CandidateIds
  )

  $Copy = [ordered]@{}
  foreach ($Property in $Format.PSObject.Properties) {
    $Value = $Property.Value
    $Copy[$Property.Name] = if ($Value -is [array]) {
      @($Value)
    } elseif ($Value -is [System.Collections.IDictionary]) {
      Copy-InnoCatalogMap -InputObject $Value
    } elseif ($Value -is [pscustomobject]) {
      $Nested = [ordered]@{}
      foreach ($NestedProperty in $Value.PSObject.Properties) { $Nested[$NestedProperty.Name] = $NestedProperty.Value }
      [pscustomobject]$Nested
    } else {
      $Value
    }
  }
  $Copy.LayoutResolution = $LayoutResolution
  $Copy.CandidateIds = [string[]]@($CandidateIds)
  return [pscustomobject]$Copy
}

$Script:InnoResolvedFormats = [ordered]@{}

function Test-InnoResToolsEdition {
  <#
  .SYNOPSIS
    Detect the ResTools Inno fork from bounded Delphi PACKAGEINFO metadata.
  .PARAMETER Path
    Installer PE path; the file is read as data and is never loaded as code.
  #>
  [OutputType([bool])]
  param ([Parameter(Mandatory)][string]$Path)

  $Resource = Get-PEResourceInfo -Path $Path -MaximumResources 4096 |
    Where-Object { $_.TypeId -eq $Script:INNO_RT_RCDATA -and $_.Name -eq 'PACKAGEINFO' } |
    Select-Object -First 1
  if (-not $Resource -or $Resource.Size -lt 12 -or $Resource.Size -gt 1048576) { return $false }

  $Bytes = Read-PEResourceData -Resource $Resource -MaximumBytes 1048576
  $RequiresCount = [BitConverter]::ToInt32($Bytes, 4)
  if ($RequiresCount -lt 0 -or $RequiresCount -gt 65535) { return $false }
  $Cursor = 8
  for ($Index = 0; $Index -lt $RequiresCount; $Index++) {
    if ($Cursor + 2 -gt $Bytes.Length) { return $false }
    $End = $Cursor + 1
    while ($End -lt $Bytes.Length -and $Bytes[$End] -ne 0) { $End++ }
    if ($End -ge $Bytes.Length) { return $false }
    $Cursor = $End + 1
  }
  if ($Cursor + 4 -gt $Bytes.Length) { return $false }
  $ContainsCount = [BitConverter]::ToInt32($Bytes, $Cursor)
  if ($ContainsCount -lt 0 -or $ContainsCount -gt 65535) { return $false }
  $Cursor += 4
  for ($Index = 0; $Index -lt $ContainsCount; $Index++) {
    if ($Cursor + 3 -gt $Bytes.Length) { return $false }
    $NameStart = $Cursor + 2
    $End = $NameStart
    while ($End -lt $Bytes.Length -and $Bytes[$End] -ne 0) { $End++ }
    if ($End -ge $Bytes.Length) { return $false }
    $UnitName = [Text.Encoding]::ASCII.GetString($Bytes, $NameStart, $End - $NameStart)
    if ($UnitName.StartsWith('SetupLdr_D2009', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    $Cursor = $End + 1
  }
  return $false
}

function Import-InnoCallTransform {
  <#
  .SYNOPSIS
    Load the source-backed Inno CALL/JMP byte transform once
  #>
  $SourcePath = Join-Path $PSScriptRoot '..\..\Source\Managed\Inno\InnoCallTransform.cs'
  $null = Import-InstallerManagedSource -Path $SourcePath -TypeName 'Dumplings.InstallerParsers.InnoCallTransform'
}

function Get-InstallerCrc32 {
  <#
  .SYNOPSIS
    Calculate the CRC32 checksum for a byte array
  .PARAMETER Bytes
    The bytes to hash
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The bytes to hash')]
    [byte[]]$Bytes
  )

  process {
    return [BitConverter]::ToInt32([BitConverter]::GetBytes((Get-BinaryCrc32 -Bytes $Bytes)), 0)
  }
}

function Get-InnoResourceBytes {
  <#
  .SYNOPSIS
    Read a native PE resource from an Inno installer
  .PARAMETER Path
    The path to the installer
  .PARAMETER Id
    The integer resource ID
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The integer resource ID')]
    [int]$Id
  )

  $Resource = Get-PEResourceInfo -Path $Path |
    Where-Object { $_.TypeId -eq $Script:INNO_RT_RCDATA -and $_.Id -eq $Id } |
    Select-Object -First 1

  # Require the exact RCDATA type/ID pair used by the loader. Arbitrary resource
  # bytes are not accepted as offset-table or setup metadata evidence.
  if (-not $Resource) { throw 'The requested Inno resource could not be found.' }
  return , (Read-PEResourceData -Resource $Resource -MaximumBytes 1048576)
}

function Read-InnoOffsetTableInteger {
  <#
  .SYNOPSIS
    Read one little-endian integer from a loader-table byte range.
  .PARAMETER Bytes
    Complete loader-table bytes.
  .PARAMETER Offset
    Table-relative field offset.
  .PARAMETER Size
    Integer width in bytes.
  .PARAMETER Signed
    Interpret an eight-byte field as signed, matching modern Inno records.
  #>
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][int]$Offset,
    [Parameter(Mandatory)][ValidateSet(4, 8)][int]$Size,
    [switch]$Signed
  )

  if ($Offset -lt 0 -or $Offset -gt $Bytes.Length - $Size) { throw 'The Inno Setup offset-table integer is outside the record' }
  if ($Size -eq 4) { return [BitConverter]::ToUInt32($Bytes, $Offset) }
  if ($Signed) { return [BitConverter]::ToInt64($Bytes, $Offset) }
  return [BitConverter]::ToUInt64($Bytes, $Offset)
}

function Get-InnoOffsetTable {
  <#
  .SYNOPSIS
    Read and validate the Inno Setup loader offset table
  .PARAMETER Path
    The path to the installer
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path
  )

  $InstallerPath = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
  $InstallerLength = (Get-Item -LiteralPath $InstallerPath -Force).Length
  $Bytes = $null
  try { $Bytes = Get-InnoResourceBytes -Path $InstallerPath -Id $Script:INNO_SETUP_LDR_OFFSET_TABLE_RESOURCE } catch { }

  if ($Bytes) {
    if ($Bytes.Length -lt 16) { throw 'The Inno Setup resource offset table is truncated' }
    $Identifier = [Text.Encoding]::ASCII.GetString($Bytes, 0, 12)
    if ($Identifier -ne $Script:INNO_OFFSET_TABLE_ID) { throw 'The Inno Setup resource offset table identifier is invalid' }
    $Version = [BitConverter]::ToUInt32($Bytes, 12)

    # Resource v1 stores 32-bit offsets. Resource v2 widens persisted sizes and
    # offsets to 64 bits; both records protect every preceding byte with CRC32.
    $Route = $Script:InnoResourceOffsetTableRoutes[[int]$Version]
    if (-not $Route) { throw "Unsupported Inno Setup resource offset table version: $Version" }
    if ($Bytes.Length -lt $Route.MinimumSize) { throw 'The Inno Setup resource offset table is truncated' }
    if ([BitConverter]::ToUInt32($Bytes, $Route.CrcOffset) -ne (Get-BinaryCrc32 -Bytes $Bytes -Offset 0 -Count $Route.CrcLength)) {
      throw 'The Inno Setup resource offset table CRC is invalid'
    }
    $Result = [pscustomobject]@{
      Version     = [int]$Version
      LoaderRoute = $Route.Route
      TotalSize   = Read-InnoOffsetTableInteger -Bytes $Bytes -Offset $Route.TotalSizeOffset -Size $Route.IntegerSize -Signed:$Route.Signed
      Offset0     = Read-InnoOffsetTableInteger -Bytes $Bytes -Offset $Route.Offset0Offset -Size $Route.IntegerSize -Signed:$Route.Signed
      Offset1     = Read-InnoOffsetTableInteger -Bytes $Bytes -Offset $Route.Offset1Offset -Size $Route.IntegerSize -Signed:$Route.Signed
    }
  } else {
    # Loaders before 5.1.2 store an ID and complemented offset-table pointer at
    # absolute file offset 0x30. The table's 12-byte magic selects S02-S07.
    $Stream = [IO.File]::Open($InstallerPath, 'Open', 'Read', 'ReadWrite')
    try {
      if ($Stream.Length -lt $Script:INNO_LEGACY_LOADER_HEADER_OFFSET + 12) {
        throw 'The file does not contain an Inno Setup loader header'
      }
      $Header = Read-BinaryBytes -Stream $Stream -Offset $Script:INNO_LEGACY_LOADER_HEADER_OFFSET -Count 12
      $HeaderId = [BitConverter]::ToUInt32($Header, 0)
      $TableOffset = [BitConverter]::ToUInt32($Header, 4)
      $Complement = [BitConverter]::ToUInt32($Header, 8)
      if ($HeaderId -ne $Script:INNO_LEGACY_LOADER_HEADER_ID -or $Complement -ne ((-bnot $TableOffset) -band 0xFFFFFFFFL)) {
        throw 'The file does not contain a valid legacy Inno Setup loader pointer'
      }
      if ($TableOffset -gt $Stream.Length - 40) { throw 'The legacy Inno Setup offset table is outside the installer' }
      $Bytes = Read-BinaryBytes -Stream $Stream -Offset $TableOffset -Count ([int][Math]::Min(64, $Stream.Length - $TableOffset))
    } finally { $Stream.Dispose() }

    $IdentifierPrefix = [Text.Encoding]::ASCII.GetString($Bytes, 0, 8)
    $LoaderRoute = $Script:INNO_LEGACY_OFFSET_TABLE_IDS[$IdentifierPrefix]
    if (-not $LoaderRoute) { throw 'The legacy Inno Setup offset table identifier is unsupported' }
    $ExpectedTail = [byte[]](0x87, 0x65, 0x56, 0x78)
    if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$Bytes[8..11], $ExpectedTail)) {
      throw 'The legacy Inno Setup offset table identifier is invalid'
    }

    $Route = $Script:InnoLegacyOffsetTableRoutes[$LoaderRoute]
    if (-not $Route -or $Bytes.Length -lt $Route.MinimumSize) { throw 'The legacy Inno Setup offset table is truncated' }
    if ($null -ne $Route.CrcOffset -and
      [BitConverter]::ToUInt32($Bytes, $Route.CrcOffset) -ne (Get-BinaryCrc32 -Bytes $Bytes -Offset 0 -Count $Route.CrcLength)) {
      throw "The legacy Inno Setup $LoaderRoute offset table CRC is invalid"
    }
    $Result = [pscustomobject]@{
      Version     = 0
      LoaderRoute = $LoaderRoute
      TotalSize   = Read-InnoOffsetTableInteger -Bytes $Bytes -Offset $Route.TotalSizeOffset -Size 4
      Offset0     = Read-InnoOffsetTableInteger -Bytes $Bytes -Offset $Route.Offset0Offset -Size 4
      Offset1     = Read-InnoOffsetTableInteger -Bytes $Bytes -Offset $Route.Offset1Offset -Size 4
    }
  }

  # TotalSize is the compiler-recorded minimum setup.exe size. Authenticode data
  # may follow it, but the embedded setup offsets must remain inside the file.
  if ($Result.TotalSize -le 0 -or $Result.TotalSize -gt $InstallerLength) {
    throw 'The Inno Setup offset table total size is invalid'
  }
  if ($Result.Offset0 -lt 0 -or $Result.Offset0 -gt $InstallerLength - $Script:INNO_SETUP_ID_SIZE) {
    throw 'The Inno Setup primary data offset is outside the installer'
  }
  if ($Result.Offset1 -lt 0 -or ($Result.Offset1 -ne 0 -and $Result.Offset1 -ge $InstallerLength)) {
    throw 'The Inno Setup secondary data offset is outside the installer'
  }

  return $Result
}

function Get-InnoVersionNumber {
  <#
  .SYNOPSIS
    Convert an Inno Setup signature version string to its numeric form
  .PARAMETER Version
    The version string from the setup signature
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The version string from the setup signature')]
    [string]$Version
  )

  $Match = [regex]::Match($Version, '^(\d+)\.(\d+)\.(\d+)')
  if (-not $Match.Success) { throw "Unsupported Inno Setup signature version: $Version" }

  return ([int]$Match.Groups[1].Value * 1000) + ([int]$Match.Groups[2].Value * 100) + [int]$Match.Groups[3].Value
}

function Get-InnoSignatureInfo {
  <#
  .SYNOPSIS
    Read and classify the 64-byte Inno setup-data signature.
  .PARAMETER Path
    Installer path used for bounded signature and optional ResTools metadata reads.
  .PARAMETER OffsetTable
    Validated loader offsets identifying the setup-data and loader family.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$OffsetTable
  )

  $Stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
  try {
    $Bytes = Read-BinaryBytes -Stream $Stream -Offset $OffsetTable.Offset0 -Count $Script:INNO_SETUP_ID_SIZE
  } finally { $Stream.Dispose() }
  $Signature = [Text.Encoding]::ASCII.GetString($Bytes).Trim([char]0)
  $Match = [regex]::Match($Signature, $Script:INNO_SIGNATURE_PATTERN)
  if (-not $Match.Success) { throw 'The file is not a recognized Inno Setup installer' }

  $VersionText = $Match.Groups['Version'].Value
  $VersionNumber = Get-InnoVersionNumber -Version $VersionText
  $IsISX = $Match.Groups['Suffix'].Value.IndexOf('with ISX', [StringComparison]::OrdinalIgnoreCase) -ge 0
  $CharacterMode = if ($Match.Groups['Unicode'].Success -or $VersionNumber -ge 6300) { 'Unicode' } else { 'Ansi' }
  $EditionId = if ($IsISX) {
    'isx'
  } elseif ($Match.Groups['Prefix'].Value -eq 'My Inno Setup Extensions Setup Data') {
    'myinno'
  } elseif (Test-InnoResToolsEdition -Path $Path) {
    'restools'
  } else {
    'official'
  }

  [pscustomobject]@{
    Signature     = $Signature
    VersionText   = $VersionText
    VersionNumber = $VersionNumber
    EditionId     = $EditionId
    Edition       = [string]$Script:InnoFormatCatalog.Editions[$EditionId]
    CharacterMode = $CharacterMode
    IsISX         = $IsISX
  }
}

function Get-InnoLayout {
  <#
  .SYNOPSIS
    Select and resolve a catalogued Inno format layout.
  .DESCRIPTION
    Exact signatures are preferred. Unknown future signatures may select only
    the nearest older row with the same edition, character mode, and loader
    family; callers must validate all metadata boundaries before accepting that
    provisional selection.
  .PARAMETER SignatureInfo
    Parsed setup-data signature and edition evidence.
  .PARAMETER LoaderRoute
    Loader family proven by the offset-table structure.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][pscustomobject]$SignatureInfo,
    [Parameter(Mandatory)][string]$LoaderRoute
  )

  if ($SignatureInfo.IsISX) {
    return [pscustomobject]@{
      Id                       = 'isx-unsupported'
      InternalStructureVersion = $SignatureInfo.VersionNumber
      VersionNumber            = $SignatureInfo.VersionNumber
      Signature                = $SignatureInfo.Signature
      EditionId                = 'isx'
      Edition                  = $Script:InnoFormatCatalog.Editions.isx
      CharacterMode            = $SignatureInfo.CharacterMode
      LoaderRoute              = $LoaderRoute
      LayoutResolution         = 'UnsupportedEdition'
      SupportStatus            = 'Unsupported'
      CandidateIds             = [string[]]@()
    }
  }

  $Exact = @($Script:InnoFormatCatalog.Formats | Where-Object {
      $_.Signature -ceq $SignatureInfo.Signature -and
      $_.EditionId -ceq $SignatureInfo.EditionId -and
      $_.CharacterMode -ceq $SignatureInfo.CharacterMode -and
      $_.LoaderRoute -ceq $LoaderRoute
    })
  if ($Exact.Count -gt 0) {
    # Several innounp StructList rows are aliases: their Pascal structure units
    # differ only in version constants while retaining one setup-data signature.
    # innounp selects the first matching structure, so use the lowest catalog
    # structure as the canonical route and retain every alias ID as evidence.
    $Selected = $Exact | Sort-Object InternalStructureVersion | Select-Object -First 1
    $Resolution = $Exact.Count -eq 1 ? 'Exact' : 'ExactSignatureAlias'
    $CandidateIds = @($Exact.Id)
  } else {
    $Selected = $Script:InnoFormatCatalog.Formats | Where-Object {
      $_.EditionId -ceq $SignatureInfo.EditionId -and
      $_.CharacterMode -ceq $SignatureInfo.CharacterMode -and
      $_.LoaderRoute -ceq $LoaderRoute -and
      (ConvertTo-InnoCatalogReleaseNumber $_.InternalStructureVersion) -le $SignatureInfo.VersionNumber
    } | Sort-Object InternalStructureVersion -Descending | Select-Object -First 1
    if (-not $Selected) {
      throw "No Inno format descriptor matches edition '$($SignatureInfo.Edition)', mode '$($SignatureInfo.CharacterMode)', and loader '$LoaderRoute'."
    }
    $Resolution = 'NearestOlderPendingValidation'
    $CandidateIds = @($Selected.Id)
  }

  # Resolving historical rows dominates a fresh plugin import. Cache only
  # layouts used in this runspace; validation mutates the per-call copy.
  if (-not $Script:InnoResolvedFormats.Contains($Selected.Id)) {
    $Script:InnoResolvedFormats[$Selected.Id] = Resolve-InnoCatalogFormat -Format $Selected
  }
  return Copy-InnoResolvedCatalogFormat -Format $Script:InnoResolvedFormats[$Selected.Id] -LayoutResolution $Resolution -CandidateIds $CandidateIds
}

function Get-InnoAnalysisContext {
  <#
  .SYNOPSIS
    Parse the shared Inno loader and setup-header context once.
  .PARAMETER Path
    Resolved or relative path to the Inno Setup installer.
  .OUTPUTS
    Internal path, PE, offset-table, signature, catalog layout, and parsed-header evidence.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][string]$Path)

  $InstallerPath = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
  $OffsetTable = Get-InnoOffsetTable -Path $InstallerPath
  $SignatureInfo = Get-InnoSignatureInfo -Path $InstallerPath -OffsetTable $OffsetTable
  $Layout = Get-InnoLayout -SignatureInfo $SignatureInfo -LoaderRoute $OffsetTable.LoaderRoute
  if ($Layout.SupportStatus -ne 'Supported') {
    throw "The Inno Setup edition '$($Layout.Edition)' is identified but its record layout is unsupported."
  }
  $ParsedLayout = Resolve-InnoParsedLayout -Path $InstallerPath -OffsetTable $OffsetTable -Layout $Layout

  return [pscustomobject][ordered]@{
    Path           = $InstallerPath
    PEInfo         = Get-InnoPEInfo -Path $InstallerPath
    OffsetTable    = $OffsetTable
    SignatureInfo  = $SignatureInfo
    Layout         = $ParsedLayout.Layout
    ParsedLayout   = $ParsedLayout
    CatalogVersion = $Script:InnoFormatCatalog.CatalogVersion
  }
}

function Get-InnoAnsiEncoding {
  <#
  .SYNOPSIS
    Get the active ANSI code page used by legacy Inno Setup installers
  #>
  [OutputType([System.Text.Encoding])]
  param ()

  return [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage)
}

function Read-InnoReaderStrings {
  <#
  .SYNOPSIS
    Read a sequence of serialized Inno Setup strings from a binary reader
  .PARAMETER Reader
    The binary reader positioned at the first serialized string
  .PARAMETER Count
    The number of strings to read
  .PARAMETER Encoding
    The encoding used by the serialized strings
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The binary reader positioned at the first serialized string')]
    [System.IO.BinaryReader]$Reader,

    [Parameter(Mandatory, HelpMessage = 'The number of strings to read')]
    [int]$Count,

    [Parameter(Mandatory, HelpMessage = 'The encoding used by the serialized strings')]
    [System.Text.Encoding]$Encoding,

    [Parameter(HelpMessage = 'The maximum serialized byte length of one string')]
    [ValidateRange(0, [int]::MaxValue)]
    [int]$MaximumLength = $Script:INNO_MAX_DECOMPRESSED_BLOCK_SIZE
  )

  $Values = [System.Collections.Generic.List[string]]::new()

  for ($i = 0; $i -lt $Count; $i++) {
    $Length = $Reader.ReadInt32()
    if ($Length -lt 0 -or $Length -gt $MaximumLength -or $Length -gt ($Reader.BaseStream.Length - $Reader.BaseStream.Position)) {
      throw 'The Inno Setup header string length is invalid'
    }

    if ($Length -eq 0) {
      $Values.Add('')
    } else {
      $Values.Add($Encoding.GetString($Reader.ReadBytes($Length)))
    }
  }

  return $Values.ToArray()
}

function Test-InnoCompressedBlockHeader {
  <#
  .SYNOPSIS
    Validate the compressed block header that precedes the setup header stream
  .PARAMETER Reader
    The binary reader for the installer
  .PARAMETER Offset
    The candidate compressed block offset
  .PARAMETER UsesInt64BlockHeader
    Whether the block header stores the size as Int64
  .PARAMETER FileLength
    The installer file length
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The binary reader for the installer')]
    [System.IO.BinaryReader]$Reader,

    [Parameter(Mandatory, HelpMessage = 'The candidate compressed block offset')]
    [long]$Offset,

    [Parameter(Mandatory, HelpMessage = 'Whether the block header stores the size as Int64')]
    [bool]$UsesInt64BlockHeader,

    [Parameter(Mandatory, HelpMessage = 'The installer file length')]
    [long]$FileLength
  )

  $HeaderLength = $UsesInt64BlockHeader ? 9 : 5
  if ($Offset + 4 + $HeaderLength -gt $FileLength) { return }

  # The CRC covers only the size/compressed flag header. Payload chunks carry
  # their own CRC records and are validated separately during block reading.
  $Reader.BaseStream.Seek($Offset, 'Begin') | Out-Null
  $StoredCrc = $Reader.ReadInt32()
  $HeaderBytes = $Reader.ReadBytes($HeaderLength)
  if ($HeaderBytes.Length -ne $HeaderLength) { return }
  if ($StoredCrc -ne (Get-InstallerCrc32 -Bytes $HeaderBytes)) { return }

  $StoredSize = if ($UsesInt64BlockHeader) {
    [System.BitConverter]::ToInt64($HeaderBytes, 0)
  } else {
    [System.BitConverter]::ToUInt32($HeaderBytes, 0)
  }

  $AvailableStoredBytes = $FileLength - $Offset - 4 - $HeaderLength
  if (
    $StoredSize -lt 5 -or
    $StoredSize -gt $Script:INNO_MAX_DECOMPRESSED_BLOCK_SIZE -or
    $StoredSize -gt $AvailableStoredBytes
  ) { return }

  return [pscustomobject]@{
    HeaderOffset = $Offset
    HeaderLength = $HeaderLength
    StoredSize   = $StoredSize
    Compressed   = [bool]$HeaderBytes[$HeaderLength - 1]
  }
}

function Expand-InnoLzmaBytes {
  <#
  .SYNOPSIS
    Expand a raw LZMA buffer stored by Inno Setup
  .PARAMETER Bytes
    The raw buffer containing the 5-byte LZMA properties prefix followed by compressed data
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The raw buffer containing the 5-byte LZMA properties prefix followed by compressed data')]
    [byte[]]$Bytes
  )

  if ($Bytes.Length -lt 6) { throw 'The Inno Setup LZMA stream is too small' }

  $Properties = [byte[]]::new(5)
  [System.Buffer]::BlockCopy($Bytes, 0, $Properties, 0, $Properties.Length)
  $CompressedStream = [System.IO.MemoryStream]::new($Bytes, 5, $Bytes.Length - 5, $false)

  try {
    return , (Expand-InstallerCompressedStream -Algorithm Lzma -Stream $CompressedStream -AsByteArray -MaximumBytes $Script:INNO_MAX_DECOMPRESSED_BLOCK_SIZE -Properties $Properties)
  } finally {
    $CompressedStream.Dispose()
  }
}

function Expand-InnoLzma2Bytes {
  <#
  .SYNOPSIS
    Expand a raw LZMA2 buffer stored by Inno Setup
  .PARAMETER Bytes
    The raw buffer containing the 1-byte LZMA2 properties prefix followed by compressed data
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The raw buffer containing the 1-byte LZMA2 properties prefix followed by compressed data')]
    [byte[]]$Bytes
  )

  if ($Bytes.Length -lt 2) { throw 'The Inno Setup LZMA2 stream is too small' }

  $Properties = [byte[]]::new(1)
  $Properties[0] = $Bytes[0]
  $CompressedStream = [System.IO.MemoryStream]::new($Bytes, 1, $Bytes.Length - 1, $false)

  try {
    return , (Expand-InstallerCompressedStream -Algorithm Lzma2 -Stream $CompressedStream -AsByteArray -MaximumBytes $Script:INNO_MAX_DECOMPRESSED_BLOCK_SIZE -Properties $Properties)
  } finally {
    $CompressedStream.Dispose()
  }
}

function Read-InnoCompressedBlock {
  <#
  .SYNOPSIS
    Read and decompress a chunked Inno Setup block
  .PARAMETER Reader
    The binary reader for the installer
  .PARAMETER BlockHeader
    The parsed block header metadata
  .PARAMETER CompressionAlgorithm
    Decompressor selected independently from the chunk framing. Inno 4.0.9
    through 4.1.5 use this framing with zlib; later generations use LZMA.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The binary reader for the installer')]
    [System.IO.BinaryReader]$Reader,

    [Parameter(Mandatory, HelpMessage = 'The parsed block header metadata')]
    [pscustomobject]$BlockHeader,

    [ValidateSet('Lzma', 'Zlib')]
    [string]$CompressionAlgorithm = 'Lzma'
  )

  $Reader.BaseStream.Seek($BlockHeader.HeaderOffset + 4 + $BlockHeader.HeaderLength, 'Begin') | Out-Null

  $ChunkRecordSize = $Script:INNO_MAX_CHUNK_SIZE + 4
  $ChunkCount = [long][Math]::Ceiling([double]$BlockHeader.StoredSize / [double]$ChunkRecordSize)
  $RawLength = [long]$BlockHeader.StoredSize - ($ChunkCount * 4)
  if ($RawLength -le 0 -or $RawLength -gt [int]::MaxValue) {
    throw 'The Inno Setup compressed block payload size is invalid'
  }

  # StoredSize includes one CRC32 before each <=4 KiB chunk. Allocate one
  # payload buffer to avoid repeated growth and copying.
  $RawBytes = [byte[]]::new([int]$RawLength)
  $Remaining = [long]$BlockHeader.StoredSize
  $WriteOffset = 0

  # Verify each <=4 KiB chunk's CRC before reassembly. Reject the whole block
  # if any chunk fails.
  while ($Remaining -gt 0) {
    if ($Remaining -lt 5) { throw 'The Inno Setup compressed block contains a truncated chunk record' }
    $ChunkCrc = $Reader.ReadUInt32()
    $Remaining -= 4

    $ChunkLength = [int][Math]::Min($Script:INNO_MAX_CHUNK_SIZE, $Remaining)
    $TotalRead = 0
    while ($TotalRead -lt $ChunkLength) {
      $Read = $Reader.Read($RawBytes, $WriteOffset + $TotalRead, $ChunkLength - $TotalRead)
      if ($Read -le 0) { throw 'The Inno Setup compressed block is truncated' }
      $TotalRead += $Read
    }
    if ($ChunkCrc -ne (Get-BinaryCrc32 -Bytes $RawBytes -Offset $WriteOffset -Count $ChunkLength)) {
      throw 'The Inno Setup compressed block chunk CRC is invalid'
    }

    $WriteOffset += $ChunkLength
    $Remaining -= $ChunkLength
  }
  if ($WriteOffset -ne $RawBytes.Length) { throw 'The Inno Setup compressed block payload length is invalid' }

  $BlockBytes = if ($BlockHeader.Compressed -and $CompressionAlgorithm -eq 'Lzma') {
    , (Expand-InnoLzmaBytes -Bytes $RawBytes)
  } elseif ($BlockHeader.Compressed) {
    $InputStream = [IO.MemoryStream]::new($RawBytes, $false)
    try {
      , (Expand-InstallerCompressedStream -Algorithm Zlib -Stream $InputStream -AsByteArray -MaximumBytes $Script:INNO_MAX_DECOMPRESSED_BLOCK_SIZE)
    } finally {
      $InputStream.Dispose()
    }
  } else {
    , $RawBytes
  }

  return [pscustomobject]@{
    HeaderOffset = $BlockHeader.HeaderOffset
    HeaderLength = $BlockHeader.HeaderLength
    StoredSize   = $BlockHeader.StoredSize
    Compressed   = $BlockHeader.Compressed
    NextOffset   = $BlockHeader.HeaderOffset + 4 + $BlockHeader.HeaderLength + $BlockHeader.StoredSize
    Bytes        = $BlockBytes
  }
}

function Read-InnoLegacyCompressedBlock {
  <#
  .SYNOPSIS
    Read the CRC-framed zlib/stored metadata block used through Inno 4.0.8.
  .PARAMETER Reader
    Installer reader. The function seeks to BlockOffset and leaves the reader at the next block.
  .PARAMETER BlockOffset
    Absolute file offset of the header CRC.
  .PARAMETER MaximumBytes
    Maximum accepted compressed and decompressed metadata size.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][IO.BinaryReader]$Reader,
    [Parameter(Mandatory)][long]$BlockOffset,
    [ValidateRange(1, [int]::MaxValue)][int]$MaximumBytes = $Script:INNO_MAX_DECOMPRESSED_BLOCK_SIZE
  )

  if ($BlockOffset -lt 0 -or $BlockOffset -gt $Reader.BaseStream.Length - 12) {
    throw 'The legacy Inno metadata block header is outside the installer'
  }
  $Reader.BaseStream.Position = $BlockOffset
  $StoredHeaderCrc = $Reader.ReadUInt32()
  $Header = $Reader.ReadBytes(8)
  if ($Header.Length -ne 8 -or $StoredHeaderCrc -ne (Get-BinaryCrc32 -Bytes $Header)) {
    throw 'The legacy Inno metadata block header CRC is invalid'
  }
  $CompressedSize = [BitConverter]::ToInt32($Header, 0)
  $UncompressedSize = [BitConverter]::ToInt32($Header, 4)
  $Compressed = $CompressedSize -ne -1
  $StoredDataSize = $Compressed ? $CompressedSize : $UncompressedSize
  if ($StoredDataSize -le 0 -or $StoredDataSize -gt $MaximumBytes -or $UncompressedSize -le 0 -or $UncompressedSize -gt $MaximumBytes) {
    throw 'The legacy Inno metadata block sizes are invalid'
  }

  # Legacy StoredDataSize excludes each four-byte chunk CRC. Reassemble the
  # declared bytes while validating every <=4096-byte chunk independently.
  $ChunkCount = [long][Math]::Ceiling($StoredDataSize / [double]$Script:INNO_MAX_CHUNK_SIZE)
  $PhysicalSize = [long]$StoredDataSize + ($ChunkCount * 4)
  if ($PhysicalSize -gt $Reader.BaseStream.Length - $Reader.BaseStream.Position) {
    throw 'The legacy Inno metadata block is truncated'
  }
  $Raw = [byte[]]::new($StoredDataSize)
  $WriteOffset = 0
  while ($WriteOffset -lt $Raw.Length) {
    $ChunkCrc = $Reader.ReadUInt32()
    $ChunkLength = [Math]::Min($Script:INNO_MAX_CHUNK_SIZE, $Raw.Length - $WriteOffset)
    $Read = $Reader.Read($Raw, $WriteOffset, $ChunkLength)
    if ($Read -ne $ChunkLength) { throw 'The legacy Inno metadata chunk is truncated' }
    if ($ChunkCrc -ne (Get-BinaryCrc32 -Bytes $Raw -Offset $WriteOffset -Count $ChunkLength)) {
      throw 'The legacy Inno metadata chunk CRC is invalid'
    }
    $WriteOffset += $ChunkLength
  }

  $Bytes = if ($Compressed) {
    $InputStream = [IO.MemoryStream]::new($Raw, $false)
    try {
      , (Expand-InstallerCompressedStream -Algorithm Zlib -Stream $InputStream -AsByteArray -MaximumBytes $MaximumBytes -UncompressedSize $UncompressedSize)
    } finally { $InputStream.Dispose() }
  } else {
    , $Raw
  }

  [pscustomobject]@{
    HeaderOffset     = $BlockOffset
    HeaderLength     = 8
    StoredSize       = $StoredDataSize
    UncompressedSize = $UncompressedSize
    Compressed       = $Compressed
    NextOffset       = $BlockOffset + 12 + $PhysicalSize
    Bytes            = $Bytes
  }
}

$Script:InnoMetadataRouteHandlers = @{
  'legacy-zlib32'  = {
    param([IO.BinaryReader]$Reader, [long]$Offset)
    Read-InnoLegacyCompressedBlock -Reader $Reader -BlockOffset $Offset
  }
  'chunked-zlib32' = {
    param([IO.BinaryReader]$Reader, [long]$Offset)
    $Header = Test-InnoCompressedBlockHeader -Reader $Reader -Offset $Offset -UsesInt64BlockHeader $false -FileLength $Reader.BaseStream.Length
    if (-not $Header) { throw 'The Inno Setup zlib metadata block header is invalid' }
    Read-InnoCompressedBlock -Reader $Reader -BlockHeader $Header -CompressionAlgorithm Zlib
  }
  'chunked32'      = {
    param([IO.BinaryReader]$Reader, [long]$Offset)
    $Header = Test-InnoCompressedBlockHeader -Reader $Reader -Offset $Offset -UsesInt64BlockHeader $false -FileLength $Reader.BaseStream.Length
    if (-not $Header) { throw 'The Inno Setup 32-bit metadata block header is invalid' }
    Read-InnoCompressedBlock -Reader $Reader -BlockHeader $Header
  }
  'chunked64'      = {
    param([IO.BinaryReader]$Reader, [long]$Offset)
    $Header = Test-InnoCompressedBlockHeader -Reader $Reader -Offset $Offset -UsesInt64BlockHeader $true -FileLength $Reader.BaseStream.Length
    if (-not $Header) { throw 'The Inno Setup 64-bit metadata block header is invalid' }
    Read-InnoCompressedBlock -Reader $Reader -BlockHeader $Header
  }
}

function Read-InnoMetadataBlock {
  <#
  .SYNOPSIS
    Dispatch one metadata block through the catalog-selected framing route.
  .PARAMETER Reader
    Installer reader; it is caller-owned and is not disposed.
  .PARAMETER Offset
    Absolute file offset of the framing header.
  .PARAMETER Layout
    Resolved catalog layout containing MetadataRoute.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][IO.BinaryReader]$Reader,
    [Parameter(Mandatory)][long]$Offset,
    [Parameter(Mandatory)][pscustomobject]$Layout
  )

  $Handler = $Script:InnoMetadataRouteHandlers[$Layout.MetadataRoute]
  if (-not $Handler) { throw "Unsupported Inno metadata framing route: $($Layout.MetadataRoute)" }
  return & $Handler $Reader $Offset
}

function Read-InnoSetupEncryptionHeader {
  <#
  .SYNOPSIS
    Read and validate the Inno Setup 6.5+ encryption header
  .PARAMETER Reader
    The binary reader positioned over the installer
  .PARAMETER Offset
    The offset of the encryption-header CRC
  .PARAMETER FileLength
    The complete installer length used for bounds checking
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The binary reader positioned over the installer')]
    [System.IO.BinaryReader]$Reader,

    [Parameter(Mandatory, HelpMessage = 'The offset of the encryption-header CRC')]
    [long]$Offset,

    [Parameter(Mandatory, HelpMessage = 'The complete installer length used for bounds checking')]
    [long]$FileLength
  )

  $RecordLength = 4 + $Script:INNO_ENCRYPTION_HEADER_SIZE_6500
  if ($Offset -lt 0 -or $Offset + $RecordLength -gt $FileLength) {
    throw 'The Inno Setup encryption header is truncated'
  }

  $Reader.BaseStream.Seek($Offset, 'Begin') | Out-Null
  $StoredCrc = $Reader.ReadInt32()
  $Bytes = $Reader.ReadBytes($Script:INNO_ENCRYPTION_HEADER_SIZE_6500)
  if ($Bytes.Length -ne $Script:INNO_ENCRYPTION_HEADER_SIZE_6500) {
    throw 'The Inno Setup encryption header is truncated'
  }
  if ($StoredCrc -ne (Get-InstallerCrc32 -Bytes $Bytes)) {
    throw 'The Inno Setup encryption header CRC is invalid'
  }

  $EncryptionUseValue = $Bytes[0]

  # EncryptionUse is a closed enum in the source record. Unknown values indicate
  # an unsupported layout rather than a future mode that can be guessed safely.
  $EncryptionUse = switch ($EncryptionUseValue) {
    0 { 'None' }
    1 { 'Files' }
    2 { 'Full' }
    default { throw "The Inno Setup encryption mode is invalid: $EncryptionUseValue" }
  }

  return [pscustomobject]@{
    EncryptionUse = $EncryptionUse
    KDFIterations = [System.BitConverter]::ToInt32($Bytes, 17)
    PasswordTest  = [System.BitConverter]::ToInt32($Bytes, 45)
    HeaderOffset  = $Offset
    NextOffset    = $Offset + $RecordLength
  }
}

