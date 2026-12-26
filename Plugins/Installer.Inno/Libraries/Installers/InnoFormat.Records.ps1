# SPDX-License-Identifier: GPL-3.0-or-later

function ConvertFrom-InnoVersion5FileLocationFlags {
  <#
  .SYNOPSIS
    Decode the flag bitset used by ANSI Inno Setup 5.x file location entries
  .PARAMETER Value
    The raw bitset value from the file location entry
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The raw bitset value from the file location entry')]
    [uint16]$Value
  )

  return [pscustomobject]@{
    VersionInfoValid         = [bool]($Value -band 0x0001)
    VersionInfoNotValid      = [bool]($Value -band 0x0002)
    TimeStampInUtc           = [bool]($Value -band 0x0004)
    IsUninstallExecutable    = [bool]($Value -band 0x0008)
    CallInstructionOptimized = [bool]($Value -band 0x0010)
    TouchApplied             = [bool]($Value -band 0x0020)
    ChunkEncrypted           = [bool]($Value -band 0x0040)
    ChunkCompressed          = [bool]($Value -band 0x0080)
    SolidBreak               = [bool]($Value -band 0x0100)
  }
}

function Get-InnoExtractionHeader {
  <#
  .SYNOPSIS
    Read the versioned entry counts needed for targeted Inno payload extraction
  .PARAMETER Bytes
    The decompressed first metadata block
  .PARAMETER Layout
    The source-backed Inno serialization layout
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The decompressed first metadata block')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The source-backed Inno serialization layout')]
    [pscustomobject]$Layout
  )

  $Stream = [System.IO.MemoryStream]::new($Bytes, $false)
  $Reader = [System.IO.BinaryReader]::new($Stream)
  try {
    $HeaderValues = switch ($Layout.StringEncoding) {
      'Unicode' {
        $Wide = Read-InnoReaderStrings -Reader $Reader -Count $Layout.HeaderStringCount -Encoding ([System.Text.Encoding]::Unicode)
        $null = Read-InnoReaderStrings -Reader $Reader -Count $Layout.HeaderAnsiStringCount -Encoding (Get-InnoAnsiEncoding)
        $Wide
      }
      'Ansi' {
        Read-InnoReaderStrings -Reader $Reader -Count ($Layout.HeaderStringCount + $Layout.HeaderAnsiStringCount) -Encoding (Get-InnoAnsiEncoding)
      }
      default { throw "Unsupported Inno Setup header string encoding: $($Layout.StringEncoding)" }
    }

    # Catalog rows identify exactly which ANSI generations serialize the
    # 256-bit LeadBytes set between strings and entry counts.
    if ($Layout.HasLeadBytes) {
      if ($Reader.BaseStream.Position + $Script:INNO_LEAD_BYTES_SIZE -gt $Reader.BaseStream.Length) {
        throw 'The Inno Setup header lead-byte set is truncated'
      }
      $Reader.BaseStream.Seek($Script:INNO_LEAD_BYTES_SIZE, 'Current') | Out-Null
    }

    $Counts = [ordered]@{}
    foreach ($CountName in $Layout.HeaderCountNames) {
      if ($Reader.BaseStream.Position + 4 -gt $Reader.BaseStream.Length) { throw 'The Inno Setup entry counts are truncated' }
      $Count = $Reader.ReadInt32()
      if ($Count -lt 0 -or $Count -gt 500000) { throw "The Inno Setup $CountName value is invalid: $Count" }
      $Counts[$CountName] = $Count
    }

    return [pscustomobject]@{
      HeaderValues = $HeaderValues
      Counts       = [pscustomobject]$Counts
      SearchOffset = [int]$Reader.BaseStream.Position
    }
  } finally {
    $Reader.Dispose()
    $Stream.Dispose()
  }
}

