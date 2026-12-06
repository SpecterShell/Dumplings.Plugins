# SPDX-License-Identifier: Apache-2.0
# Internal CreateInstall implementation. See CreateInstall.psm1 for format sources and the binary layout.
# Pass parsed contexts explicitly and keep caller-owned streams local.

# CreateInstall gentee implementation, imported locally by the public facade.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

$Script:CreateInstallFormatCatalog = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'CreateInstallFormatCatalog.psd1')

if ([int]$Script:CreateInstallFormatCatalog.CatalogVersion -ne 5) { throw "Unsupported CreateInstall format catalog version '$($Script:CreateInstallFormatCatalog.CatalogVersion)'." }

$Script:CreateInstallDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')
$Script:CreateInstallMaximumEntries = [int]$Script:CreateInstallDefaults.MaximumEntries
$Script:CreateInstallMaximumGenteeBytes = [long]$Script:CreateInstallDefaults.MaximumGenteeBytes
$Script:CreateInstallGenteeBytecodeReaderLoaded = $false

$Script:CreateInstallGenteeCommandShift = [byte[]](
  6, 5, 5, 5, 3, 5, 3, 6, 6, 8, 8, 8, 11, 6, 8, 8, 6, 4, 6, 4, 9, 10, 9, 4, 6, 6, 6, 6, 6, 9, 4, 4,
  4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 6, 6, 6, 6, 6, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
  5, 9, 4, 8, 5, 5, 5, 6, 5, 7, 6, 5, 4, 2, 4, 4, 4, 4, 4, 6, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
  4, 4, 4, 4, 4, 4, 4, 6, 9, 6, 9, 9, 6, 9, 6, 4, 4, 9, 6, 9, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1,
  1, 6, 9, 9, 9, 9, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 2, 2, 2, 2, 2, 6, 1, 1, 4, 4, 4, 4, 4, 4, 4, 4,
  4, 6, 4, 4, 4, 6, 6, 6, 6, 4, 4, 4, 4, 2, 2, 2, 2, 6, 1, 1, 1, 9, 9, 9, 9, 4, 4, 4, 4, 6, 6, 6,
  6, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 6, 6, 6, 6, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 5
)

function Get-CreateInstallCatalogProfile {
  <#
  .SYNOPSIS
    Read one section of the validated family catalog without reparsing it.
  .PARAMETER Section
    Catalog section consumed by the archive, operation, or result-composition layer.
  .OUTPUTS
    Source-backed descriptors, treated as read-only by all internal consumers.
  #>
  param ([Parameter(Mandatory)][ValidateSet('CatalogVersion', 'ArchiveProfiles', 'ProgramProfiles', 'AddRemoveProfiles', 'OperationProfiles')][string]$Section)
  $Script:CreateInstallFormatCatalog[$Section]
}

function Import-CreateInstallLzgeDecoder {
  <#
  .SYNOPSIS
    Load the managed CreateInstall Gentee LZGE, archive, and bytecode runtime once
  #>
  if (([System.Management.Automation.PSTypeName]'Dumplings.Gentee.LzgeDecoder').Type -and
    ([System.Management.Automation.PSTypeName]'Dumplings.Gentee.GeaArchiveReader').Type -and
    ([System.Management.Automation.PSTypeName]'Dumplings.Gentee.GenteeProgramIndex').Type) {
    $Script:CreateInstallGenteeBytecodeReaderLoaded = $true
    return
  }
  $SourceRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'Source', 'Managed', 'CreateInstall'
  $Paths = @(
    (Join-Path $SourceRoot 'GenteeLzgeDecoder.cs'),
    (Join-Path $SourceRoot 'GenteeArchiveReader.cs'),
    (Join-Path $SourceRoot 'GenteeBytecodeReader.cs')
  )
  $null = Import-InstallerManagedSource -Path $Paths -TypeName 'Dumplings.Gentee.LzgeDecoder'
  $Script:CreateInstallGenteeBytecodeReaderLoaded = $true
}