function Read-InnoFileEntryAtOffset {
  <#
  .SYNOPSIS
    Read the extraction-relevant prefix of one versioned Inno file entry
  .PARAMETER Bytes
    Bounded format record or payload bytes interpreted by this function; the input array is not modified.
  .PARAMETER Offset
    Byte offset in the coordinate system named by this function: absolute file, PE/resource, overlay, or record relative.
  .PARAMETER Layout
    Previously validated layout evidence containing the coordinate ranges needed by this operation.
  .PARAMETER FileLocationCount
    Declared record count or parser count limit; malformed or excessive counts are rejected.
  .PARAMETER SearchOffset
    First byte after setup-header strings and counts. Header strings before this
    boundary are never accepted as file-entry evidence.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][ValidateRange(0, [int]::MaxValue)][int]$Offset,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][ValidateRange(0, 500000)][int]$FileLocationCount
  )

  $Stream = [System.IO.MemoryStream]::new($Bytes, $false)
  $Reader = [System.IO.BinaryReader]::new($Stream)
  try {
    # Modern file entries are variable-length. Read the version-selected string
    # prefix, optional verification record, then validate its location index.
    $Reader.BaseStream.Position = $Offset
    $Encoding = $Layout.StringEncoding -eq 'Unicode' ? [System.Text.Encoding]::Unicode : (Get-InnoAnsiEncoding)
    $Strings = Read-InnoReaderStrings -Reader $Reader -Count $Layout.FileEntryStringCount -Encoding $Encoding -MaximumLength $Script:INNO_MAX_ENTRY_STRING_SIZE

    $VerificationAllowedKeys = $null
    $VerificationHash = $null
    $VerificationType = $null
    # Verification fields were added in newer generations and must not shift the
    # following fixed fields for older layouts.
    if ($Layout.FileEntryHasVerification) {
      $VerificationAllowedKeys = (Read-InnoReaderStrings -Reader $Reader -Count 1 -Encoding (Get-InnoAnsiEncoding) -MaximumLength $Script:INNO_MAX_ENTRY_STRING_SIZE)[0]
      $VerificationHash = $Reader.ReadBytes(32)
      if ($VerificationHash.Length -ne 32) { throw 'The Inno Setup file verification hash is truncated' }
      $VerificationType = $Reader.ReadByte()
      if ($VerificationType -gt 2) { throw "The Inno Setup file verification type is invalid: $VerificationType" }
    }

    if ($Reader.BaseStream.Position + $Layout.FileEntryVersionDataSize + 8 -gt $Reader.BaseStream.Length) {
      throw 'The Inno Setup file entry is truncated'
    }
    $Reader.BaseStream.Seek($Layout.FileEntryVersionDataSize, 'Current') | Out-Null # MinVersion + OnlyBelowVersion
    $LocationEntry = $Reader.ReadInt32()
    if ($LocationEntry -lt -1 -or $LocationEntry -ge $FileLocationCount) {
      throw "The Inno Setup file location index is invalid: $LocationEntry"
    }

    # Consume and validate the complete fixed tail so RecordEnd points exactly
    # at the next serialized file entry. This makes full table enumeration
    # source-backed rather than a search for unrelated file-name strings.
    $RemainingFixedBytes = 4 + $Layout.FileEntryExternalSizeSize +
    ($Layout.FileEntryHasCopyMode ? 1 : 0) + ($Layout.FileEntryHasPermissions ? 2 : 0) +
    ($Layout.FileEntryHasBitness ? 1 : 0) + $Layout.FileEntryOptionsSize + 1 +
    $Layout.FileEntryTrailingSize
    if ($Reader.BaseStream.Position + $RemainingFixedBytes -gt $Reader.BaseStream.Length) {
      throw 'The Inno Setup file entry fixed fields are truncated'
    }
    $Attribs = $Reader.ReadInt32()
    $ExternalSize = if ($Layout.FileEntryExternalSizeSize -eq 8) { $Reader.ReadInt64() } else { [long]$Reader.ReadInt32() }
    $CopyMode = if ($Layout.FileEntryHasCopyMode) { $Reader.ReadByte() } else { $null }
    $PermissionsEntry = if ($Layout.FileEntryHasPermissions) { $Reader.ReadInt16() } else { $null }
    $Bitness = if ($Layout.FileEntryHasBitness) { $Reader.ReadByte() } else { $null }
    $Options = $Reader.ReadBytes($Layout.FileEntryOptionsSize)
    $FileType = $Reader.ReadByte()
    if ($Layout.FileEntryTrailingSize -gt 0) {
      $Reader.BaseStream.Seek($Layout.FileEntryTrailingSize, 'Current') | Out-Null
    }

    return [pscustomobject]@{
      RecordOffset            = $Offset
      RecordEnd               = [int]$Reader.BaseStream.Position
      SourceFilename          = $Layout.FileEntryFields.Contains('SourceFilename') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'SourceFilename')] : $null
      DestName                = $Layout.FileEntryFields.Contains('DestName') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'DestName')] : $null
      InstallFontName         = $Layout.FileEntryFields.Contains('InstallFontName') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'InstallFontName')] : $null
      StrongAssemblyName      = $Layout.FileEntryFields.Contains('StrongAssemblyName') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'StrongAssemblyName')] : $null
      Components              = $Layout.FileEntryFields.Contains('Components') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'Components')] : $null
      Tasks                   = $Layout.FileEntryFields.Contains('Tasks') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'Tasks')] : $null
      Languages               = $Layout.FileEntryFields.Contains('Languages') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'Languages')] : $null
      Check                   = $Layout.FileEntryFields.Contains('Check') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'Check')] : $null
      AfterInstall            = $Layout.FileEntryFields.Contains('AfterInstall') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'AfterInstall')] : $null
      BeforeInstall           = $Layout.FileEntryFields.Contains('BeforeInstall') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'BeforeInstall')] : $null
      Excludes                = $Layout.FileEntryFields.Contains('Excludes') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'Excludes')] : $null
      DownloadISSigSource     = $Layout.FileEntryFields.Contains('DownloadISSigSource') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'DownloadISSigSource')] : $null
      DownloadUserName        = $Layout.FileEntryFields.Contains('DownloadUserName') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'DownloadUserName')] : $null
      DownloadPassword        = $Layout.FileEntryFields.Contains('DownloadPassword') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'DownloadPassword')] : $null
      ExtractArchivePassword  = $Layout.FileEntryFields.Contains('ExtractArchivePassword') ? $Strings[[Array]::IndexOf($Layout.FileEntryFields, 'ExtractArchivePassword')] : $null
      VerificationAllowedKeys = $VerificationAllowedKeys
      VerificationHash        = $VerificationHash
      VerificationType        = $VerificationType
      LocationEntry           = $LocationEntry
      Attribs                 = $Attribs
      ExternalSize            = $ExternalSize
      CopyMode                = $CopyMode
      PermissionsEntry        = $PermissionsEntry
      Bitness                 = $Bitness
      Options                 = $Options
      FileType                = $FileType
    }
  } finally {
    $Reader.Dispose()
    $Stream.Dispose()
  }
}

function Get-InnoFileEntries {
  <#
  .SYNOPSIS
    Enumerate the complete versioned Inno Setup file-entry table.
  .PARAMETER Bytes
    Decompressed first metadata block containing the header and serialized entry tables.
  .PARAMETER Layout
    Source-backed version layout describing strings, verification data, and packed option width.
  .PARAMETER Count
    Trusted NumFileEntries value from the setup header.
  .PARAMETER FileLocationCount
    Trusted NumFileLocationEntries value used to validate every location index.
  .PARAMETER SearchOffset
    First possible table offset, immediately after the serialized setup header counts.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][ValidateRange(0, 500000)][int]$Count,
    [Parameter(Mandatory)][ValidateRange(1, 500000)][int]$FileLocationCount,
    [Parameter(Mandatory)][ValidateRange(0, [int]::MaxValue)][int]$SearchOffset
  )

  if ($Count -eq 0) { return @() }
  if ($SearchOffset -ge $Bytes.Length - 4) { throw 'The Inno Setup file-entry table is outside the metadata block' }

  $CandidateLayouts = [Collections.Generic.List[object]]::new()
  $CandidateLayouts.Add($Layout)
  if ($Layout.VersionNumber -lt 5500 -and $Layout.FileEntryStringCount -eq 10) {
    # Some 5.3-era compilers use the pre-BeforeInstall nine-string entry while
    # retaining the newer setup-data signature. Keep this compatibility layout
    # local to table discovery and require a complete, coherent record chain.
    $CompatibilityLayout = $Layout | Select-Object -Property *
    $CompatibilityLayout.FileEntryStringCount = 9
    $CompatibilityLayout.FileEntryTrailingSize += 4
    $CandidateLayouts.Add($CompatibilityLayout)
  }

  $ConstantPrefix = $Layout.StringEncoding -eq 'Unicode' ? [byte[]](0x7B, 0x00) : [byte[]](0x7B)
  $ConstantOffsets = @(Find-BinaryPattern -Bytes $Bytes -Pattern $ConstantPrefix -StartOffset $SearchOffset -Maximum 4096)

  $TestCandidateOffsets = {
    param([int[]]$CandidateStarts, [pscustomobject]$CandidateLayout, [int]$CandidateFileLocationCount)

    foreach ($CandidateStart in $CandidateStarts) {
      if ($CandidateStart -lt $SearchOffset -or $CandidateStart -gt $Bytes.Length - 4) { continue }
      $FirstLength = [BitConverter]::ToInt32($Bytes, $CandidateStart)
      if ($FirstLength -lt 0 -or $FirstLength -gt $Script:INNO_MAX_ENTRY_STRING_SIZE -or
        $FirstLength -gt $Bytes.Length - $CandidateStart - 4 -or
        ($CandidateLayout.StringEncoding -eq 'Unicode' -and ($FirstLength % 2) -ne 0)) { continue }

      $Entries = [System.Collections.Generic.List[object]]::new($Count)
      $LocationIndexes = [System.Collections.Generic.HashSet[int]]::new()
      $Cursor = $CandidateStart
      $Valid = $true
      $EmbeddedCount = 0
      $NamedCount = 0
      for ($Index = 0; $Index -lt $Count; $Index++) {
        try {
          $Entry = Read-InnoFileEntryAtOffset -Bytes $Bytes -Offset $Cursor -Layout $CandidateLayout -FileLocationCount $CandidateFileLocationCount
        } catch {
          $Valid = $false
          break
        }
        if ($Entry.RecordEnd -le $Cursor) {
          $Valid = $false
          break
        }
        # Reject accidental chains through custom-message or language data. A
        # decoded path may be empty for compiler-generated records, but populated
        # source/destination fields must be printable text rather than replacement
        # characters introduced by decoding arbitrary bytes.
        foreach ($EntryPath in @($Entry.SourceFilename, $Entry.DestName)) {
          if ([string]::IsNullOrWhiteSpace($EntryPath)) { continue }
          if ($Script:InnoInvalidFilePathCharacter.IsMatch($EntryPath)) {
            $Valid = $false
            break
          }
        }
        if (-not $Valid) { break }
        $Entries.Add($Entry)
        if (-not [string]::IsNullOrWhiteSpace($Entry.SourceFilename) -or
          -not [string]::IsNullOrWhiteSpace($Entry.DestName)) { $NamedCount++ }
        if ($Entry.LocationEntry -ge 0) {
          $EmbeddedCount++
          $null = $LocationIndexes.Add($Entry.LocationEntry)
        }
        $Cursor = $Entry.RecordEnd
      }

      $MinimumDistinctLocations = [Math]::Min(2, $CandidateFileLocationCount)
      # Inno always emits an unnamed uninstaller file entry when uninstall
      # support is enabled. A minimal setup can therefore contain one named
      # payload and one valid unnamed compiler-generated entry.
      if ($Valid -and $Entries.Count -eq $Count -and $EmbeddedCount -gt 0 -and
        $NamedCount -ge 1 -and
        $LocationIndexes.Count -ge $MinimumDistinctLocations) {
        return [pscustomobject]@{ Entries = $Entries.ToArray() }
      }
    }
    return $null
  }

  foreach ($CandidateLayout in $CandidateLayouts) {
    # Inno can place an all-empty compiler-generated uninstaller record before
    # the first named payload. Evaluate empty and named anchors together in
    # offset order so a later named record cannot shift the table by one entry
    # and consume the first icon/INI record as a false final file record.
    $CandidateOffsets = [Collections.Generic.HashSet[int]]::new()
    $EmptyStringCount = $CandidateLayout.FileEntryStringCount + $CandidateLayout.FileEntryAnsiStringCount
    $EmptyPrefix = [byte[]]::new($EmptyStringCount * 4)
    foreach ($Offset in Find-BinaryPattern -Bytes $Bytes -Pattern $EmptyPrefix -StartOffset $SearchOffset -Maximum 4096) {
      $null = $CandidateOffsets.Add([int]$Offset)
    }
    foreach ($Offset in $ConstantOffsets) {
      if ($Offset -ge 4) { $null = $CandidateOffsets.Add([int]$Offset - 4) }
      if ($Offset -ge 8 -and [BitConverter]::ToInt32($Bytes, [int]$Offset - 8) -eq 0) {
        $null = $CandidateOffsets.Add([int]$Offset - 8)
      }
    }

    # DestName is the second string in every file record. Find populated
    # SourceFilename prefixes in one forward pass instead of walking backward
    # up to 16 KiB from every brace anchor. The resulting candidates still have
    # to consume the complete declared file table below.
    if ($ConstantOffsets.Count -gt 0) {
      Import-InnoCallTransform
      $MaximumCandidateOffset = [int]($ConstantOffsets | Measure-Object -Maximum).Maximum
      $DetectedOffsets = [Dumplings.InstallerParsers.InnoCallTransform]::FindLengthPrefixedSecondStringRecords(
        $Bytes,
        $SearchOffset,
        $MaximumCandidateOffset,
        [int[]]$ConstantOffsets,
        $CandidateLayout.StringEncoding -eq 'Unicode',
        $Script:INNO_MAX_FILE_ENTRY_PATH_SCAN,
        $Script:INNO_MAX_ENTRY_STRING_SIZE
      )
      foreach ($SourceOffset in $DetectedOffsets) {
        $null = $CandidateOffsets.Add($SourceOffset)
      }
    }
    # The first complete chain wins. Keep the ascending byte-offset order
    # without creating a PowerShell sort record for every candidate.
    $SortedOffsets = [int[]]::new($CandidateOffsets.Count)
    $CandidateOffsets.CopyTo($SortedOffsets)
    [Array]::Sort($SortedOffsets)
    $Match = & $TestCandidateOffsets $SortedOffsets $CandidateLayout $FileLocationCount
    if ($Match) { return $Match.Entries }
  }

  throw 'The complete Inno Setup file-entry table could not be located with the detected version layout'
}