function Read-CreateInstallGenteeBwd {
  <#
  .SYNOPSIS
    Read one bounded Gentee variable-width unsigned integer.
  .PARAMETER Bytes
    Decoded GE program bytes. The array is not modified.
  .PARAMETER Cursor
    Mutable object with a Value property containing the current GE-relative byte offset.
  .PARAMETER Limit
    Exclusive GE-relative end offset for the containing record.
  #>
  [OutputType([uint32])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][psobject]$Cursor,
    [Parameter(Mandatory)][int]$Limit
  )

  if (!$Script:CreateInstallGenteeBytecodeReaderLoaded) {
    Import-CreateInstallGenteeBytecodeReader
    $Script:CreateInstallGenteeBytecodeReaderLoaded = $true
  }
  $Offset = [int]$Cursor.Value
  try { return [Dumplings.Gentee.BytecodeCommand]::ReadBwd($Bytes, [ref]$Offset, $Limit) }
  catch [System.Management.Automation.MethodInvocationException] {
    if ($_.Exception.InnerException -isnot [IO.InvalidDataException]) { throw }
    # PowerShell only copies back ref arguments on success. A truncated BWD consumed its lead.
    if ($Offset -ge 0 -and $Offset -lt $Limit -and $Limit -le $Bytes.Length) { $Offset++ }
    throw $_.Exception.InnerException.Message
  } finally { $Cursor.Value = $Offset }
}

function Read-CreateInstallGenteeString {
  <#
  .SYNOPSIS
    Read one bounded null-terminated UTF-8 string from a GE object record.
  .PARAMETER Bytes
    Decoded GE program bytes. The array is not modified.
  .PARAMETER Cursor
    Mutable object with a Value property containing the current GE-relative byte offset.
  .PARAMETER Limit
    Exclusive GE-relative end offset for the containing record.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][psobject]$Cursor,
    [Parameter(Mandatory)][int]$Limit
  )

  if ($Cursor.Value -lt 0 -or $Cursor.Value -ge $Limit -or $Limit -gt $Bytes.Length) { throw 'The Gentee string is outside its record' }
  $End = [Array]::IndexOf($Bytes, [byte]0, $Cursor.Value, $Limit - $Cursor.Value)
  if ($End -lt 0) { throw 'The Gentee object contains an unterminated string' }
  $Value = [Text.Encoding]::UTF8.GetString($Bytes, $Cursor.Value, $End - $Cursor.Value)
  $Cursor.Value = $End + 1
  return $Value
}

function Move-CreateInstallGenteeVariable {
  <#
  .SYNOPSIS
    Advance over one serialized Gentee variable descriptor.
  .PARAMETER Bytes
    Decoded GE program bytes. The array is not modified.
  .PARAMETER Cursor
    Mutable object with a Value property containing the current GE-relative byte offset.
  .PARAMETER Limit
    Exclusive GE-relative end offset for the containing record.
  #>
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][psobject]$Cursor,
    [Parameter(Mandatory)][int]$Limit
  )

  $Offset = $Cursor.Value
  # A single-byte type and flags without name, element type, dimensions or data are the entire descriptor.
  if ($Offset -ge 0 -and $Offset -lt $Limit - 1 -and $Limit -le $Bytes.Length -and
    $Bytes[$Offset] -le 187 -and ($Bytes[$Offset + 1] -band 0x27) -eq 0) {
    $Cursor.Value = $Offset + 2
    return
  }
  $null = Read-CreateInstallGenteeVariable -Bytes $Bytes -Cursor $Cursor -Limit $Limit
}