function Read-InnoCatalogRecord {
  <#
  .SYNOPSIS
    Read one variable-length Inno metadata record using its resolved catalog schema.
  .PARAMETER Reader
    Reader positioned at the record's first serialized string. The function advances it to the next record.
  .PARAMETER Schema
    Resolved record schema containing ordered wide/ANSI fields and the packed fixed-tail size.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][System.IO.BinaryReader]$Reader,
    [Parameter(Mandatory)][pscustomobject]$Schema
  )

  $Start = [long]$Reader.BaseStream.Position
  $Values = [ordered]@{}
  $WideValues = Read-InnoReaderStrings -Reader $Reader -Count $Schema.Fields.Count -Encoding ([Text.Encoding]::Unicode) -MaximumLength $Script:INNO_MAX_ENTRY_STRING_SIZE
  for ($Index = 0; $Index -lt $Schema.Fields.Count; $Index++) { $Values[$Schema.Fields[$Index]] = $WideValues[$Index] }
  $AnsiValues = Read-InnoReaderStrings -Reader $Reader -Count $Schema.AnsiFields.Count -Encoding (Get-InnoAnsiEncoding) -MaximumLength $Script:INNO_MAX_ENTRY_STRING_SIZE
  for ($Index = 0; $Index -lt $Schema.AnsiFields.Count; $Index++) { $Values[$Schema.AnsiFields[$Index]] = $AnsiValues[$Index] }

  if ($Schema.FixedSize -lt 0 -or $Reader.BaseStream.Position + $Schema.FixedSize -gt $Reader.BaseStream.Length) {
    throw "The Inno Setup $($Schema.Id) record fixed tail is truncated"
  }
  $FixedBytes = $Reader.ReadBytes($Schema.FixedSize)
  return [pscustomobject]@{
    RecordOffset = $Start
    RecordEnd    = [long]$Reader.BaseStream.Position
    Values       = [pscustomobject]$Values
    FixedBytes   = $FixedBytes
  }
}

function Read-InnoCatalogRecordTable {
  <#
  .SYNOPSIS
    Read a bounded number of contiguous records selected by the format catalog.
  .PARAMETER Reader
    Reader positioned at the first record; it remains open and advances through the table.
  .PARAMETER Schema
    Resolved schema shared by every record in the table.
  .PARAMETER Count
    Trusted setup-header count, bounded to the parser-wide record limit.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][System.IO.BinaryReader]$Reader,
    [Parameter(Mandatory)][pscustomobject]$Schema,
    [Parameter(Mandatory)][ValidateRange(0, 500000)][int]$Count
  )

  if ($Count -eq 0) { return @() }
  if ($Schema.Id -eq 'absent') { throw 'The Inno Setup header declares records that are absent from the selected catalog format' }
  $Records = [Collections.Generic.List[object]]::new($Count)
  for ($Index = 0; $Index -lt $Count; $Index++) { $Records.Add((Read-InnoCatalogRecord -Reader $Reader -Schema $Schema)) }
  return $Records.ToArray()
}

function ConvertFrom-InnoRegistryRootKey {
  <#
  .SYNOPSIS
    Decode the UInt32 registry-root value serialized by the Inno compiler.
  .PARAMETER Value
    Raw little-endian root value, including the source-defined HKEY_AUTO value.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][uint32]$Value)

  $RootNames = @{
    ([uint32]0x00000001) = 'HKA'
    ([uint32]2147483648) = 'HKCR'
    ([uint32]2147483649) = 'HKCU'
    ([uint32]2147483650) = 'HKLM'
    ([uint32]2147483651) = 'HKU'
    ([uint32]2147483653) = 'HKCC'
  }
  if ($RootNames.ContainsKey($Value)) { return $RootNames[$Value] }
  return ('0x{0:X8}' -f $Value)
}

function ConvertFrom-InnoRegistryRecord {
  <#
  .SYNOPSIS
    Project a raw catalog registry record into deterministic registry-write evidence.
  .PARAMETER Record
    Record returned by Read-InnoCatalogRecord.
  .PARAMETER Schema
    Registry schema containing source-backed offsets in the packed fixed tail.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][pscustomobject]$Record,
    [Parameter(Mandatory)][pscustomobject]$Schema
  )

  $RootValue = [BitConverter]::ToUInt32($Record.FixedBytes, [int]$Schema.RootKeyOffset)
  $TypeValue = $Record.FixedBytes[[int]$Schema.TypeOffset]
  $Type = switch ($TypeValue) {
    0 { 'None' }
    1 { 'String' }
    2 { 'ExpandString' }
    3 { 'DWord' }
    4 { 'Binary' }
    5 { 'MultiString' }
    6 { 'QWord' }
    default { "Unknown($TypeValue)" }
  }
  return [pscustomobject][ordered]@{
    RootKey       = ConvertFrom-InnoRegistryRootKey -Value $RootValue
    RootKeyValue  = $RootValue
    Subkey        = $Record.Values.Subkey
    ValueName     = $Record.Values.ValueName
    ValueData     = $Record.Values.ValueData
    Type          = $Type
    TypeValue     = $TypeValue
    Components    = $Record.Values.Components
    Tasks         = $Record.Values.Tasks
    Languages     = $Record.Values.Languages
    Check         = $Record.Values.Check
    AfterInstall  = $Record.Values.AfterInstall
    BeforeInstall = $Record.Values.BeforeInstall
    Conditional   = -not [string]::IsNullOrWhiteSpace($Record.Values.Components) -or
    -not [string]::IsNullOrWhiteSpace($Record.Values.Tasks) -or
    -not [string]::IsNullOrWhiteSpace($Record.Values.Languages) -or
    -not [string]::IsNullOrWhiteSpace($Record.Values.Check)
    Options       = [byte[]]$Record.FixedBytes[[int]$Schema.OptionsOffset..($Record.FixedBytes.Length - 1)]
    RecordOffset  = $Record.RecordOffset
  }
}

function Get-InnoPostFileRecordInfo {
  <#
  .SYNOPSIS
    Parse all catalogued metadata tables that physically follow the file table.
  .PARAMETER Bytes
    Decompressed first metadata block.
  .PARAMETER Layout
    Resolved catalog layout containing record-family schemas.
  .PARAMETER Counts
    Validated setup-header entry counts.
  .PARAMETER FileEntries
    Complete file-entry table; its final boundary anchors the following tables.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][pscustomobject]$Counts,
    [Parameter(Mandatory)][pscustomobject[]]$FileEntries
  )

  if ($FileEntries.Count -eq 0) {
    return [pscustomobject]@{ IsResolved = $false; EndOffset = $null; Icons = @(); IniEntries = @(); RegistryEntries = @(); InstallDeleteEntries = @(); UninstallDeleteEntries = @(); RunEntries = @(); UninstallRunEntries = @() }
  }
  $Stream = [IO.MemoryStream]::new($Bytes, $false)
  $Reader = [IO.BinaryReader]::new($Stream)
  try {
    $Reader.BaseStream.Position = [long]$FileEntries[-1].RecordEnd
    $Icons = @(Read-InnoCatalogRecordTable -Reader $Reader -Schema $Layout.RecordFamilies.Icon -Count $Counts.NumIconEntries)
    $IniEntries = @(Read-InnoCatalogRecordTable -Reader $Reader -Schema $Layout.RecordFamilies.Ini -Count $Counts.NumIniEntries)
    $RegistryRecords = @(Read-InnoCatalogRecordTable -Reader $Reader -Schema $Layout.RecordFamilies.Registry -Count $Counts.NumRegistryEntries)
    $RegistryEntries = @($RegistryRecords | ForEach-Object { ConvertFrom-InnoRegistryRecord -Record $_ -Schema $Layout.RecordFamilies.Registry })
    $InstallDelete = @(Read-InnoCatalogRecordTable -Reader $Reader -Schema $Layout.RecordFamilies.Delete -Count $Counts.NumInstallDeleteEntries)
    $UninstallDelete = @(Read-InnoCatalogRecordTable -Reader $Reader -Schema $Layout.RecordFamilies.Delete -Count $Counts.NumUninstallDeleteEntries)
    $Run = @(Read-InnoCatalogRecordTable -Reader $Reader -Schema $Layout.RecordFamilies.Run -Count $Counts.NumRunEntries)
    $UninstallRun = @(Read-InnoCatalogRecordTable -Reader $Reader -Schema $Layout.RecordFamilies.Run -Count $Counts.NumUninstallRunEntries)
    return [pscustomobject]@{
      IsResolved             = $true
      EndOffset              = [long]$Reader.BaseStream.Position
      Icons                  = $Icons
      IniEntries             = $IniEntries
      RegistryEntries        = $RegistryEntries
      InstallDeleteEntries   = $InstallDelete
      UninstallDeleteEntries = $UninstallDelete
      RunEntries             = $Run
      UninstallRunEntries    = $UninstallRun
    }
  } finally {
    $Reader.Dispose()
    $Stream.Dispose()
  }
}