function Read-CreateInstallGenteeVariable {
  <#
  .SYNOPSIS
    Decode one serialized Gentee variable descriptor and its optional initial value.
  .PARAMETER Bytes
    Decoded GE program bytes. The array is not modified.
  .PARAMETER Cursor
    Mutable object with a Value property containing the current GE-relative byte offset.
  .PARAMETER Limit
    Exclusive GE-relative end offset for the containing object record.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][psobject]$Cursor,
    [Parameter(Mandatory)][int]$Limit
  )

  $Type = Read-CreateInstallGenteeBwd -Bytes $Bytes -Cursor $Cursor -Limit $Limit
  if ($Cursor.Value -ge $Limit) { throw 'The Gentee variable flags are truncated' }
  $Flags = $Bytes[$Cursor.Value]
  $Cursor.Value++
  $Name = if (($Flags -band 0x01) -ne 0) { Read-CreateInstallGenteeString -Bytes $Bytes -Cursor $Cursor -Limit $Limit } else { $null }
  $OfType = if (($Flags -band 0x02) -ne 0) { Read-CreateInstallGenteeBwd -Bytes $Bytes -Cursor $Cursor -Limit $Limit } else { $null }
  $Dimensions = [System.Collections.Generic.List[uint32]]::new()
  if (($Flags -band 0x04) -ne 0) {
    if ($Cursor.Value -ge $Limit) { throw 'The Gentee variable dimensions are truncated' }
    $DimensionCount = $Bytes[$Cursor.Value]
    $Cursor.Value++
    for ($Index = 0; $Index -lt $DimensionCount; $Index++) { $Dimensions.Add((Read-CreateInstallGenteeBwd -Bytes $Bytes -Cursor $Cursor -Limit $Limit)) }
  }

  $DataOffset = $null
  $Data = $null
  $Value = $null
  if (($Flags -band 0x20) -ne 0) {
    # GE stores stack primitives inline, strings as NUL-terminated UTF-8, and non-stack values
    # such as buf with a BWD byte length. Preserve the raw bytes for structured project lists.
    $PrimitiveSize = switch ($Type) {
      { $_ -in @(1, 2, 7, 11) } { 4; break }
      { $_ -in @(3, 4) } { 1; break }
      { $_ -in @(5, 6) } { 2; break }
      { $_ -in @(8, 9, 10) } { 8; break }
      default { $null }
    }
    if ($Type -eq 13) {
      $DataOffset = $Cursor.Value
      $Value = Read-CreateInstallGenteeString -Bytes $Bytes -Cursor $Cursor -Limit $Limit
      $Data = [Text.Encoding]::UTF8.GetBytes($Value)
    } else {
      $DataSize = if ($null -ne $PrimitiveSize) { [uint32]$PrimitiveSize } else { Read-CreateInstallGenteeBwd -Bytes $Bytes -Cursor $Cursor -Limit $Limit }
      if ($DataSize -gt $Limit - $Cursor.Value) { throw 'The Gentee variable data exceeds its record' }
      $DataOffset = $Cursor.Value
      $Data = [byte[]]::new([int]$DataSize)
      if ($DataSize -gt 0) { [Array]::Copy($Bytes, $Cursor.Value, $Data, 0, [int]$DataSize) }
      $Cursor.Value += [int]$DataSize
      $Value = switch ($Type) {
        1 { [BitConverter]::ToInt32($Data, 0); break }
        2 { [BitConverter]::ToUInt32($Data, 0); break }
        3 { [sbyte]$Data[0]; break }
        4 { [byte]$Data[0]; break }
        5 { [BitConverter]::ToInt16($Data, 0); break }
        6 { [BitConverter]::ToUInt16($Data, 0); break }
        7 { [BitConverter]::ToSingle($Data, 0); break }
        8 { [BitConverter]::ToDouble($Data, 0); break }
        9 { [BitConverter]::ToInt64($Data, 0); break }
        10 { [BitConverter]::ToUInt64($Data, 0); break }
        default { $null }
      }
    }
  }

  return [pscustomobject]@{
    Type       = [uint32]$Type
    Flags      = [byte]$Flags
    Name       = $Name
    OfType     = $OfType
    Dimensions = $Dimensions.ToArray()
    HasData    = ($Flags -band 0x20) -ne 0
    DataOffset = $DataOffset
    Data       = $Data
    Value      = $Value
  }
}