function Get-InnoRegistryAssociationInfo {
  <#
  .SYNOPSIS
    Derive literal file-extension and URL-protocol evidence from parsed registry records.
  .PARAMETER RegistryEntries
    Registry writes returned by Get-InnoPostFileRecordInfo.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][AllowEmptyCollection()][pscustomobject[]]$RegistryEntries)

  $Extensions = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $Protocols = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $ConditionalExtensions = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $ConditionalProtocols = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $ExtensionAssociations = [Collections.Generic.List[object]]::new()
  $ProtocolAssociations = [Collections.Generic.List[object]]::new()
  $ConditionalAssociations = [Collections.Generic.List[object]]::new()
  foreach ($Entry in $RegistryEntries) {
    $ClassesPath = if ($Entry.RootKey -eq 'HKCR') {
      [string]$Entry.Subkey
    } elseif ($Entry.RootKey -in @('HKCU', 'HKLM', 'HKA') -and $Entry.Subkey -match '^(?i)Software\\Classes\\(?<Path>.+)$') {
      $Matches.Path
    } else {
      $null
    }
    if ([string]::IsNullOrWhiteSpace($ClassesPath) -or $ClassesPath -match '\{code:') { continue }
    $FirstSegment = ($ClassesPath -split '\\', 2)[0]
    $Kind = if ($FirstSegment -match '^\.[A-Za-z0-9][A-Za-z0-9+_-]*$') {
      'FileExtension'
    } elseif ($Entry.ValueName -ieq 'URL Protocol' -and $FirstSegment -match '^[A-Za-z][A-Za-z0-9+.-]*$') {
      'Protocol'
    } else {
      $null
    }
    if (-not $Kind) { continue }

    $Name = $Kind -eq 'FileExtension' ? $FirstSegment.TrimStart('.').ToLowerInvariant() : $FirstSegment.ToLowerInvariant()
    # Inno Setup registers .myp as its project-source extension. It describes the
    # installer authoring tool rather than a file type handled by the installed app.
    if ($Kind -eq 'FileExtension' -and $Name -ieq 'myp') { continue }

    $Association = [pscustomobject][ordered]@{
      Kind         = $Kind
      Name         = $Name
      RootKey      = [string]$Entry.RootKey
      Subkey       = [string]$Entry.Subkey
      ValueName    = [string]$Entry.ValueName
      ValueData    = [string]$Entry.ValueData
      Conditional  = [bool]$Entry.Conditional
      Components   = [string]$Entry.Components
      Tasks        = [string]$Entry.Tasks
      Languages    = [string]$Entry.Languages
      Check        = [string]$Entry.Check
      RecordOffset = $Entry.RecordOffset
    }
    if ($Kind -eq 'FileExtension') {
      $ExtensionAssociations.Add($Association)
      $null = ($Entry.Conditional ? $ConditionalExtensions : $Extensions).Add($Name)
    } else {
      $ProtocolAssociations.Add($Association)
      $null = ($Entry.Conditional ? $ConditionalProtocols : $Protocols).Add($Name)
    }
    if ($Entry.Conditional) { $ConditionalAssociations.Add($Association) }
  }
  return [pscustomobject]@{
    FileExtensions                  = [string[]]@($Extensions | Sort-Object)
    Protocols                       = [string[]]@($Protocols | Sort-Object)
    ConditionalFileExtensions       = [string[]]@($ConditionalExtensions | Sort-Object)
    ConditionalProtocols            = [string[]]@($ConditionalProtocols | Sort-Object)
    FileExtensionAssociations       = [pscustomobject[]]$ExtensionAssociations.ToArray()
    ProtocolAssociations            = [pscustomobject[]]$ProtocolAssociations.ToArray()
    ConditionalRegistryAssociations = [pscustomobject[]]$ConditionalAssociations.ToArray()
  }
}

function Find-InnoFileEntry {
  <#
  .SYNOPSIS
    Locate exact named file entries without deserializing unrelated versioned tables
  .PARAMETER Bytes
    Bounded format record or payload bytes interpreted by this function; the input array is not modified.
  .PARAMETER Layout
    Previously validated layout evidence containing the coordinate ranges needed by this operation.
  .PARAMETER Name
    Exact name or wildcard used to select format records or payload entries.
  .PARAMETER FileLocationCount
    Declared record count or parser count limit; malformed or excessive counts are rejected.
  .PARAMETER Language
    Language or template selector applied to format metadata.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][ValidateRange(1, 500000)][int]$FileLocationCount,
    [Parameter(Mandatory)][ValidateRange(0, [int]::MaxValue)][int]$SearchOffset,
    [string]$Language
  )

  if ($Name.IndexOfAny([char[]]'*?[') -ge 0) {
    throw 'Static Inno file extraction currently requires an exact file name, not a wildcard pattern'
  }

  $Encoding = $Layout.StringEncoding -eq 'Unicode' ? [System.Text.Encoding]::Unicode : (Get-InnoAnsiEncoding)
  $NeedleValues = [System.Collections.Generic.List[string]]::new(4)
  $SeenNeedles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
  foreach ($NeedleValue in [string[]]@($Name, [System.IO.Path]::GetFileName($Name), $Name.ToLowerInvariant(), $Name.ToUpperInvariant())) {
    if (-not [string]::IsNullOrWhiteSpace($NeedleValue) -and $SeenNeedles.Add($NeedleValue)) {
      $NeedleValues.Add($NeedleValue)
    }
  }

  $TestCandidate = {
    param([int]$Start, [int]$LocationCount, [string]$SelectedLanguage)
    try {
      $Entry = Read-InnoFileEntryAtOffset -Bytes $Bytes -Offset $Start -Layout $Layout -FileLocationCount $LocationCount
    } catch {
      return $null
    }
    $CandidateNames = [string[]]@(
      $Entry.SourceFilename, $Entry.DestName,
      [System.IO.Path]::GetFileName($Entry.SourceFilename),
      [System.IO.Path]::GetFileName($Entry.DestName)
    )
    $MatchesName = $false
    foreach ($CandidateName in $CandidateNames) {
      if (-not [string]::IsNullOrWhiteSpace($CandidateName) -and
        ($CandidateName.Equals($Name, [System.StringComparison]::OrdinalIgnoreCase) -or
        $CandidateName.EndsWith("\$Name", [System.StringComparison]::OrdinalIgnoreCase))) {
        $MatchesName = $true
        break
      }
    }
    if (-not $MatchesName) { return $null }
    if (-not [string]::IsNullOrWhiteSpace($SelectedLanguage)) {
      $MatchesLanguage = $false
      foreach ($EntryLanguage in ($Entry.Languages -split '[,\s]+')) {
        if ($EntryLanguage.Equals($SelectedLanguage, [System.StringComparison]::OrdinalIgnoreCase)) {
          $MatchesLanguage = $true
          break
        }
      }
      if (-not $MatchesLanguage) { return $null }
    }
    return $Entry
  }

  $TestStringStart = {
    param([int]$StringStart, [int]$LocationCount, [string]$SelectedLanguage)

    # The exact string can be SourceFilename (the entry start) or DestName
    # (immediately after SourceFilename). Test both without scanning whole tables.
    $Entry = & $TestCandidate $StringStart $LocationCount $SelectedLanguage
    if ($Entry) { return $Entry }

    $MinimumStart = [Math]::Max($SearchOffset, $StringStart - $Script:INNO_MAX_FILE_ENTRY_PATH_SCAN)
    $PreviousMatches = 0
    for ($PreviousStart = $StringStart - 4; $PreviousStart -ge $MinimumStart; $PreviousStart--) {
      $ExpectedLength = $StringStart - $PreviousStart - 4
      if ($Bytes[$PreviousStart + 3] -ne 0 -or [System.BitConverter]::ToInt32($Bytes, $PreviousStart) -ne $ExpectedLength) { continue }
      if ($Layout.StringEncoding -eq 'Unicode' -and ($ExpectedLength % 2) -ne 0) { continue }
      $PreviousMatches++
      $Entry = & $TestCandidate $PreviousStart $LocationCount $SelectedLanguage
      if ($Entry) { return $Entry }
      if ($PreviousMatches -ge 8) { break }
    }
    return $null
  }

  # Prefer an exact serialized string. Inno commonly stores DestName as the
  # bare output name, making this path independent of unrelated name repeats.
  foreach ($NeedleValue in $NeedleValues) {
    $Needle = $Encoding.GetBytes($NeedleValue)
    if ($Needle.Length -eq 0) { continue }
    $SerializedNeedle = [byte[]]::new(4 + $Needle.Length)
    [System.BitConverter]::GetBytes($Needle.Length).CopyTo($SerializedNeedle, 0)
    $Needle.CopyTo($SerializedNeedle, 4)
    foreach ($StringStart in (Find-BinaryPattern -Bytes $Bytes -Pattern $SerializedNeedle -StartOffset $SearchOffset -Maximum 64)) {
      $Entry = & $TestStringStart ([int]$StringStart) $FileLocationCount $Language
      if ($Entry) { return $Entry }
    }
  }

  # If the name is only the final component of a serialized path, locate the
  # length field whose payload ends with the matched bytes, then test that field
  # as SourceFilename or DestName. The scan is bounded to a valid path-sized window.
  foreach ($NeedleValue in $NeedleValues) {
    $Needle = $Encoding.GetBytes($NeedleValue)
    if ($Needle.Length -eq 0) { continue }
    foreach ($Occurrence in (Find-BinaryPattern -Bytes $Bytes -Pattern $Needle -StartOffset $SearchOffset -Maximum 16)) {
      $StringEnd = [int]$Occurrence + $Needle.Length
      $MinimumStart = [Math]::Max($SearchOffset, $StringEnd - $Script:INNO_MAX_FILE_ENTRY_PATH_SCAN)
      for ($StringStart = $StringEnd - 4; $StringStart -ge $MinimumStart; $StringStart--) {
        $ExpectedLength = $StringEnd - $StringStart - 4
        if ($Bytes[$StringStart + 3] -ne 0 -or [System.BitConverter]::ToInt32($Bytes, $StringStart) -ne $ExpectedLength) { continue }
        if ($Layout.StringEncoding -eq 'Unicode' -and ($ExpectedLength % 2) -ne 0) { continue }
        $Entry = & $TestStringStart $StringStart $FileLocationCount $Language
        if ($Entry) { return $Entry }
      }
    }
  }

  throw "No valid Inno Setup file entry matched: $Name"
}