function Get-CreateInstallGenteeRecord {
  <#
  .SYNOPSIS
    Enumerate bounded objects in a decoded Gentee 4.0 program.
  .PARAMETER Bytes
    Complete decoded GE program beginning with the GE header.
  #>
  [OutputType([pscustomobject[]])]
  param ([Parameter(Mandatory)][byte[]]$Bytes)

  if ($Bytes.Length -lt 22 -or [BitConverter]::ToUInt32($Bytes, 0) -ne 0x00004547) { throw 'The decoded CreateInstall program does not have a Gentee GE header' }
  $HeaderSize = [BitConverter]::ToUInt32($Bytes, 12)
  $ProgramSize = [BitConverter]::ToUInt32($Bytes, 16)
  if ($HeaderSize -lt 22 -or $HeaderSize -gt $ProgramSize -or $ProgramSize -gt $Bytes.Length -or $ProgramSize -gt $Script:CreateInstallMaximumGenteeBytes) { throw 'The Gentee GE header declares invalid bounds' }
  # Match the reference Gentee ge_load validation: the header CRC covers bytes 12..ProgramSize and
  # Gentee's crc() applies no final inversion, so the standard CRC32 is inverted for comparison.
  $StoredCrc = [BitConverter]::ToUInt32($Bytes, 8)
  if (((Get-BinaryCrc32 -Bytes $Bytes -Offset 12 -Count ([int]$ProgramSize - 12)) -bxor [uint32]::MaxValue) -ne $StoredCrc) { throw 'The Gentee GE program fails its header CRC check' }
  $ProgramProfile = @($Script:CreateInstallFormatCatalog.ProgramProfiles | Where-Object { [int]$_.MajorVersion -eq [int]$Bytes[20] })
  if ($ProgramProfile.Count -ne 1) { throw "Unsupported Gentee GE major version '$($Bytes[20])'" }

  Import-CreateInstallGenteeBytecodeReader
  try {
    return [Dumplings.Gentee.BytecodeCommand]::ReadRecords($Bytes, [int]$HeaderSize, [int]$ProgramSize, $Script:CreateInstallMaximumEntries)
  } catch [System.Management.Automation.MethodInvocationException] {
    if ($_.Exception.InnerException -isnot [IO.InvalidDataException]) { throw }
    throw $_.Exception.InnerException.Message
  }
}

function Get-CreateInstallGenteeProgram {
  <#
  .SYNOPSIS
    Decode the bounded Gentee program embedded in a CreateInstall PE section.
  .PARAMETER Path
    Path to a CreateInstall setup executable. The file is opened read-only and never executed.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][string]$Path)

  Import-CreateInstallLzgeDecoder
  $File = Get-Item -LiteralPath $Path -Force
  $Layout = Get-PELayout -Path $File.FullName
  $Section = @($Layout.Sections | Where-Object Name -EQ '.gentee')
  if ($Section.Count -ne 1) { throw 'The CreateInstall PE does not contain one .gentee section' }
  $LauncherSignature = [Text.Encoding]::ASCII.GetBytes("Gentee Launcher`0")
  $SearchLength = [Math]::Min(131072L, $File.Length)
  $HeaderOffsets = @(Find-BinaryPattern -Path $File.FullName -Pattern $LauncherSignature -Length $SearchLength -Maximum 4)
  if ($HeaderOffsets.Count -ne 1) { throw 'The Gentee launcher header could not be identified uniquely' }

  $Stream = [IO.File]::Open($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
  try {
    # linkhead is packed: three byte fields precede an unaligned ushort and uint fields.
    $Header = Read-BinaryBytes -Stream $Stream -Offset $HeaderOffsets[0] -Count 113
    $Packed = $Header[26] -ne 0
    $RuntimeSize = [BitConverter]::ToUInt32($Header, 29)
    $ProgramRangeSize = [BitConverter]::ToUInt32($Header, 33)
    $RecordedHeaderOffset = [BitConverter]::ToUInt32($Header, 45)
    if ($RecordedHeaderOffset -ne $HeaderOffsets[0] -or $ProgramRangeSize -le 0 -or $ProgramRangeSize -gt $Script:CreateInstallMaximumGenteeBytes) { throw 'The Gentee launcher header has invalid program bounds' }
    if ($RuntimeSize -gt $Section[0].RawSize -or $ProgramRangeSize -gt $Section[0].RawSize - $RuntimeSize) { throw 'The Gentee launcher program exceeds the .gentee section' }
    $ProgramRange = Read-BinaryBytes -Stream $Stream -Offset ($Section[0].RawOffset + $RuntimeSize) -Count ([int]$ProgramRangeSize)
  } finally { $Stream.Dispose() }

  if ($Packed) {
    if ($ProgramRange.Length -lt 5) { throw 'The packed Gentee program is truncated' }
    $ExpandedSize = [BitConverter]::ToUInt32($ProgramRange, 0)
    if ($ExpandedSize -lt 22 -or $ExpandedSize -gt $Script:CreateInstallMaximumGenteeBytes) { throw 'The packed Gentee program declares an invalid expanded size' }
    $Compressed = [byte[]]::new($ProgramRange.Length - 4)
    [Array]::Copy($ProgramRange, 4, $Compressed, 0, $Compressed.Length)
    $ProgramBytes = [Dumplings.Gentee.LzgeDecoder]::Decode($Compressed, [int]$ExpandedSize)
  } else {
    $ProgramBytes = $ProgramRange
  }
  $Records = @(Get-CreateInstallGenteeRecord -Bytes $ProgramBytes)
  $ProgramProfile = @($Script:CreateInstallFormatCatalog.ProgramProfiles | Where-Object { [int]$_.MajorVersion -eq [int]$ProgramBytes[20] })[0]
  return [pscustomobject]@{
    Bytes                 = $ProgramBytes
    Records               = $Records
    LauncherOffset        = [long]$HeaderOffsets[0]
    SectionOffset         = [long]$Section[0].RawOffset
    RuntimeSize           = [long]$RuntimeSize
    StoredProgramSize     = [long]$ProgramRangeSize
    ProgramSize           = [long]$ProgramBytes.Length
    Packed                = $Packed
    VersionMajor          = [int]$ProgramBytes[20]
    VersionMinor          = [int]$ProgramBytes[21]
    ProgramProfile        = [string]$ProgramProfile.Id
    CommandCache          = [System.Collections.Generic.Dictionary[uint32, object]]::new()
    FunctionIndex         = $null
    ProgramIndex          = $null
    ExternalFunctionIndex = $null
  }
}

function Import-CreateInstallGenteeBytecodeReader {
  <#
  .SYNOPSIS
    Load the bounded Gentee bytecode reader and internal command row.
  .DESCRIPTION
    Compile the managed CreateInstall types once per process under the shared installer runtime lock.
  #>
  Import-CreateInstallLzgeDecoder
}