function ConvertFrom-InnoFileLocationFlags {
  <#
  .SYNOPSIS
    Decode a catalogued Inno file-location flag set.
  .PARAMETER Value
    Packed little-endian flag value read from the location record.
  .PARAMETER FlagNames
    Ordered semantic names whose array indexes are their persisted bit indexes.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][uint16]$Value,
    [Parameter(Mandatory)][string[]]$FlagNames
  )

  $Decoded = [ordered]@{
    VersionInfoValid         = $false
    VersionInfoNotValid      = $false
    TimeStampInUtc           = $false
    IsUninstallExecutable    = $false
    CallInstructionOptimized = $false
    TouchApplied             = $false
    ChunkEncrypted           = $false
    ChunkCompressed          = $false
    SolidBreak               = $false
    BZip2                    = $false
    Sign                     = $false
    SignOnce                 = $false
  }
  for ($Bit = 0; $Bit -lt $FlagNames.Count; $Bit++) {
    $Name = $FlagNames[$Bit]
    if (-not $Decoded.Contains($Name)) { $Decoded[$Name] = $false }
    $Decoded[$Name] = [bool]($Value -band (1 -shl $Bit))
  }
  return [pscustomobject]$Decoded
}

function Read-InnoFileLocation {
  <#
  .SYNOPSIS
    Parse one indexed record from the versioned Inno file-location metadata block
  .PARAMETER Bytes
    Bounded format record or payload bytes interpreted by this function; the input array is not modified.
  .PARAMETER Count
    Declared record count or parser count limit; malformed or excessive counts are rejected.
  .PARAMETER Index
    Current record position or zero-based index within the validated table.
  .PARAMETER Layout
    Previously validated layout evidence containing the coordinate ranges needed by this operation.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][ValidateRange(1, 500000)][int]$Count,
    [Parameter(Mandatory)][ValidateRange(0, 499999)][int]$Index,
    [Parameter(Mandatory)][pscustomobject]$Layout
  )

  $ExpectedLength = [long]$Count * $Layout.FileLocationEntrySize

  # Exact table sizing prevents a wrong version layout from silently indexing
  # into adjacent compressed-block data.
  if ($ExpectedLength -ne $Bytes.LongLength) {
    throw "The Inno Setup file location block size is invalid: expected $ExpectedLength bytes, found $($Bytes.LongLength)"
  }
  if ($Index -ge $Count) { throw "The Inno Setup file location index is invalid: $Index" }

  $Stream = [System.IO.MemoryStream]::new($Bytes, $false)
  $Reader = [System.IO.BinaryReader]::new($Stream)
  try {
    $Reader.BaseStream.Position = [long]$Index * $Layout.FileLocationEntrySize
    $FirstSlice = $Reader.ReadInt32()
    $LastSlice = $Reader.ReadInt32()
    $StartOffset = if ($Layout.FileLocationStartOffsetSize -eq 8) { $Reader.ReadInt64() } else { [long]$Reader.ReadInt32() }
    if ($Layout.FileLocationHasChunkFields) {
      $ChunkSuboffset = $Reader.ReadInt64()
      $OriginalSize = $Reader.ReadInt64()
      $ChunkCompressedSize = $Reader.ReadInt64()
    } else {
      # Inno 1.3.21 through 4.0.0 stores one independent zlib/bzip stream per
      # file. There is no solid-stream suboffset and both sizes are 32-bit.
      $ChunkSuboffset = 0L
      $OriginalSize = [long]$Reader.ReadInt32()
      $ChunkCompressedSize = [long]$Reader.ReadInt32()
    }
    $Digest = $Reader.ReadBytes($Layout.FileLocationDigestSize)
    $TimeStamp = $Reader.ReadBytes(8)
    $FileVersionMS = $Reader.ReadUInt32()
    $FileVersionLS = $Reader.ReadUInt32()
    $RawFlags = if ($Layout.FileLocationFlagSize -eq 2) { [uint16]$Reader.ReadUInt16() } else { [uint16]$Reader.ReadByte() }
    $Sign = if ($Layout.FileLocationHasSign) { $Reader.ReadByte() } else { $null }
    $Flags = ConvertFrom-InnoFileLocationFlags -Value $RawFlags -FlagNames $Layout.FileLocationFlagNames

    if ($FirstSlice -lt 0 -or $LastSlice -lt $FirstSlice -or $StartOffset -lt 0 -or
      $ChunkSuboffset -lt 0 -or $OriginalSize -lt 0 -or $ChunkCompressedSize -lt 0) {
      throw "The Inno Setup file location entry $Index contains invalid bounds"
    }

    return [pscustomobject]@{
      Index               = $Index
      FirstSlice          = $FirstSlice
      LastSlice           = $LastSlice
      StartOffset         = $StartOffset
      ChunkSuboffset      = $ChunkSuboffset
      OriginalSize        = $OriginalSize
      ChunkCompressedSize = $ChunkCompressedSize
      DigestAlgorithm     = $Layout.FileLocationDigestAlgorithm
      Digest              = $Digest
      Md5                 = $Layout.FileLocationDigestAlgorithm -eq 'MD5' ? $Digest : $null
      Sha1                = $Layout.FileLocationDigestAlgorithm -eq 'SHA1' ? $Digest : $null
      Sha256              = $Layout.FileLocationDigestAlgorithm -eq 'SHA256' ? $Digest : $null
      TimeStamp           = $TimeStamp
      FileVersionMS       = $FileVersionMS
      FileVersionLS       = $FileVersionLS
      RawFlags            = $RawFlags
      Flags               = $Flags
      IsBZip2             = $Flags.BZip2
      Sign                = $Sign
    }
  } finally {
    $Reader.Dispose()
    $Stream.Dispose()
  }
}