function Get-CreateInstallGenteeCommand {
  <#
  .SYNOPSIS
    Decode command boundaries and literal operands from one GE bytecode record.
  .PARAMETER Program
    Decoded Gentee program and object records returned by Get-CreateInstallGenteeProgram.
  .PARAMETER Record
    One OVM_BYTECODE record from the decoded GE program.
  .PARAMETER NoEnumerate
    Return the cached command array as one value so internal callers can reuse it without
    sending every command through the PowerShell pipeline. Treat the borrowed array as read-only.
  #>
  [OutputType('Dumplings.Gentee.BytecodeCommand[]')]
  param (
    [Parameter(Mandatory)][psobject]$Program,
    [Parameter(Mandatory)][psobject]$Record,
    [switch]$NoEnumerate
  )

  if ($Record.Type -ne 3) {
    if ($NoEnumerate) { return , ([object[]]@()) }
    return @()
  }
  if ($null -ne $Record.Id -and $Program.PSObject.Properties['CommandCache'] -and $Program.CommandCache.ContainsKey([uint32]$Record.Id)) {
    if ($NoEnumerate) { return , $Program.CommandCache[[uint32]$Record.Id] }
    return $Program.CommandCache[[uint32]$Record.Id]
  }
  $Bytes = $Program.Bytes
  # A bytecode object begins with its return descriptor, parameter descriptors, and grouped local
  # descriptors. Commands occupy the remaining bytes in the record.
  Import-CreateInstallGenteeBytecodeReader
  try {
    $Start = [Dumplings.Gentee.BytecodeCommand]::FindCommands($Bytes, $Record.PayloadOffset, $Record.EndOffset)
    $Result = [Dumplings.Gentee.BytecodeCommand]::Decode($Bytes, $Start, $Record.EndOffset, $Script:CreateInstallGenteeCommandShift)
  } catch [System.Management.Automation.MethodInvocationException] {
    if ($_.Exception.InnerException -isnot [IO.InvalidDataException]) { throw }
    throw $_.Exception.InnerException.Message
  }
  if ($null -ne $Record.Id -and $Program.PSObject.Properties['CommandCache']) { $Program.CommandCache[[uint32]$Record.Id] = $Result }
  if ($NoEnumerate) { return , $Result }
  return $Result
}

function Get-CreateInstallGenteeParameterCount {
  <#
  .SYNOPSIS
    Read the declared parameter count from one Gentee bytecode object.
  .PARAMETER Program
    Decoded GE program returned by Get-CreateInstallGenteeProgram.
  .PARAMETER Record
    Bytecode record whose function signature is inspected.
  #>
  [OutputType([uint32])]
  param (
    [Parameter(Mandatory)][psobject]$Program,
    [Parameter(Mandatory)][psobject]$Record
  )

  if ($Record.Type -ne 3) { throw 'Only Gentee bytecode records declare function parameters' }
  Import-CreateInstallGenteeBytecodeReader
  try { return [Dumplings.Gentee.BytecodeCommand]::ReadParameterCount($Program.Bytes, $Record.PayloadOffset, $Record.EndOffset) }
  catch [Management.Automation.MethodInvocationException] {
    if ($_.Exception.InnerException -isnot [IO.InvalidDataException]) { throw }
    throw $_.Exception.InnerException.Message
  }
}

function ConvertFrom-CreateInstallGenteeList {
  <#
  .SYNOPSIS
    Decode one bounded, offset-addressed list from CreateInstall's generated g_list buffer.
  .PARAMETER Bytes
    Complete initialized Gentee buf value containing generated project lists.
  .PARAMETER Offset
    Zero-based offset in Bytes. The list starts with a uint32 LE row count.
  .PARAMETER FieldCount
    Number of NUL-terminated UTF-8 fields serialized for each row.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][byte[]]$Bytes,
    [Parameter(Mandatory)][ValidateRange(0, [int]::MaxValue)][int]$Offset,
    [Parameter(Mandatory)][ValidateRange(1, 64)][int]$FieldCount
  )

  Import-CreateInstallGenteeBytecodeReader
  try { $Rows = [Dumplings.Gentee.BytecodeCommand]::ReadList($Bytes, $Offset, $FieldCount, $Script:CreateInstallMaximumEntries) } catch [IO.InvalidDataException] {
    # Keep the malformed-list message consumed by operation diagnostics, without the wrapper.
    throw $_.Exception.Message
  }
  for ($RowIndex = 0; $RowIndex -lt $Rows.Count; $RowIndex++) {
    [pscustomobject]@{ Index = $RowIndex; Fields = $Rows[$RowIndex] }
  }
}

function Get-CreateInstallFunctionIndex {
  <#
  .SYNOPSIS
    Build one reusable index of Gentee function signatures, commands, and literal text.
  .PARAMETER Program
    Decoded GE program returned by Get-CreateInstallGenteeProgram.
  #>
  [OutputType([System.Collections.Generic.Dictionary[uint32, object]])]
  param ([Parameter(Mandatory)][psobject]$Program)

  if ($null -ne $Program.FunctionIndex) { return $Program.FunctionIndex }
  Import-CreateInstallGenteeBytecodeReader
  $ExternalFunctions = Get-CreateInstallGenteeExternalFunctionIndex -Program $Program
  $ExternalNames = [System.Collections.Generic.Dictionary[uint32, string]]::new($ExternalFunctions.Count)
  foreach ($Entry in $ExternalFunctions.GetEnumerator()) {
    $ExternalNames[$Entry.Key] = [string]$Entry.Value.Name
  }
  $RecordArray = $Program.Records -as [Dumplings.Gentee.GenteeRecordInfo[]]
  if ($null -ne $RecordArray) {
    $CommandCache = if ($Program.PSObject.Properties['CommandCache']) { $Program.CommandCache } else { $null }
    try {
      $ProgramIndex = [Dumplings.Gentee.GenteeProgramIndex]::Build(
        $Program.Bytes,
        $RecordArray,
        $Script:CreateInstallGenteeCommandShift,
        $ExternalFunctions,
        $ExternalNames,
        $CommandCache
      )
    } catch [System.Management.Automation.MethodInvocationException] {
      if ($_.Exception.InnerException -isnot [IO.InvalidDataException]) { throw }
      throw $_.Exception.InnerException.Message
    }
    if ($Program.PSObject.Properties['ProgramIndex']) { $Program.ProgramIndex = $ProgramIndex }
    $Program.FunctionIndex = $ProgramIndex.Functions
    return $ProgramIndex.Functions
  }

  $Functions = [System.Collections.Generic.Dictionary[uint32, object]]::new()
  foreach ($Record in @($Program.Records | Where-Object Type -EQ 3)) {
    $Commands = Get-CreateInstallGenteeCommand -Program $Program -Record $Record -NoEnumerate
    $Projection = [Dumplings.Gentee.BytecodeCommand]::Project($Commands, $ExternalFunctions)
    $Functions[[uint32]$Record.Id] = [pscustomobject]@{
      Record         = $Record
      ParameterCount = Get-CreateInstallGenteeParameterCount -Program $Program -Record $Record
      Commands       = $Commands
      StringLiterals = $Projection.StringLiterals
      ExternalCalls  = $Projection.ExternalCalls
      LiteralText    = [Text.Encoding]::ASCII.GetString($Program.Bytes, $Record.PayloadOffset, $Record.EndOffset - $Record.PayloadOffset)
    }
  }
  $Program.FunctionIndex = $Functions
  return $Functions
}

function Get-CreateInstallGenteeExternalFunctionIndex {
  <#
  .SYNOPSIS
    Decode linked-library and imported-function records from a GE program.
  .PARAMETER Program
    Decoded GE program returned by Get-CreateInstallGenteeProgram. The result is cached on this
    object and no linked library body is loaded or executed.
  #>
  [OutputType([System.Collections.Generic.Dictionary[uint32, object]])]
  param ([Parameter(Mandatory)][psobject]$Program)

  if ($Program.PSObject.Properties['ExternalFunctionIndex'] -and $null -ne $Program.ExternalFunctionIndex) { return $Program.ExternalFunctionIndex }
  $RecordArray = $Program.Records -as [Dumplings.Gentee.GenteeRecordInfo[]]
  if ($null -ne $RecordArray) {
    Import-CreateInstallGenteeBytecodeReader
    try {
      $ExternalFunctions = [Dumplings.Gentee.BytecodeCommand]::ReadExternalFunctions($Program.Bytes, $RecordArray)
    } catch [System.Management.Automation.MethodInvocationException] {
      if ($_.Exception.InnerException -isnot [IO.InvalidDataException]) { throw }
      throw $_.Exception.InnerException.Message
    }
    $Program.ExternalFunctionIndex = $ExternalFunctions
    return $ExternalFunctions
  }
  $Imports = [System.Collections.Generic.Dictionary[uint32, string]]::new()
  foreach ($Record in @($Program.Records | Where-Object Type -EQ 8)) {
    $Cursor = [pscustomobject]@{ Value = [int]$Record.PayloadOffset }
    $Filename = Read-CreateInstallGenteeString -Bytes $Program.Bytes -Cursor $Cursor -Limit $Record.EndOffset
    if (($Record.Flags -band 0x0100) -ne 0) {
      if ($Cursor.Value + 4 -gt $Record.EndOffset) { throw 'A linked Gentee import has a truncated size' }
      $LinkedSize = [BitConverter]::ToUInt32($Program.Bytes, $Cursor.Value)
      $Cursor.Value += 4
      if ($LinkedSize -gt $Record.EndOffset - $Cursor.Value) { throw 'A linked Gentee import body exceeds its object record' }
      $Cursor.Value += [int]$LinkedSize
    }
    if ($Cursor.Value -ne $Record.EndOffset) { throw 'A Gentee import record contains trailing data' }
    $Imports[[uint32]$Record.Id] = $Filename
  }

  $ExternalFunctions = [System.Collections.Generic.Dictionary[uint32, object]]::new()
  foreach ($Record in @($Program.Records | Where-Object Type -EQ 4)) {
    $Cursor = [pscustomobject]@{ Value = [int]$Record.PayloadOffset }
    $null = Read-CreateInstallGenteeVariable -Bytes $Program.Bytes -Cursor $Cursor -Limit $Record.EndOffset
    $ParameterCount = Read-CreateInstallGenteeBwd -Bytes $Program.Bytes -Cursor $Cursor -Limit $Record.EndOffset
    for ($Index = 0; $Index -lt $ParameterCount; $Index++) { Move-CreateInstallGenteeVariable -Bytes $Program.Bytes -Cursor $Cursor -Limit $Record.EndOffset }
    if (($Record.Flags -band 0x080000) -eq 0) { continue }
    $ImportId = Read-CreateInstallGenteeBwd -Bytes $Program.Bytes -Cursor $Cursor -Limit $Record.EndOffset
    $OriginalName = Read-CreateInstallGenteeString -Bytes $Program.Bytes -Cursor $Cursor -Limit $Record.EndOffset
    if ($Cursor.Value -ne $Record.EndOffset) { throw 'An imported Gentee function record contains trailing data' }
    $ExternalFunctions[[uint32]$Record.Id] = [pscustomobject]@{
      Id             = [uint32]$Record.Id
      Name           = $OriginalName
      ParameterCount = [uint32]$ParameterCount
      ImportId       = [uint32]$ImportId
      Library        = $Imports.ContainsKey([uint32]$ImportId) ? $Imports[[uint32]$ImportId] : $null
    }
  }
  $Program.ExternalFunctionIndex = $ExternalFunctions
  return $ExternalFunctions
}

Export-ModuleMember -Function Get-CreateInstallCatalogProfile, Import-CreateInstallLzgeDecoder, Read-CreateInstallGenteeBwd, Read-CreateInstallGenteeString, Move-CreateInstallGenteeVariable, Read-CreateInstallGenteeVariable, Get-CreateInstallGenteeRecord, Get-CreateInstallGenteeProgram, Get-CreateInstallGenteeCommand, Get-CreateInstallGenteeParameterCount, ConvertFrom-CreateInstallGenteeList, Get-CreateInstallFunctionIndex, Get-CreateInstallGenteeExternalFunctionIndex
