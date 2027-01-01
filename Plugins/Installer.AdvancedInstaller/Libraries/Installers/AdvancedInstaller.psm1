# SPDX-License-Identifier: GPL-2.0-or-later
# Format sources: https://github.com/russellbanks/Komac/tree/main/src/analysis/installers/advanced,
# https://github.com/SabreTools/SabreTools.Serialization/tree/main/SabreTools.Data.Models/AdvancedInstaller,
# https://github.com/HydraDragonAntivirus/HydraDragonAntivirus, and official Caphyon release/user-guide pages.
#
# Binary structure consumed by this parser (absolute file offsets, LE integers):
#
#   PE bootstrapper
#   +-- payload ranges
#   +-- catalog at Footer.TablePointer
#   |   +-- v0: [Type:u32][Group:u32][Size:u32][Offset:u32]
#   |   |       [NameChars:u32][Name:ANSI or UTF-16LE]
#   |   `-- v1: [Type:u32][Group:u32][Transform:u32][Size:u32]
#   |           [Offset:u32][NameChars:u32][Name:UTF-16LE]
#   +-- optional external-resource table
#   |   `-- [Role:u32][NameChars:u32][SiblingName:ANSI or UTF-16LE]
#   `-- 74-byte footer: ExternalCount@+00, EmbeddedCatalogEnd@+04,
#       EmbeddedCount@+08, StructureVersion@+0C, FooterOffset@+10, TablePointer@+14,
#       FileDataStart@+18, BootstrapperId@+1C, Flags@+3C, "ADVINSTSFX"@+40
#
# TransformFlag 2 XORs only the first min(512, Size) payload bytes with FF.
# Catalog offsets point to absolute ranges; they do not imply payload adjacency.
# Architecture-specific MSI selection follows the parsed configuration paths.

# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

# Constants
$ADVANCED_INSTALLER_MAGIC = [System.Text.Encoding]::ASCII.GetBytes('ADVINSTSFX')
$ADVANCED_INSTALLER_FOOTER_SIZE = 74
$ADVANCED_INSTALLER_FOOTER_MAGIC_OFFSET = 64
$ADVANCED_INSTALLER_MINIMUM_FOOTER_SIZE = $ADVANCED_INSTALLER_FOOTER_MAGIC_OFFSET + $ADVANCED_INSTALLER_MAGIC.Length
$ADVANCED_INSTALLER_XOR_HEADER_SIZE = 512
$Script:AdvancedInstallerDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')
$ADVANCED_INSTALLER_MAXIMUM_CONFIGURATION_SIZE = [int]$Script:AdvancedInstallerDefaults.MaximumConfigurationSize
$ADVANCED_INSTALLER_DEFAULT_MAX_READ_BYTES = [long]$Script:AdvancedInstallerDefaults.MaximumReadBytes
$ADVANCED_INSTALLER_DEFAULT_MAX_MSI_READ_BYTES = [int]$Script:AdvancedInstallerDefaults.MaximumMsiReadBytes
$Script:AdvancedInstallerCatalog = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'AdvancedInstallerFormatCatalog.psd1')

# Route maps keep serialized-layout selection separate from the format readers.
# Catalog descriptors select one handler from each map; parser code never infers
# a layout from the package application's version resources.
$Script:AdvancedInstallerFooterHandlers = @{
  'footer-v1' = 'Read-AdvancedInstallerFooterV1'
}
$Script:AdvancedInstallerCatalogHandlers = @{
  'catalog-v0-ansi'    = 'Read-AdvancedInstallerCatalog'
  'catalog-v0-unicode' = 'Read-AdvancedInstallerCatalog'
  'catalog-v1-unicode' = 'Read-AdvancedInstallerCatalog'
}
$Script:AdvancedInstallerExternalResourceHandlers = @{
  'external-v1-ansi'    = 'Read-AdvancedInstallerExternalResourceTableV1'
  'external-v1-unicode' = 'Read-AdvancedInstallerExternalResourceTableV1'
}
$Script:AdvancedInstallerConfigurationHandlers = @{
  'ini-ansi-v1'    = 'ConvertFrom-AdvancedInstallerIniData'
  'ini-unicode-v1' = 'ConvertFrom-AdvancedInstallerIniData'
  'ini-auto-v1'    = 'ConvertFrom-AdvancedInstallerIniData'
}

function Open-AdvancedInstallerArchive {
  <#
  .SYNOPSIS
    Open a nested 7z archive without loading the decoder during outer recognition.
  .DESCRIPTION
    Uses the native AdvancedInstaller7z shared library when available for the host OS and
    architecture, and falls back to managed cross-platform SharpCompress 7z decoding on
    non-Windows hosts (or when -ManagedFallback is requested).
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][System.IO.Stream]$Stream,
    [switch]$ManagedFallback
  )
  $Assets = Join-Path $PSScriptRoot '../../Assets'
  $Architecture = [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant()
  $ResolvedArchivePath = if ($PSCmdlet.ParameterSetName -eq 'Path') { Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf } else { $null }
  $Source = Join-Path $PSScriptRoot '../../Source/Managed/AdvancedInstaller7z/Archive.cs'
  $null = Import-InstallerManagedSource -Path $Source -TypeName 'Dumplings.AdvancedInstaller.SevenZipArchive' -CompilerOptions '/unsafe'

  if ($PSCmdlet.ParameterSetName -eq 'Path' -and -not $ManagedFallback) {
    $NativeCandidates = [Collections.Generic.List[string]]::new()
    if ($IsWindows -and $Architecture -cin 'x64', 'x86', 'arm64') {
      $NativeCandidates.Add((Join-Path $Assets "Native/$Architecture/AdvancedInstaller7z.dll"))
    } elseif ($IsLinux) {
      $NativeCandidates.Add((Join-Path $Assets "Native/linux-$Architecture/libAdvancedInstaller7z.so"))
      if (-not [string]::IsNullOrWhiteSpace($env:DUMPLINGS_ASSEMBLY_CACHE)) {
        $NativeCandidates.Add((Join-Path $env:DUMPLINGS_ASSEMBLY_CACHE "libAdvancedInstaller7z-linux-$Architecture.so"))
      }
    } elseif ($IsMacOS) {
      $NativeCandidates.Add((Join-Path $Assets "Native/osx-$Architecture/libAdvancedInstaller7z.dylib"))
      if (-not [string]::IsNullOrWhiteSpace($env:DUMPLINGS_ASSEMBLY_CACHE)) {
        $NativeCandidates.Add((Join-Path $env:DUMPLINGS_ASSEMBLY_CACHE "libAdvancedInstaller7z-osx-$Architecture.dylib"))
      }
    }
    foreach ($Candidate in $NativeCandidates) {
      if (Test-Path -LiteralPath $Candidate -PathType Leaf) {
        $Decoder = (Get-Item -LiteralPath $Candidate -ErrorAction Stop).FullName
        return [Dumplings.AdvancedInstaller.SevenZipArchive]::new($Decoder, $ResolvedArchivePath)
      }
    }
  }

  # Cross-platform managed fallback using SharpCompress 7z archive reader.
  Import-InstallerArchiveDependency
  try {
    $ManagedArchive = if ($PSCmdlet.ParameterSetName -eq 'Stream') {
      $ReaderOptions = [SharpCompress.Readers.ReaderOptions]::new()
      $ReaderOptions.LeaveStreamOpen = $true
      [SharpCompress.Archives.SevenZip.SevenZipArchive]::Open($Stream, $ReaderOptions)
    } else {
      [SharpCompress.Archives.SevenZip.SevenZipArchive]::Open($ResolvedArchivePath)
    }
  } catch {
    if ($_.Exception.Message -match '(?i)encrypt|password|crypt') {
      throw [IO.InvalidDataException]::new('The Advanced Installer 7z header is AES-256 encrypted.', $_.Exception)
    }
    throw
  }
  $RawEntries = @($ManagedArchive.Entries)
  $Adapter = [pscustomobject]@{
    _Archive = $ManagedArchive
    _Entries = $RawEntries
    Count    = [uint32]$RawEntries.Count
  }
  $Adapter | Add-Member -MemberType ScriptMethod -Name ReadEntry -Value {
    param([uint32]$Index)
    $E = $this._Entries[[int]$Index]
    $IsLink = $false
    if ($E.PSObject.Properties['LinkTarget'] -and -not [string]::IsNullOrWhiteSpace([string]$E.LinkTarget)) { $IsLink = $true }
    return [pscustomobject]@{
      Index       = $Index
      Name        = [string]$E.Key
      Length      = [long]$E.Size
      IsDirectory = [bool]$E.IsDirectory
      IsEncrypted = [bool]$E.IsEncrypted
      IsLink      = $IsLink
    }
  }
  $Adapter | Add-Member -MemberType ScriptMethod -Name WriteEntry -Value {
    param([uint32]$Index, [string]$Root, [string]$Destination, [bool]$Overwrite, [long]$RemainingBytes)
    $Entry = $this.ReadEntry($Index)
    if ($Entry.IsDirectory -or $Entry.IsLink) { throw [IO.InvalidDataException]::new('Archive links and nonregular files are not extracted.') }
    if ($Entry.IsEncrypted) { throw [IO.InvalidDataException]::new('The Advanced Installer 7z payload is AES-256 encrypted.') }
    if ($Entry.Length -gt $RemainingBytes) { throw [IO.InvalidDataException]::new('The Advanced Installer 7z selection exceeds its output limit.') }
    $Directory = [IO.Path]::GetDirectoryName($Destination)
    $Relative = [IO.Path]::GetRelativePath($Root, $Destination)
    if ([IO.Path]::IsPathRooted($Relative) -or $Relative -ceq '.' -or $Relative -ceq '..' -or $Relative.StartsWith('..\') -or $Relative.StartsWith('../')) {
      throw [IO.InvalidDataException]::new('The 7z output is not a regular path under the extraction root.')
    }
    $null = [IO.Directory]::CreateDirectory($Directory)
    $TempPath = Join-Path $Directory (".dumplings-7z-$([guid]::NewGuid().ToString('N')).tmp")
    $Created = $false
    try {
      $RawEntry = $this._Entries[[int]$Index]
      $InStream = $RawEntry.OpenEntryStream()
      try {
        $OutStream = [IO.FileStream]::new($TempPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $Created = $true
        try {
          $InStream.CopyTo($OutStream)
        } finally { $OutStream.Dispose() }
      } finally { $InStream.Dispose() }
      if (([IO.FileInfo]::new($TempPath)).Length -ne $Entry.Length) {
        throw [IO.InvalidDataException]::new('The decoded 7z file length does not match its catalog.')
      }
      [IO.File]::Move($TempPath, $Destination, $Overwrite)
      $Created = $false
    } finally {
      if ($Created -and [IO.File]::Exists($TempPath)) { try { [IO.File]::Delete($TempPath) } catch { $null = $_ } }
    }
  }
  $Adapter | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
    if ($null -ne $this._Archive) { $this._Archive.Dispose(); $this._Archive = $null }
  }
  return $Adapter
}

function Find-AdvancedInstallerBytePattern {
  <#
  .SYNOPSIS
    Find the last occurrence of a byte pattern in a byte array
  .PARAMETER Bytes
    The bytes to search
  .PARAMETER Pattern
    The byte pattern to find
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The bytes to search')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The byte pattern to find')]
    [byte[]]$Pattern,

    [Parameter(HelpMessage = 'The last byte index to consider as a pattern start')]
    [int]$StartIndex = -1
  )

  $SearchLength = if ($StartIndex -lt 0) { 0 } else { [long]$StartIndex + $Pattern.Length }
  $Match = @(Find-BinaryPattern -Bytes $Bytes -Pattern $Pattern -Length $SearchLength -Maximum 1 -Reverse)
  if ($Match.Count) { return [int]$Match[0] }
  return -1
}

function Test-AdvancedInstallerBytePattern {
  <#
  .SYNOPSIS
    Test whether two byte arrays match exactly
  .PARAMETER Left
    The first byte array
  .PARAMETER Right
    The second byte array
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The first byte array')]
    [byte[]]$Left,

    [Parameter(Mandatory, HelpMessage = 'The second byte array')]
    [byte[]]$Right
  )

  return Test-BinarySequence -Left $Left -Right $Right
}

function Read-AdvancedInstallerByteRange {
  <#
  .SYNOPSIS
    Read an exact byte range from a stream
  .PARAMETER Stream
    The source stream
  .PARAMETER Offset
    The starting position inside the stream
  .PARAMETER Length
    The number of bytes to read
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The source stream')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The starting position inside the stream')]
    [long]$Offset,

    [Parameter(Mandatory, HelpMessage = 'The number of bytes to read')]
    [int]$Length
  )

  return , (Read-BinaryBytes -Stream $Stream -Offset $Offset -Count $Length)
}

function Test-AdvancedInstallerFooterOffset {
  <#
  .SYNOPSIS
    Validate an Advanced Installer footer candidate found while scanning from the end of the file
  .PARAMETER Stream
    The installer stream
  .PARAMETER FooterOffset
    The candidate footer offset
  .PARAMETER PreserveReadError
    Propagate source and budget failures instead of rejecting only the candidate.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer stream')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The candidate footer offset')]
    [long]$FooterOffset,
    [switch]$PreserveReadError
  )

  if ($FooterOffset -lt 0 -or $FooterOffset + $Script:ADVANCED_INSTALLER_MINIMUM_FOOTER_SIZE -gt $Stream.Length) {
    return $false
  }

  $OriginalPosition = $Stream.Position

  try {
    # A raw ADVINSTSFX occurrence is insufficient because signed payloads and nested data may
    # contain the marker. Validate the footer's catalog pointers and bounded record count as well.
    $FooterLength = Get-AdvancedInstallerFooterLength -Stream $Stream -FooterOffset $FooterOffset
    $FooterBytes = Read-AdvancedInstallerByteRange -Stream $Stream -Offset $FooterOffset -Length $FooterLength

    if (-not (Test-AdvancedInstallerBytePattern -Left $FooterBytes[$Script:ADVANCED_INSTALLER_FOOTER_MAGIC_OFFSET..($Script:ADVANCED_INSTALLER_FOOTER_MAGIC_OFFSET + $Script:ADVANCED_INSTALLER_MAGIC.Length - 1)] -Right $Script:ADVANCED_INSTALLER_MAGIC)) {
      return $false
    }

    $ExternalFileCount = [System.BitConverter]::ToUInt32($FooterBytes, 0)
    $EmbeddedCatalogEnd = [System.BitConverter]::ToUInt32($FooterBytes, 4)
    $EmbeddedFileCount = [System.BitConverter]::ToUInt32($FooterBytes, 8)
    $PhysicalFooterOffset = [System.BitConverter]::ToUInt32($FooterBytes, 16)
    $CatalogOffset = [System.BitConverter]::ToUInt32($FooterBytes, 20)
    $PayloadOffset = [System.BitConverter]::ToUInt32($FooterBytes, 24)

    if ($EmbeddedFileCount -gt 0x10000 -or $ExternalFileCount -gt 0x10000 -or ([long]$EmbeddedFileCount + $ExternalFileCount) -eq 0) { return $false }
    if ($PhysicalFooterOffset -ne $FooterOffset) { return $false }
    if ($CatalogOffset -gt $EmbeddedCatalogEnd -or $EmbeddedCatalogEnd -gt $FooterOffset) { return $false }
    if ($EmbeddedFileCount -gt 0 -and $CatalogOffset -eq $EmbeddedCatalogEnd) { return $false }
    if ($ExternalFileCount -eq 0 -and $EmbeddedCatalogEnd -ne $FooterOffset) { return $false }
    if ($ExternalFileCount -gt 0 -and $EmbeddedCatalogEnd -ge $FooterOffset) { return $false }
    if ($PayloadOffset -ge $CatalogOffset) { return $false }

    return $true
  } catch {
    if ($PreserveReadError -and $_.Exception.GetBaseException() -is [IO.IOException]) { throw }
    return $false
  } finally {
    $null = $Stream.Seek($OriginalPosition, 'Begin')
  }
}

function Get-AdvancedInstallerFooterLength {
  <#
  .SYNOPSIS
    Get the readable Advanced Installer footer length for a candidate offset
  .PARAMETER Stream
    The installer stream
  .PARAMETER FooterOffset
    The candidate footer offset
  #>
  [OutputType([int])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer stream')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The candidate footer offset')]
    [long]$FooterOffset
  )

  if ($FooterOffset -lt 0 -or $FooterOffset -ge $Stream.Length) {
    throw 'The Advanced Installer footer offset is outside the installer stream'
  }

  $AvailableLength = $Stream.Length - $FooterOffset
  if ($AvailableLength -lt $Script:ADVANCED_INSTALLER_MINIMUM_FOOTER_SIZE) {
    throw 'The Advanced Installer footer is truncated'
  }

  return $Script:ADVANCED_INSTALLER_FOOTER_SIZE
}

function Find-AdvancedInstallerFooterOffset {
  <#
  .SYNOPSIS
    Find the final valid Advanced Installer footer even when the signed installer carries a large certificate tail
  .PARAMETER Stream
    The installer stream
  .PARAMETER PreserveReadError
    Propagate source and budget failures during candidate validation.
  #>
  [OutputType([long])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer stream')]
    [System.IO.Stream]$Stream,
    [switch]$PreserveReadError
  )

  # Try the terminal window first. On a miss, scan the remaining prefix once, with enough
  # overlap to find a split marker but not enough to test any marker start twice.
  $SearchEnd = $Stream.Length
  $SearchStart = [Math]::Max(0L, $SearchEnd - 1MB)
  $Overlap = $Script:ADVANCED_INSTALLER_MAGIC.Length - 1
  $RemainingCandidates = 4096
  while ($SearchEnd -gt 0 -and $RemainingCandidates -gt 0) {
    $MagicOffsets = @(Find-BinaryPattern -Stream $Stream -Pattern $Script:ADVANCED_INSTALLER_MAGIC `
        -StartOffset $SearchStart -Length ($SearchEnd - $SearchStart) -Maximum $RemainingCandidates -Reverse)
    foreach ($MagicOffset in $MagicOffsets) {
      $FooterOffset = $MagicOffset - $Script:ADVANCED_INSTALLER_FOOTER_MAGIC_OFFSET
      if (Test-AdvancedInstallerFooterOffset -Stream $Stream -FooterOffset $FooterOffset -PreserveReadError:$PreserveReadError) { return $FooterOffset }
    }
    if ($SearchStart -eq 0) { break }
    $RemainingCandidates -= $MagicOffsets.Count
    $SearchEnd = $SearchStart + $Overlap
    $SearchStart = 0L
  }

  $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
      [IO.InvalidDataException]::new('The installer does not contain an Advanced Installer footer'),
      'AdvancedInstaller.FooterNotFound', 'InvalidData', $null))
}

function Resolve-AdvancedInstallerExtractionPath {
  <#
  .SYNOPSIS
    Resolve a payload-relative path under the extraction root and block path traversal
  .PARAMETER DestinationPath
    The extraction root
  .PARAMETER RelativePath
    The payload-relative path from the installer metadata
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The extraction root')]
    [string]$DestinationPath,

    [Parameter(Mandatory, HelpMessage = 'The payload-relative path from the installer metadata')]
    [string]$RelativePath
  )

  return Resolve-SafeExtractionPath -DestinationPath $DestinationPath -RelativePath $RelativePath
}

function Write-AdvancedInstallerStream {
  <#
  .SYNOPSIS
    Copy an exact byte range from a source stream to a destination stream
  .PARAMETER SourceStream
    The source stream
  .PARAMETER DestinationStream
    The destination stream
  .PARAMETER Length
    The number of bytes to copy
  #>
  param (
    [Parameter(Mandatory, HelpMessage = 'The source stream')]
    [System.IO.Stream]$SourceStream,

    [Parameter(Mandatory, HelpMessage = 'The destination stream')]
    [System.IO.Stream]$DestinationStream,

    [Parameter(Mandatory, HelpMessage = 'The number of bytes to copy')]
    [long]$Length
  )

  $null = Copy-BoundedStream -Source $SourceStream -Destination $DestinationStream -MaximumBytes $Length -ExpectedBytes $Length
}

function Write-AdvancedInstallerEntry {
  <#
  .SYNOPSIS
    Extract a single embedded Advanced Installer payload to disk
  .PARAMETER Path
    The path to the installer
  .PARAMETER Entry
    The parsed Advanced Installer payload entry
  .PARAMETER DestinationPath
    The target file path
  #>
  [OutputType([System.IO.FileInfo])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The parsed Advanced Installer payload entry')]
    [psobject]$Entry,

    [Parameter(Mandatory, HelpMessage = 'The target file path')]
    [string]$DestinationPath
  )

  $null = New-Item -Path ([System.IO.Path]::GetDirectoryName($DestinationPath)) -ItemType Directory -Force

  $ExternalProperty = $Entry.PSObject.Properties['IsExternal']
  $IsExternal = $null -ne $ExternalProperty -and [bool]$ExternalProperty.Value
  $SourcePath = if ($IsExternal) {
    if ($Entry.MissingExternal -or -not (Test-Path -LiteralPath $Entry.SourcePath -PathType Leaf)) {
      throw "The Advanced Installer external resource is missing: $($Entry.Name)"
    }
    (Get-Item -LiteralPath $Entry.SourcePath -Force).FullName
  } else {
    (Get-Item -LiteralPath $Path -Force).FullName
  }

  # Expanding an external media set beside setup.exe may select the sibling itself as the target.
  # In that case the desired bytes are already present and opening with Create would destroy them.
  if ($IsExternal -and $SourcePath -eq [IO.Path]::GetFullPath($DestinationPath)) {
    return Get-Item -LiteralPath $SourcePath -Force
  }

  $SourceStream = $null
  $DestinationStream = $null
  try {
    $SourceStream = [System.IO.File]::OpenRead($SourcePath)
    $DestinationStream = [System.IO.File]::Open($DestinationPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)

    # Embedded catalog offsets are absolute file offsets. External records name a complete sibling
    # file and therefore start at offset zero in their own bounded source stream.
    $null = $SourceStream.Seek($IsExternal ? 0 : $Entry.Offset, 'Begin')

    # Advanced Installer marks some payloads with an XOR-obfuscated header. Only the leading block is transformed.
    $DecodedHeaderLength = [int][Math]::Min([long]$Entry.XorLength, [long]$Entry.Size)
    if ($DecodedHeaderLength -gt 0) {
      $HeaderBytes = New-Object 'byte[]' $DecodedHeaderLength
      try {
        $SourceStream.ReadExactly($HeaderBytes, 0, $DecodedHeaderLength)
      } catch [System.IO.EndOfStreamException] {
        throw 'Unexpected end of stream while decoding an Advanced Installer payload header'
      }
      for ($Index = 0; $Index -lt $DecodedHeaderLength; $Index++) {
        $HeaderBytes[$Index] = $HeaderBytes[$Index] -bxor 0xFF
      }
      $DestinationStream.Write($HeaderBytes, 0, $HeaderBytes.Length)
    }

    Write-AdvancedInstallerStream -SourceStream $SourceStream -DestinationStream $DestinationStream -Length ($Entry.Size - $DecodedHeaderLength)
    $DestinationStream.Flush()
    return Get-Item -Path $DestinationPath -Force
  } finally {
    if ($DestinationStream) { $DestinationStream.Close() }
    if ($SourceStream) { $SourceStream.Close() }
  }
}

function Expand-AdvancedInstallerArchive {
  <#
  .SYNOPSIS
    Expand a nested 7z payload produced by Advanced Installer
  .PARAMETER Path
    The path to the extracted archive
  .PARAMETER DestinationPath
    The directory where the archive contents should be written
  .PARAMETER Name
    Optional wildcard selecting nested archive paths or file names.
  .PARAMETER CollisionAction
    Behavior when a nested output path already exists.
  .PARAMETER MaximumExpandedBytes
    Maximum aggregate bytes allowed to be written from this archive.
  .PARAMETER WrittenBytes
    Optional reference receiving the aggregate bytes written by this call.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([string])]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Path', HelpMessage = 'The path to the extracted archive')]
    [string]$Path,

    [Parameter(Mandatory, ParameterSetName = 'Stream', HelpMessage = 'A seekable stream containing the nested 7z archive')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The directory where the archive contents should be written')]
    [string]$DestinationPath,

    [string]$Name = '*',

    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')]
    [string]$CollisionAction = 'Rename',

    [ValidateRange(1, [long]::MaxValue)]
    [long]$MaximumExpandedBytes = [long](Get-InstallerToolkitLimits).ArchiveMaximumExpandedBytes,

    [ref]$WrittenBytes
  )

  $DestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
  $null = New-Item -Path $DestinationPath -ItemType Directory -Force
  $Archive = if ($PSCmdlet.ParameterSetName -eq 'Stream') {
    Open-AdvancedInstallerArchive -Stream $Stream
  } else {
    Open-AdvancedInstallerArchive -Path $Path
  }
  try {
    $Reserved = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    [long]$Remaining = $MaximumExpandedBytes
    [long]$Expanded = 0
    for ($Index = 0; $Index -lt $Archive.Count; ++$Index) {
      $Entry = $Archive.ReadEntry($Index)
      if ($Entry.IsDirectory -or !($Entry.Name) -or !(Test-ExtractionPattern -Path $Entry.Name -Pattern $Name)) { continue }
      if ($Entry.IsLink) { throw "Archive links and nonregular files are not extracted: $($Entry.Name)" }
      $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $Entry.Name `
        -CollisionAction $CollisionAction -ReservedPath $Reserved
      if (!$Target.ShouldWrite) { continue }
      if ([long]$Entry.Length -gt $Remaining) {
        throw [System.IO.InvalidDataException]::new("Advanced Installer nested archive extraction exceeds the maximum expanded byte limit ($MaximumExpandedBytes).")
      }
      $Archive.WriteEntry($Entry.Index, $DestinationPath, $Target.Path, ($Target.Disposition -eq 'Overwrite'), $Remaining)
      $Remaining -= [long]$Entry.Length
      $Expanded += [long]$Entry.Length
    }
    if ($null -ne $WrittenBytes) { $WrittenBytes.Value = $Expanded }
    return (Get-Item -Path $DestinationPath -Force).FullName
  } finally {
    $Archive.Dispose()
  }
}

function Get-AdvancedInstallerArchiveInfo {
  <#
  .SYNOPSIS
    Inspect a nested Advanced Installer archive for MSI and AES evidence without extracting entries
  .PARAMETER Path
    The path to the extracted archive
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Path', HelpMessage = 'The path to the extracted archive')]
    [string]$Path,

    [Parameter(Mandatory, ParameterSetName = 'Stream', HelpMessage = 'A seekable stream containing the nested 7z archive')]
    [System.IO.Stream]$Stream
  )

  $Archive = $null
  try {
    $Archive = if ($PSCmdlet.ParameterSetName -eq 'Stream') {
      Open-AdvancedInstallerArchive -Stream $Stream
    } else {
      Open-AdvancedInstallerArchive -Path $Path
    }
    $EntryCount = 0
    $EncryptedEntryCount = 0
    $HasMsi = $false
    for ($Index = 0; $Index -lt $Archive.Count; ++$Index) {
      $Entry = $Archive.ReadEntry($Index)
      if ($Entry.IsDirectory) { continue }
      $EntryCount++
      if ($Entry.IsEncrypted) {
        $EncryptedEntryCount++
      }
      if ($Entry.Name -like '*.msi') { $HasMsi = $true }
    }
    return [pscustomobject][ordered]@{
      IsEncrypted         = $EncryptedEntryCount -gt 0
      Encryption          = $EncryptedEntryCount -gt 0 ? 'AES-256' : $null
      HeaderEncrypted     = $false
      HasMsi              = $HasMsi
      EntryCount          = $EntryCount
      EncryptedEntryCount = $EncryptedEntryCount
      Diagnostics         = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]@()) -Source 'AdvancedInstaller' -Kind Incomplete -Areas Metadata)
    }
  } catch [Dumplings.AdvancedInstaller.EncryptedArchiveHeaderException] {
    return [pscustomobject][ordered]@{
      IsEncrypted         = $true
      Encryption          = 'AES-256'
      HeaderEncrypted     = $true
      HasMsi              = $null
      EntryCount          = $null
      EncryptedEntryCount = $null
      Diagnostics         = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]@('The Advanced Installer 7z header is encrypted, so nested paths cannot be enumerated without the authoring password.')) -Source 'AdvancedInstaller' -Kind Incomplete -Areas Metadata)
    }
  } finally {
    if ($Archive) { $Archive.Dispose() }
  }
}

function Test-AdvancedInstallerIsApplicationFilesArchive {
  param ([Parameter(Mandatory)][psobject]$Entry)

  $PayloadRoute = $Script:AdvancedInstallerCatalog.PayloadRoutes['selector-v1']
  $HasSelector = $null -ne $Entry.PSObject.Properties['SelectorType'] -and
  $null -ne $Entry.PSObject.Properties['SelectorGroup'] -and
  $null -ne $Entry.SelectorType -and
  $null -ne $Entry.SelectorGroup

  if ($HasSelector) {
    foreach ($FilesSelector in @($PayloadRoute.ArchiveFilesSelectors)) {
      $SelectorPair = if ($FilesSelector -is [System.Collections.IDictionary]) {
        @([int]$FilesSelector.SelectorType, [int]$FilesSelector.SelectorGroup)
      } else {
        [object[]]$FilesSelector
      }
      if (Test-AdvancedInstallerPayloadSelector -Entry $Entry -Selector $SelectorPair) { return $true }
    }
    return $false
  }
  return [System.IO.Path]::GetFileName($Entry.Name) -ieq 'FILES.7z'
}

function Test-AdvancedInstallerNestedArchiveCandidate {
  <#
  .SYNOPSIS
    Test whether a nested Advanced Installer archive should be inspected for MSI payloads
  .PARAMETER Entry
    The parsed Advanced Installer payload entry
  .PARAMETER Path
    The extracted archive path
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The parsed Advanced Installer payload entry')]
    [psobject]$Entry,

    [Parameter(Mandatory, HelpMessage = 'The extracted archive path')]
    [string]$Path
  )

  $PayloadRoute = $Script:AdvancedInstallerCatalog.PayloadRoutes['selector-v1']
  $HasSelector = $null -ne $Entry.PSObject.Properties['SelectorType'] -and
  $null -ne $Entry.PSObject.Properties['SelectorGroup'] -and
  $null -ne $Entry.SelectorType -and
  $null -ne $Entry.SelectorGroup

  if ($HasSelector) {
    # Selector (3, 7) is the compressed main package. Historical builders can give that physical 7z
    # stream the eventual MSI name, so filename extension alone is not authoritative.
    if (Test-AdvancedInstallerPayloadSelector -Entry $Entry -Selector ([object[]]$PayloadRoute.ArchiveMsiSelector)) { return $true }

    # Selectors (3, 6) (classic/external role 6) and (8, 6) (modern embedded) carry compressed
    # application files (for example FILES.7z or <prefix>-FILES.7z) rather than MSI databases.
    if (Test-AdvancedInstallerIsApplicationFilesArchive -Entry $Entry) { return $false }
  } elseif ([System.IO.Path]::GetFileName($Entry.Name) -ieq 'FILES.7z') {
    # Minimal synthetic entries without selector metadata still avoid expanding FILES.7z.
    return $false
  }

  return [System.IO.Path]::GetExtension($Path) -ieq '.7z'
}

function Resolve-AdvancedInstallerMatch {
  <#
  .SYNOPSIS
    Resolve a deterministic payload match from an Advanced Installer extraction
  .PARAMETER Item
    The collection to search
  .PARAMETER Pattern
    The file name or wildcard pattern
  #>
  [OutputType([System.IO.FileInfo])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The collection to search')]
    [System.IO.FileInfo[]]$Item,

    [Parameter(Mandatory, HelpMessage = 'The file name or wildcard pattern')]
    [string]$Pattern
  )

  $Match = $Item.Where({ $_.Name -like $Pattern -or $_.FullName -like "*\$Pattern" })
  if (-not $Match) { throw "No MSI files matched the Advanced Installer pattern: $Pattern" }

  $ExactMatches = $Match.Where({ $_.Name -eq $Pattern -or $_.FullName.EndsWith($Pattern, [System.StringComparison]::OrdinalIgnoreCase) })
  if ($ExactMatches.Count -eq 1) { return $ExactMatches[0] }
  if ($Match.Count -eq 1) { return $Match[0] }

  throw "Multiple MSI files matched the Advanced Installer pattern: $Pattern"
}

function New-AdvancedInstallerTempFolder {
  <#
  .SYNOPSIS
    Create a temporary directory for transient Advanced Installer extraction work
  #>
  [OutputType([string])]
  param ()

  $Path = Join-Path ([System.IO.Path]::GetTempPath()) ([System.Guid]::NewGuid().ToString('N'))
  $null = New-Item -Path $Path -ItemType Directory -Force
  return $Path
}

function Read-AdvancedInstallerEntryData {
  <#
  .SYNOPSIS
    Read and decode one bounded Advanced Installer payload entry
  .PARAMETER Stream
    The open installer stream
  .PARAMETER Entry
    The parsed payload-table entry
  .PARAMETER MaximumBytes
    The maximum accepted payload size
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The open installer stream')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The parsed payload-table entry')]
    [psobject]$Entry,

    [Parameter(Mandatory, HelpMessage = 'The maximum accepted payload size')]
    [long]$MaximumBytes
  )

  if ($Entry.Size -lt 0 -or $Entry.Size -gt $MaximumBytes -or $Entry.Size -gt [int]::MaxValue) {
    throw "The Advanced Installer payload '$($Entry.Name)' exceeds the bounded read limit"
  }

  # External configuration is a complete sibling file; embedded configuration uses an absolute
  # range in setup.exe. Both paths retain the same bounded size and transform handling.
  $ExternalProperty = $Entry.PSObject.Properties['IsExternal']
  $IsExternal = $null -ne $ExternalProperty -and [bool]$ExternalProperty.Value
  if ($IsExternal) {
    if ($Entry.MissingExternal -or -not (Test-Path -LiteralPath $Entry.SourcePath -PathType Leaf)) {
      throw "The Advanced Installer external resource is missing: $($Entry.Name)"
    }
    $ExternalStream = [IO.File]::OpenRead($Entry.SourcePath)
    try {
      $Bytes = Read-AdvancedInstallerByteRange -Stream $ExternalStream -Offset 0 -Length ([int]$Entry.Size)
    } finally {
      $ExternalStream.Dispose()
    }
  } else {
    $Bytes = Read-AdvancedInstallerByteRange -Stream $Stream -Offset $Entry.Offset -Length ([int]$Entry.Size)
  }
  $DecodedHeaderLength = [int][Math]::Min([long]$Entry.XorLength, [long]$Bytes.Length)
  for ($Index = 0; $Index -lt $DecodedHeaderLength; $Index++) {
    $Bytes[$Index] = $Bytes[$Index] -bxor 0xFF
  }
  return , $Bytes
}

function ConvertFrom-AdvancedInstallerIniData {
  <#
  .SYNOPSIS
    Parse an embedded Advanced Installer INI payload without executing the bootstrapper
  .PARAMETER Bytes
    The decoded INI bytes
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The decoded INI bytes')]
    [byte[]]$Bytes
  )

  # Prefer explicit BOMs, then recognize the NUL distribution of the builder's usual UTF-16LE
  # output before falling back to UTF-8 for older stubs.
  if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
    $Text = [System.Text.Encoding]::Unicode.GetString($Bytes, 2, $Bytes.Length - 2)
  } elseif ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
    $Text = [System.Text.Encoding]::BigEndianUnicode.GetString($Bytes, 2, $Bytes.Length - 2)
  } elseif ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
    $Text = [System.Text.Encoding]::UTF8.GetString($Bytes, 3, $Bytes.Length - 3)
  } else {
    # Advanced Installer normally emits UTF-16LE configuration. Retain support for older ANSI/UTF-8 stubs.
    $LooksUtf16 = $Bytes.Length -ge 4 -and $Bytes[1] -eq 0 -and $Bytes[3] -eq 0
    $Text = $LooksUtf16 ? [System.Text.Encoding]::Unicode.GetString($Bytes) : [System.Text.Encoding]::UTF8.GetString($Bytes)
  }

  # Parse literal sections and assignments only. Runtime substitutions remain strings and cannot
  # redirect static payload selection.
  $Sections = [ordered]@{}
  $CurrentSection = $null
  foreach ($Line in @($Text.TrimStart([char]0xFEFF) -split '\r\n|\n|\r')) {
    $TrimmedLine = $Line.Trim()
    if ([string]::IsNullOrWhiteSpace($TrimmedLine) -or $TrimmedLine.StartsWith(';') -or $TrimmedLine.StartsWith('#')) { continue }

    if ($TrimmedLine -match '^\[(?<Name>[^\]]+)\]$') {
      $CurrentSection = $Matches.Name.Trim()
      if (-not $Sections.Contains($CurrentSection)) { $Sections[$CurrentSection] = [ordered]@{} }
      continue
    }

    if ($null -eq $CurrentSection -or $TrimmedLine -notmatch '^(?<Name>[^=]+?)=(?<Value>.*)$') { continue }
    $Sections[$CurrentSection][$Matches.Name.Trim()] = $Matches.Value.Trim()
  }

  $Result = [ordered]@{}
  foreach ($SectionName in $Sections.Keys) {
    $Result[$SectionName] = [pscustomobject]$Sections[$SectionName]
  }
  return [pscustomobject]$Result
}

function Get-AdvancedInstallerSettingValue {
  <#
  .SYNOPSIS
    Read a named value from a parsed Advanced Installer INI section
  .PARAMETER Section
    The parsed INI section
  .PARAMETER Name
    The setting name
  #>
  param (
    [AllowNull()]
    [psobject]$Section,

    [Parameter(Mandatory, HelpMessage = 'The setting name')]
    [string]$Name
  )

  if ($null -eq $Section) { return $null }
  $Property = $Section.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
  return $null -eq $Property ? $null : $Property.Value
}

function Add-AdvancedInstallerArchitectureSuffix {
  <#
  .SYNOPSIS
    Insert the architecture suffix used by mixed Advanced Installer packages
  .PARAMETER Path
    The base MSI path
  .PARAMETER Suffix
    The suffix inserted immediately before the extension
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The base MSI path')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The suffix inserted immediately before the extension')]
    [string]$Suffix
  )

  $Extension = [System.IO.Path]::GetExtension($Path)
  if ([string]::IsNullOrWhiteSpace($Extension)) { return "$Path$Suffix" }
  return $Path.Substring(0, $Path.Length - $Extension.Length) + $Suffix + $Extension
}

function Add-AdvancedInstallerUrlArchitectureSuffix {
  <#
  .SYNOPSIS
    Insert an architecture suffix into a download URL while retaining its query and fragment
  .PARAMETER Url
    The configured main application URL
  .PARAMETER Suffix
    The suffix inserted immediately before the path extension
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The configured main application URL')]
    [string]$Url,

    [Parameter(Mandatory, HelpMessage = 'The suffix inserted immediately before the path extension')]
    [string]$Suffix
  )

  $SuffixStart = $Url.Length
  foreach ($Delimiter in @('?', '#')) {
    $DelimiterIndex = $Url.IndexOf($Delimiter, [System.StringComparison]::Ordinal)
    if ($DelimiterIndex -ge 0 -and $DelimiterIndex -lt $SuffixStart) { $SuffixStart = $DelimiterIndex }
  }

  $PathPart = $Url.Substring(0, $SuffixStart)
  $Tail = $Url.Substring($SuffixStart)
  return (Add-AdvancedInstallerArchitectureSuffix -Path $PathPart -Suffix $Suffix) + $Tail
}

function Test-AdvancedInstallerPayloadSelector {
  <#
  .SYNOPSIS
    Test one catalog entry against a declarative payload selector.
  .PARAMETER Entry
    Parsed Advanced Installer catalog entry.
  .PARAMETER Selector
    Two-element selector tuple containing the type and group values.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][psobject]$Entry,
    [Parameter(Mandatory)][object[]]$Selector
  )

  return $Selector.Count -eq 2 -and [int]$Entry.SelectorType -eq [int]$Selector[0] -and [int]$Entry.SelectorGroup -eq [int]$Selector[1]
}

function Get-AdvancedInstallerLocalizedProductCodeInfo {
  <#
  .SYNOPSIS
    Parse per-LCID ProductCode mappings from Advanced Installer GeneralOptions INI metadata.
  .PARAMETER GeneralOptions
    Parsed GeneralOptions section from the embedded bootstrapper INI.
  #>
  [OutputType([pscustomobject])]
  param ([AllowNull()][psobject]$GeneralOptions)

  $GuidPattern = '^\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}$'
  $RawProductCode = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name 'ProductCode')
  $RawDefaultProdCode = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name 'DefaultProdCode')
  $DefaultProductCode = ($RawDefaultProdCode -match $GuidPattern) ? $RawDefaultProdCode : $null
  $LocalizedMap = [ordered]@{}
  $Entries = [Collections.Generic.List[object]]::new()
  $DistinctSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $ParseWarnings = [Collections.Generic.List[string]]::new()
  $IsConsistent = $true

  if (-not [string]::IsNullOrWhiteSpace($RawProductCode)) {
    $Trimmed = $RawProductCode.Trim()
    if ($Trimmed -match $GuidPattern) {
      # A single bare GUID carries no LCID selector evidence; record it only as default fallback.
      if (-not $DefaultProductCode) { $DefaultProductCode = $Trimmed }
      elseif ($DefaultProductCode -ine $Trimmed) {
        $IsConsistent = $false
        $ParseWarnings.Add("GeneralOptions ProductCode '$Trimmed' conflicts with DefaultProdCode '$DefaultProductCode'.")
      }
      $null = $DistinctSet.Add($Trimmed)
    } else {
      $Tokens = @($Trimmed -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
      foreach ($Token in $Tokens) {
        if ($Token -notmatch '^(?<Lcid>\d+):(?<Guid>\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\})$') {
          $IsConsistent = $false
          $ParseWarnings.Add("Unrecognized Advanced Installer ProductCode token '$Token' in GeneralOptions.")
          continue
        }
        [int]$Lcid = 0
        if (-not [int]::TryParse($Matches.Lcid, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$Lcid) -or $Lcid -le 0) {
          $IsConsistent = $false
          $ParseWarnings.Add("Invalid LCID '$($Matches.Lcid)' in Advanced Installer GeneralOptions ProductCode.")
          continue
        }
        $Guid = $Matches.Guid
        $Key = [string]$Lcid
        if ($LocalizedMap.Contains($Key)) {
          if ($LocalizedMap[$Key] -ine $Guid) {
            $IsConsistent = $false
            $ParseWarnings.Add("Conflicting ProductCode values for LCID $Key in Advanced Installer GeneralOptions.")
          }
          continue
        }
        $CultureName = $null
        try {
          $Culture = [Globalization.CultureInfo]::GetCultureInfo($Lcid)
          if ($Culture -and -not [string]::IsNullOrWhiteSpace($Culture.Name)) { $CultureName = $Culture.Name }
        } catch { $null = $_ }
        $LocalizedMap[$Key] = $Guid
        $Entries.Add([pscustomobject][ordered]@{
            Lcid        = $Lcid
            CultureName = $CultureName
            ProductCode = $Guid
          })
        $null = $DistinctSet.Add($Guid)
      }
    }
  }

  if ($DefaultProductCode -and $LocalizedMap.Count -gt 0 -and -not $DistinctSet.Contains($DefaultProductCode)) {
    $IsConsistent = $false
    $ParseWarnings.Add("DefaultProdCode '$DefaultProductCode' does not appear in the GeneralOptions ProductCode language map.")
  }
  if (-not $DefaultProductCode -and $DistinctSet.Count -eq 1) {
    foreach ($SingleGuid in $DistinctSet) { $DefaultProductCode = $SingleGuid; break }
  }

  return [pscustomobject][ordered]@{
    RawProductCode           = [string]::IsNullOrWhiteSpace($RawProductCode) ? $null : $RawProductCode
    DefaultProductCode       = $DefaultProductCode
    LocalizedProductCodes    = $LocalizedMap
    Entries                  = [object[]]$Entries.ToArray()
    DistinctProductCodes     = [string[]]@($DistinctSet)
    HasLocalizedProductCodes = $Entries.Count -gt 0
    HasMultipleProductCodes  = $DistinctSet.Count -gt 1
    IsConsistent             = $IsConsistent
    ParseWarnings            = [string[]]$ParseWarnings.ToArray()
  }
}

function Resolve-AdvancedInstallerLocaleProductCode {
  <#
  .SYNOPSIS
    Match a requested BCP-47 locale or decimal LCID against parsed Advanced Installer ProductCode entries.
  .PARAMETER LocalizationInfo
    Parsed result from Get-AdvancedInstallerLocalizedProductCodeInfo.
  .PARAMETER Locale
    Requested BCP-47 locale tag (for example en-US, de-DE) or decimal LCID string (for example 1033, 1031).
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][psobject]$LocalizationInfo,
    [Parameter(Mandatory)][string]$Locale
  )

  $Trimmed = $Locale.Trim()
  $Entries = @($LocalizationInfo.Entries)
  if ([string]::IsNullOrWhiteSpace($Trimmed) -or $Entries.Count -eq 0) {
    return [pscustomobject]@{ Matched = $false; Entry = $null; Reason = 'NoLocalizedEntries' }
  }

  # 1. Exact decimal LCID match (works even for custom/unknown LCIDs without CultureInfo entries).
  [int]$RequestedLcid = 0
  if ($Trimmed -match '^\d+$' -and [int]::TryParse($Trimmed, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$RequestedLcid) -and $RequestedLcid -gt 0) {
    $ExactLcid = @($Entries | Where-Object { $_.Lcid -eq $RequestedLcid })
    if ($ExactLcid.Count -eq 1) { return [pscustomobject]@{ Matched = $true; Entry = $ExactLcid[0]; Reason = 'ExactLcid' } }
    return [pscustomobject]@{ Matched = $false; Entry = $null; Reason = 'LocaleNotFound' }
  }

  # 2. Exact BCP-47 culture name or CultureInfo LCID match.
  $ExactCulture = @($Entries | Where-Object { $_.CultureName -and $_.CultureName.Equals($Trimmed, [StringComparison]::OrdinalIgnoreCase) })
  if ($ExactCulture.Count -eq 1) { return [pscustomobject]@{ Matched = $true; Entry = $ExactCulture[0]; Reason = 'ExactCultureName' } }

  $RequestedCulture = $null
  try { $RequestedCulture = [Globalization.CultureInfo]::GetCultureInfo($Trimmed) } catch { $RequestedCulture = $null }
  if ($RequestedCulture -and $RequestedCulture.LCID -gt 0 -and -not $RequestedCulture.IsNeutralCulture) {
    $ByLcid = @($Entries | Where-Object { $_.Lcid -eq $RequestedCulture.LCID })
    if ($ByLcid.Count -eq 1) { return [pscustomobject]@{ Matched = $true; Entry = $ByLcid[0]; Reason = 'CultureLcid' } }
    return [pscustomobject]@{ Matched = $false; Entry = $null; Reason = 'LocaleNotFound' }
  }

  # 3. Bare neutral language tag (for example "de" or "fr"): match only when unambiguous.
  if ($RequestedCulture -and $RequestedCulture.IsNeutralCulture -and $Trimmed -notmatch '[-_]') {
    $BaseLang = $RequestedCulture.TwoLetterISOLanguageName
    $SameBase = @($Entries | Where-Object {
        if (-not $_.CultureName) { return $false }
        try { ([Globalization.CultureInfo]::GetCultureInfo($_.CultureName)).TwoLetterISOLanguageName.Equals($BaseLang, [StringComparison]::OrdinalIgnoreCase) } catch { $false }
      })
    if ($SameBase.Count -eq 1) { return [pscustomobject]@{ Matched = $true; Entry = $SameBase[0]; Reason = 'SoleNeutralLanguageMatch' } }
    if ($SameBase.Count -gt 1) { return [pscustomobject]@{ Matched = $false; Entry = $null; Reason = 'AmbiguousNeutralLocale' } }
  }

  return [pscustomobject]@{ Matched = $false; Entry = $null; Reason = 'LocaleNotFound' }
}

function Get-AdvancedInstallerMsiPayloadSelection {
  <#
  .SYNOPSIS
    Reproduce the bootstrapper's main MSI path selection from payload-table and INI metadata
  .PARAMETER File
    The parsed payload-table entries
  .PARAMETER GeneralOptions
    The parsed GeneralOptions INI section
  .PARAMETER PayloadRoute
    Catalog-selected payload route descriptor.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The parsed payload-table entries')]
    [object[]]$File,

    [AllowNull()]
    [psobject]$GeneralOptions,

    [System.Collections.IDictionary]$PayloadRoute = $Script:AdvancedInstallerCatalog.PayloadRoutes['selector-v1']
  )

  # Reproduce the SFX's decision order from configuration and selector tuples rather than choosing
  # an arbitrary MSI by filename or architecture metadata.
  $MainAppUrl = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name 'MainAppURL')
  $AllPlatformsValue = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name 'AllPlatforms')
  $AllPlatforms = $AllPlatformsValue -match '^(?i:true|yes|1)$'

  # MainAppURL is checked before the embedded branch by the SFX. Do not silently
  # substitute an embedded MSI when the runtime would download a different payload.
  if (-not [string]::IsNullOrWhiteSpace($MainAppUrl)) {
    $PlatformMainAppUrl = $AllPlatforms ? (Add-AdvancedInstallerUrlArchitectureSuffix -Url $MainAppUrl -Suffix '.x64') : $MainAppUrl
    return [pscustomobject]@{
      SelectionMethod           = 'MainAppUrl'
      ArchitectureSelectionMode = $AllPlatforms ? 'Wow64Suffix' : 'FixedPath'
      SourceEntryName           = $null
      SourceEntryIndex          = $null
      SourceKind                = 'Download'
      BaseMsiPath               = $null
      X86MsiPath                = $null
      X64MsiPath                = $null
      Arm64MsiPath              = $null
      AllPlatforms              = $AllPlatforms
      MainAppUrl                = $MainAppUrl
      X86MainAppUrl             = $MainAppUrl
      X64MainAppUrl             = $PlatformMainAppUrl
      Arm64MainAppUrl           = $PlatformMainAppUrl
    }
  }

  # The SFX first resolves selector (1, 0) for a direct MSI or selector (3, 7) for
  # a compressed main package. For the archive form it replaces the archive extension with .msi.
  $DirectSelector = [object[]]$PayloadRoute.DirectMsiSelector
  $ArchiveSelector = [object[]]$PayloadRoute.ArchiveMsiSelector
  $DirectEntry = $File | Where-Object {
    (Test-AdvancedInstallerPayloadSelector -Entry $_ -Selector $DirectSelector) -and [System.IO.Path]::GetExtension($_.Name) -ieq '.msi'
  } | Select-Object -First 1
  $ArchiveEntry = $File | Where-Object {
    Test-AdvancedInstallerPayloadSelector -Entry $_ -Selector $ArchiveSelector
  } | Select-Object -First 1

  $SourceEntry = $DirectEntry ?? $ArchiveEntry
  $BaseMsiPath = if ($DirectEntry) {
    $DirectEntry.Name
  } elseif ($ArchiveEntry) {
    [System.IO.Path]::ChangeExtension($ArchiveEntry.Name, '.msi')
  } else {
    $null
  }

  if ([string]::IsNullOrWhiteSpace($BaseMsiPath)) { return $null }
  $PlatformMsiPath = $AllPlatforms ? (Add-AdvancedInstallerArchitectureSuffix -Path $BaseMsiPath -Suffix '.x64') : $BaseMsiPath
  $IsExternal = $SourceEntry.PSObject.Properties['IsExternal'] -and [bool]$SourceEntry.IsExternal

  return [pscustomobject]@{
    SelectionMethod           = 'PayloadTable'
    ArchitectureSelectionMode = $AllPlatforms ? 'Wow64Suffix' : 'FixedPath'
    SourceEntryName           = $SourceEntry.Name
    SourceEntryIndex          = $SourceEntry.Index
    SourceKind                = if ($DirectEntry) { $IsExternal ? 'ExternalMsi' : 'EmbeddedMsi' } else { $IsExternal ? 'ExternalArchive' : 'EmbeddedArchive' }
    BaseMsiPath               = $BaseMsiPath
    X86MsiPath                = $BaseMsiPath
    X64MsiPath                = $PlatformMsiPath
    # AllPlatforms uses IsWow64Process, so an x86 stub under ARM64 follows the .x64 path.
    # A fixed-path bootstrapper always selects its base MSI; MSI metadata validates compatibility.
    Arm64MsiPath              = $PlatformMsiPath
    AllPlatforms              = $AllPlatforms
    MainAppUrl                = [string]::IsNullOrWhiteSpace($MainAppUrl) ? $null : $MainAppUrl
    X86MainAppUrl             = $null
    X64MainAppUrl             = $null
    Arm64MainAppUrl           = $null
  }
}

function Get-AdvancedInstallerPlatformPayloadSelection {
  <#
  .SYNOPSIS
    Project the MSI/MSIX operating-system selection encoded by a modern bootstrapper.
  .PARAMETER File
    Parsed payload-table entries.
  .PARAMETER GeneralOptions
    Parsed GeneralOptions INI section.
  .PARAMETER PayloadRoute
    Catalog-selected payload route descriptor.
  .PARAMETER MsiPayloadSelection
    Previously resolved legacy MSI selection evidence.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][object[]]$File,
    [AllowNull()][psobject]$GeneralOptions,
    [Parameter(Mandatory)][System.Collections.IDictionary]$PayloadRoute,
    [AllowNull()][psobject]$MsiPayloadSelection
  )

  $MsixSelector = [object[]]$PayloadRoute.MsixPackageSelector
  if ($MsixSelector.Count -ne 2) { return $null }

  # Selector (1, 18) is emitted by Advanced Installer for each embedded APPX/MSIX branch.
  # Keep all records because bundles can contain architecture-specific package files.
  $ModernEntries = @($File | Where-Object {
      Test-AdvancedInstallerPayloadSelector -Entry $_ -Selector $MsixSelector
    })
  if ($ModernEntries.Count -eq 0) { return $null }

  $PackageFullName = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name 'AppxPkId')
  $MinimumWindowsVersion = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name 'AppxVersion')
  $PackageFamilyName = $null
  $PackageArchitecture = $null
  if ($PackageFullName -match '^(?<Name>.+)_(?<Version>\d+(?:\.\d+){3})_(?<Architecture>[^_]+)_[^_]*_(?<PublisherId>[^_]+)$') {
    $PackageFamilyName = "$($Matches.Name)_$($Matches.PublisherId)"
    $PackageArchitecture = $Matches.Architecture
  }

  $ModernPayloads = @($ModernEntries | ForEach-Object {
      [pscustomobject][ordered]@{
        Name          = [string]$_.Name
        Index         = [int]$_.Index
        PackageType   = [IO.Path]::GetExtension([string]$_.Name).TrimStart('.').ToLowerInvariant()
        SelectorType  = [int]$_.SelectorType
        SelectorGroup = [int]$_.SelectorGroup
        Size          = [long]$_.Size
        CanExtract    = [bool]$_.CanExtract
      }
    })

  return [pscustomobject][ordered]@{
    SelectionMethod       = 'OperatingSystemVersion'
    RuntimeRule           = 'UseMsixAtOrAboveMinimumWindowsVersion'
    MinimumWindowsVersion = [string]::IsNullOrWhiteSpace($MinimumWindowsVersion) ? $null : $MinimumWindowsVersion
    PackageFullName       = [string]::IsNullOrWhiteSpace($PackageFullName) ? $null : $PackageFullName
    PackageFamilyName     = $PackageFamilyName
    PackageArchitecture   = $PackageArchitecture
    LegacyMsiSelection    = $MsiPayloadSelection
    ModernPayloads        = [object[]]$ModernPayloads
  }
}

function Read-AdvancedInstallerFooterV1 {
  <#
  .SYNOPSIS
    Read and validate the versioned ADVINSTSFX footer layout.
  .PARAMETER Stream
    Seekable installer stream. The caller owns the stream and its position is restored.
  .PARAMETER FooterOffset
    Absolute offset of the footer whose magic starts at footer-relative offset 0x40.
  .PARAMETER Route
    Catalog footer-route descriptor containing field offsets and parser limits.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][System.IO.Stream]$Stream,
    [Parameter(Mandatory)][long]$FooterOffset,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Route
  )

  $OriginalPosition = $Stream.Position
  try {
    if ($FooterOffset -lt 0 -or $FooterOffset + [int]$Route.MinimumSize -gt $Stream.Length) {
      throw 'The Advanced Installer footer is outside the installer stream'
    }

    $Footer = Read-BinaryBytes -Stream $Stream -Offset $FooterOffset -Count ([int]$Route.MinimumSize)
    $MagicBytes = [Text.Encoding]::ASCII.GetBytes([string]$Route.Magic)
    $ObservedMagic = $Footer[[int]$Route.MagicOffset..([int]$Route.MagicOffset + $MagicBytes.Length - 1)]
    if (-not (Test-BinarySequence -Left $ObservedMagic -Right $MagicBytes)) {
      throw 'The Advanced Installer footer signature is invalid'
    }

    $ExternalFileCount = [BitConverter]::ToUInt32($Footer, [int]$Route.ExternalFileCountOffset)
    $EmbeddedCatalogEnd = [BitConverter]::ToUInt32($Footer, [int]$Route.EmbeddedCatalogEndOffset)
    $EmbeddedFileCount = [BitConverter]::ToUInt32($Footer, [int]$Route.EmbeddedFileCountOffset)
    $StructureVersion = [BitConverter]::ToUInt32($Footer, [int]$Route.StructureVersionOffset)
    $PhysicalFooterOffset = [BitConverter]::ToUInt32($Footer, [int]$Route.PhysicalFooterOffset)
    $CatalogOffset = [BitConverter]::ToUInt32($Footer, [int]$Route.CatalogOffsetOffset)
    $PayloadOffset = [BitConverter]::ToUInt32($Footer, [int]$Route.PayloadOffsetOffset)
    $Flags = [BitConverter]::ToUInt32($Footer, [int]$Route.FlagsOffset)
    $BootstrapperIdRaw = [Text.Encoding]::ASCII.GetString($Footer, [int]$Route.BootstrapperIdOffset, [int]$Route.BootstrapperIdLength)

    if ($PhysicalFooterOffset -ne $FooterOffset) {
      throw 'The Advanced Installer footer self-offset does not identify the footer start'
    }
    if ($EmbeddedFileCount -gt [uint32]$Route.MaximumFileCount -or $ExternalFileCount -gt [uint32]$Route.MaximumFileCount -or ([long]$EmbeddedFileCount + $ExternalFileCount) -eq 0) {
      throw 'The Advanced Installer footer declares invalid embedded or external file counts'
    }
    if ($CatalogOffset -gt $EmbeddedCatalogEnd -or $EmbeddedCatalogEnd -gt $FooterOffset) {
      throw 'The Advanced Installer footer embedded-catalog range is invalid'
    }
    if ($EmbeddedFileCount -gt 0 -and $CatalogOffset -eq $EmbeddedCatalogEnd) {
      throw 'The Advanced Installer embedded catalog is empty despite a non-zero file count'
    }
    if ($ExternalFileCount -eq 0 -and $EmbeddedCatalogEnd -ne $FooterOffset) {
      throw 'The Advanced Installer footer has unclaimed bytes after the embedded catalog'
    }
    if ($ExternalFileCount -gt 0 -and $EmbeddedCatalogEnd -ge $FooterOffset) {
      throw 'The Advanced Installer external-resource table is empty or outside the footer boundary'
    }
    if ($PayloadOffset -ge $CatalogOffset) {
      throw 'The Advanced Installer payload area does not precede the file catalog'
    }
    # Controlled rebuilds produce a fresh RFC 4122 version-4 identifier in N format. Validate both
    # its textual grammar and variant/version bits instead of treating the field as an unverified digest.
    if ($BootstrapperIdRaw -notmatch '^[0-9A-Fa-f]{12}4[0-9A-Fa-f]{3}[89ABab][0-9A-Fa-f]{15}$') {
      throw 'The Advanced Installer footer bootstrapper identifier is not a version-4 GUID in N format'
    }
    $BootstrapperId = [guid]::ParseExact($BootstrapperIdRaw, 'N')

    [pscustomobject][ordered]@{
      Offset                 = [long]$FooterOffset
      Route                  = 'footer-v1'
      StructureVersion       = [uint32]$StructureVersion
      FileCount              = [uint32]$EmbeddedFileCount
      EmbeddedFileCount      = [uint32]$EmbeddedFileCount
      ExternalFileCount      = [uint32]$ExternalFileCount
      CatalogOffset          = [long]$CatalogOffset
      CatalogEndOffset       = [long]$EmbeddedCatalogEnd
      ExternalTableOffset    = [long]$EmbeddedCatalogEnd
      ExternalTableEndOffset = [long]$FooterOffset
      PayloadOffset          = [long]$PayloadOffset
      BootstrapperId         = $BootstrapperId.ToString('B').ToUpperInvariant()
      BootstrapperIdRaw      = $BootstrapperId.ToString('N').ToUpperInvariant()
      Flags                  = [uint32]$Flags
    }
  } finally {
    $null = $Stream.Seek($OriginalPosition, 'Begin')
  }
}

function Get-AdvancedInstallerCatalogEncoding {
  <#
  .SYNOPSIS
    Create the strict text decoder selected by a catalog record route.
  .PARAMETER Name
    Catalog encoding identifier.
  #>
  [OutputType([Text.Encoding])]
  param ([Parameter(Mandatory)][string]$Name)

  switch ($Name) {
    'UTF-16LE' { return [Text.UnicodeEncoding]::new($false, $true, $true) }
    'Windows-1252' {
      [Text.Encoding]::RegisterProvider([Text.CodePagesEncodingProvider]::Instance)
      return [Text.Encoding]::GetEncoding(1252, [Text.EncoderFallback]::ExceptionFallback, [Text.DecoderFallback]::ExceptionFallback)
    }
    default { throw "Unsupported Advanced Installer catalog encoding route: $Name" }
  }
}

function Read-AdvancedInstallerCatalog {
  <#
  .SYNOPSIS
    Parse one fixed-record Advanced Installer payload catalog.
  .PARAMETER Stream
    Seekable installer stream. The caller owns the stream and its position is restored.
  .PARAMETER Footer
    Validated footer projection defining the absolute catalog range.
  .PARAMETER RouteId
    Catalog route identifier from AdvancedInstallerFormatCatalog.psd1.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][System.IO.Stream]$Stream,
    [Parameter(Mandatory)][psobject]$Footer,
    [Parameter(Mandatory)][string]$RouteId
  )

  $Route = $Script:AdvancedInstallerCatalog.CatalogRoutes[$RouteId]
  if (-not $Route) { throw "Unknown Advanced Installer catalog route: $RouteId" }
  $Encoding = Get-AdvancedInstallerCatalogEncoding -Name ([string]$Route.NameEncoding)
  $OriginalPosition = $Stream.Position

  try {
    $null = $Stream.Seek($Footer.CatalogOffset, 'Begin')
    $Reader = [IO.BinaryReader]::new($Stream, [Text.Encoding]::UTF8, $true)
    $Files = [Collections.Generic.List[object]]::new([int]$Footer.FileCount)

    try {
      for ($Index = 0; $Index -lt $Footer.FileCount; $Index++) {
        if ($Stream.Position + [int]$Route.FixedRecordSize -gt $Footer.CatalogEndOffset) {
          throw 'The Advanced Installer file table is truncated'
        }
        $Record = $Reader.ReadBytes([int]$Route.FixedRecordSize)
        if ($Record.Length -ne [int]$Route.FixedRecordSize) { throw 'The Advanced Installer file table is truncated' }

        $NameLength = [BitConverter]::ToUInt32($Record, [int]$Route.NameLengthOffset)
        if ($NameLength -gt 32768) { throw 'The Advanced Installer payload name exceeds the parser limit' }
        $NameByteLength = [long]$NameLength * [int]$Route.NameLengthUnit
        if ($NameByteLength -gt [int]::MaxValue -or $Stream.Position + $NameByteLength -gt $Footer.CatalogEndOffset) {
          throw 'The Advanced Installer payload name is truncated'
        }

        $NameBytes = $Reader.ReadBytes([int]$NameByteLength)
        if ($NameBytes.Length -ne $NameByteLength) { throw 'The Advanced Installer payload name is truncated' }
        $Name = if ($NameLength -eq 0) {
          "unnamed_file_${Index}.bin"
        } else {
          $Encoding.GetString($NameBytes).TrimEnd([char]0)
        }
        if ([string]::IsNullOrWhiteSpace($Name) -or $Name.IndexOf([char]0) -ge 0) {
          throw 'The Advanced Installer payload name is malformed'
        }

        $EntryOffset = [BitConverter]::ToUInt32($Record, [int]$Route.PayloadOffsetOffset)
        $EntrySize = [BitConverter]::ToUInt32($Record, [int]$Route.PayloadSizeOffset)
        if ([long]$EntryOffset + [long]$EntrySize -gt $Footer.CatalogOffset) {
          throw "The Advanced Installer payload '$Name' overlaps the file catalog"
        }

        $EncodingFlag = [int]$Route.TransformFlagOffset -lt 0 ? 0 : [BitConverter]::ToUInt32($Record, [int]$Route.TransformFlagOffset)
        $Files.Add([pscustomobject][ordered]@{
            Index           = [int]$Index
            Name            = $Name
            Size            = [long]$EntrySize
            Offset          = [long]$EntryOffset
            SelectorType    = [int][BitConverter]::ToUInt32($Record, [int]$Route.SelectorTypeOffset)
            SelectorGroup   = [int][BitConverter]::ToUInt32($Record, [int]$Route.SelectorGroupOffset)
            EncodingFlag    = [int]$EncodingFlag
            XorLength       = $EncodingFlag -eq 2 ? $Script:ADVANCED_INSTALLER_XOR_HEADER_SIZE : 0
            TransformRoute  = $EncodingFlag -eq 0 ? 'Plain' : ($EncodingFlag -eq 2 ? 'XorHeader512' : 'Opaque')
            CanExtract      = $EncodingFlag -in @(0, 2)
            IsExternal      = $false
            SourcePath      = $null
            ExternalRole    = $null
            MissingExternal = $false
          })
      }
    } finally {
      $Reader.Dispose()
    }

    if ($Stream.Position -ne $Footer.CatalogEndOffset) {
      throw "The Advanced Installer '$RouteId' catalog did not consume its declared range"
    }

    [pscustomobject][ordered]@{
      RouteId       = $RouteId
      CharacterMode = $Route.NameEncoding -eq 'UTF-16LE' ? 'Unicode' : 'Ansi'
      Files         = [object[]]$Files.ToArray()
    }
  } finally {
    $null = $Stream.Seek($OriginalPosition, 'Begin')
  }
}

function Read-AdvancedInstallerExternalResourceTableV1 {
  <#
  .SYNOPSIS
    Parse the sibling-resource declarations between the embedded catalog and physical footer.
  .PARAMETER Stream
    Seekable installer stream. The caller owns the stream and its position is restored.
  .PARAMETER Footer
    Validated footer projection defining the external table range and count.
  .PARAMETER RouteId
    External-resource route identifier selected from the catalog character mode.
  .PARAMETER InstallerPath
    Resolved installer path whose parent directory contains the declared siblings.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][System.IO.Stream]$Stream,
    [Parameter(Mandatory)][psobject]$Footer,
    [Parameter(Mandatory)][string]$RouteId,
    [Parameter(Mandatory)][string]$InstallerPath
  )

  $Route = $Script:AdvancedInstallerCatalog.ExternalResourceRoutes[$RouteId]
  if (-not $Route) { throw "Unknown Advanced Installer external-resource route: $RouteId" }
  $Encoding = Get-AdvancedInstallerCatalogEncoding -Name ([string]$Route.NameEncoding)
  $PayloadRoute = $Script:AdvancedInstallerCatalog.PayloadRoutes['selector-v1']
  $InstallerDirectory = [IO.Path]::GetDirectoryName($InstallerPath)
  $OriginalPosition = $Stream.Position

  try {
    $null = $Stream.Seek($Footer.ExternalTableOffset, 'Begin')
    $Reader = [IO.BinaryReader]::new($Stream, [Text.Encoding]::UTF8, $true)
    $Files = [Collections.Generic.List[object]]::new([int]$Footer.ExternalFileCount)

    try {
      for ($Index = 0; $Index -lt $Footer.ExternalFileCount; $Index++) {
        if ($Stream.Position + [int]$Route.FixedRecordSize -gt $Footer.ExternalTableEndOffset) {
          throw 'The Advanced Installer external-resource table is truncated'
        }
        $Record = $Reader.ReadBytes([int]$Route.FixedRecordSize)
        if ($Record.Length -ne [int]$Route.FixedRecordSize) { throw 'The Advanced Installer external-resource table is truncated' }

        $Role = [BitConverter]::ToUInt32($Record, [int]$Route.RoleOffset)
        $NameLength = [BitConverter]::ToUInt32($Record, [int]$Route.NameLengthOffset)
        if ($NameLength -eq 0 -or $NameLength -gt 32768) { throw 'The Advanced Installer external-resource name length is invalid' }
        $NameByteLength = [long]$NameLength * [int]$Route.NameLengthUnit
        if ($NameByteLength -gt [int]::MaxValue -or $Stream.Position + $NameByteLength -gt $Footer.ExternalTableEndOffset) {
          throw 'The Advanced Installer external-resource name is truncated'
        }

        $NameBytes = $Reader.ReadBytes([int]$NameByteLength)
        if ($NameBytes.Length -ne $NameByteLength) { throw 'The Advanced Installer external-resource name is truncated' }
        $Name = $Encoding.GetString($NameBytes).TrimEnd([char]0)
        if ([string]::IsNullOrWhiteSpace($Name) -or $Name.IndexOf([char]0) -ge 0) {
          throw 'The Advanced Installer external-resource name is malformed'
        }

        # External names are relative to setup.exe. Resolve them with the same traversal guard used
        # for extraction destinations before checking whether the complete media set is present.
        $SourcePath = Resolve-SafeExtractionPath -DestinationPath $InstallerDirectory -RelativePath $Name
        $SourceItem = Get-Item -LiteralPath $SourcePath -Force -ErrorAction SilentlyContinue
        $Selector = $PayloadRoute.ExternalRoleSelectors[[string]$Role]
        $Files.Add([pscustomobject][ordered]@{
            Index           = [int]($Footer.EmbeddedFileCount + $Index)
            Name            = $Name
            Size            = $null -eq $SourceItem ? 0L : [long]$SourceItem.Length
            Offset          = $null
            SelectorType    = $null -eq $Selector ? -1 : [int]$Selector[0]
            SelectorGroup   = $null -eq $Selector ? [int]$Role : [int]$Selector[1]
            EncodingFlag    = 0
            XorLength       = 0
            TransformRoute  = 'PlainExternal'
            CanExtract      = $null -ne $SourceItem
            IsExternal      = $true
            SourcePath      = $SourcePath
            ExternalRole    = [int]$Role
            MissingExternal = $null -eq $SourceItem
          })
      }
    } finally {
      $Reader.Dispose()
    }

    if ($Stream.Position -ne $Footer.ExternalTableEndOffset) {
      throw "The Advanced Installer '$RouteId' external-resource table did not consume its declared range"
    }

    [pscustomobject][ordered]@{
      RouteId = $RouteId
      Files   = [object[]]$Files.ToArray()
    }
  } finally {
    $null = $Stream.Seek($OriginalPosition, 'Begin')
  }
}

function Get-AdvancedInstallerConfigurationCharacterMode {
  <#
  .SYNOPSIS
    Identify an embedded bootstrapper INI encoding without interpreting its values.
  .PARAMETER Bytes
    Decoded or plain configuration payload bytes.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][byte[]]$Bytes)

  if ($Bytes.Length -ge 2 -and (($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) -or ($Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF))) {
    return 'Unicode'
  }
  if ($Bytes.Length -ge 4 -and (($Bytes[1] -eq 0 -and $Bytes[3] -eq 0) -or ($Bytes[0] -eq 0 -and $Bytes[2] -eq 0))) {
    return 'Unicode'
  }
  return 'Ansi'
}

function Get-AdvancedInstallerExplicitVersionInfo {
  <#
  .SYNOPSIS
    Read only explicitly named builder and project-schema values from bootstrapper configuration.
  .PARAMETER GeneralOptions
    Parsed GeneralOptions section. ProductVersion is deliberately excluded because it identifies the packaged application.
  #>
  [OutputType([pscustomobject])]
  param ([AllowNull()][psobject]$GeneralOptions)

  $BuilderVersion = $null
  $BuilderVersionSource = $null
  foreach ($Name in 'AdvancedInstallerVersion', 'BuilderVersion', 'AIVersion') {
    $Value = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name $Name)
    if ($Value -match '^\d+(?:\.\d+){1,3}$') {
      $BuilderVersion = $Value
      $BuilderVersionSource = "GeneralOptions.$Name"
      break
    }
  }

  $ProjectSchemaVersion = $null
  foreach ($Name in 'ProjectSchemaVersion', 'AipSchemaVersion') {
    $Value = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name $Name)
    if (-not [string]::IsNullOrWhiteSpace($Value)) {
      $ProjectSchemaVersion = $Value
      break
    }
  }

  [pscustomobject]@{
    BuilderVersion       = $BuilderVersion
    BuilderVersionSource = $BuilderVersionSource
    ProjectSchemaVersion = $ProjectSchemaVersion
  }
}

function Resolve-AdvancedInstallerFormatProfile {
  <#
  .SYNOPSIS
    Select one immutable format profile from validated structure and character-mode evidence.
  .PARAMETER StructureVersion
    Internal uint32 structure version stored at footer offset 0x08.
  .PARAMETER CharacterMode
    ANSI or Unicode configuration/catalog evidence.
  .PARAMETER CatalogRoute
    Fully consumed catalog layout route selected from physical record framing.
  .PARAMETER BuilderVersion
    Optional explicit builder version preserved in compiled configuration. Application versions are not accepted here.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][uint32]$StructureVersion,
    [Parameter(Mandatory)][ValidateSet('Ansi', 'Unicode', 'Unknown')][string]$CharacterMode,
    [Parameter(Mandatory)][string]$CatalogRoute,
    [AllowNull()][string]$BuilderVersion
  )

  $ParsedBuilderVersion = $null
  if (-not [string]::IsNullOrWhiteSpace($BuilderVersion)) {
    $VersionValue = [version]::new()
    if ([version]::TryParse($BuilderVersion, [ref]$VersionValue)) {
      $ParsedBuilderVersion = $VersionValue
    }
  }

  $SelectedFormatProfile = $Script:AdvancedInstallerCatalog.Profiles | Where-Object {
    if ($StructureVersion -notin @($_.StructureVersions) -or $_.CatalogRoute -ne $CatalogRoute -or ($CharacterMode -ne 'Unknown' -and $_.CharacterMode -ne $CharacterMode)) {
      return $false
    }
    if ($null -eq $ParsedBuilderVersion) { return $true }

    $MinimumVersion = [version]$_.MinimumBuilderVersion
    $MaximumVersion = [version]$_.MaximumBuilderVersion
    return $ParsedBuilderVersion -ge $MinimumVersion -and $ParsedBuilderVersion -le $MaximumVersion
  } | Select-Object -First 1
  if ($SelectedFormatProfile) { return [pscustomobject]$SelectedFormatProfile }

  $Fallback = [ordered]@{}
  foreach ($Key in $Script:AdvancedInstallerCatalog.CompatibilityProfile.Keys) {
    $Fallback[$Key] = $Script:AdvancedInstallerCatalog.CompatibilityProfile[$Key]
  }
  $Fallback.CharacterMode = $CharacterMode
  $Fallback.CatalogRoute = $CatalogRoute
  $Fallback.TransformRoute = $Script:AdvancedInstallerCatalog.CatalogRoutes[$CatalogRoute].TransformRoute
  $Fallback.ExternalResourceRoute = $CharacterMode -eq 'Ansi' ? 'external-v1-ansi' : 'external-v1-unicode'
  $Fallback.ConfigurationRoute = $CharacterMode -eq 'Ansi' ? 'ini-ansi-v1' : 'ini-unicode-v1'
  return [pscustomobject]$Fallback
}

function Get-AdvancedInstallerMediaInfo {
  <#
  .SYNOPSIS
    Classify physical payload placement without confusing it with the nested package type.
  .PARAMETER File
    Validated catalog entries.
  .PARAMETER GeneralOptions
    Parsed bootstrapper configuration.
  .PARAMETER PayloadRoute
    Catalog-selected payload route descriptor.
  .PARAMETER PlatformPayloadSelection
    Parsed MSI/MSIX operating-system selection evidence, when present.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][object[]]$File,
    [AllowNull()][psobject]$GeneralOptions,
    [Parameter(Mandatory)][System.Collections.IDictionary]$PayloadRoute,
    [AllowNull()][psobject]$PlatformPayloadSelection
  )

  $MainAppUrl = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name 'MainAppURL')
  $AllPlatforms = [string](Get-AdvancedInstallerSettingValue -Section $GeneralOptions -Name 'AllPlatforms') -match '^(?i:true|yes|1)$'
  $HasDirectMsi = [bool]($File | Where-Object { (Test-AdvancedInstallerPayloadSelector -Entry $_ -Selector ([object[]]$PayloadRoute.DirectMsiSelector)) -and $_.Name -like '*.msi' })
  $HasCompressedMain = [bool]($File | Where-Object { Test-AdvancedInstallerPayloadSelector -Entry $_ -Selector ([object[]]$PayloadRoute.ArchiveMsiSelector) })
  $HasMsix = $null -ne $PlatformPayloadSelection
  $ExternalResources = @($File | Where-Object { $_.PSObject.Properties['IsExternal'] -and $_.IsExternal })
  $MissingExternalResources = @($ExternalResources | Where-Object MissingExternal)
  $OpaqueEntries = @($File | Where-Object { -not $_.CanExtract -and -not ($_.PSObject.Properties['MissingExternal'] -and $_.MissingExternal) })
  $PrerequisitePayloads = @($File | Where-Object { $_.SelectorType -ge 100 } | ForEach-Object {
      [pscustomobject][ordered]@{
        Name          = $_.Name
        SelectorType  = [int]$_.SelectorType
        SelectorGroup = [int]$_.SelectorGroup
        Compression   = switch ([int]$_.SelectorGroup) {
          4 { 'None' }
          9 { 'Lzma' }
          default { 'Unknown' }
        }
        Size          = [long]$_.Size
        IsExternal    = [bool]($_.PSObject.Properties['IsExternal'] -and $_.IsExternal)
        CanExtract    = [bool]$_.CanExtract
      }
    })

  $MediaType = if (-not [string]::IsNullOrWhiteSpace($MainAppUrl)) {
    'WebInstaller'
  } elseif ($ExternalResources.Count -gt 0) {
    'ExternalResources'
  } elseif ($PlatformPayloadSelection -and $PlatformPayloadSelection.LegacyMsiSelection) {
    'MsiMsixPlatformSelection'
  } elseif ($HasCompressedMain) {
    'CompressedSingleExe'
  } elseif ($HasDirectMsi -or $HasMsix) {
    'SingleExe'
  } else {
    'BootstrapperOrExternalResources'
  }

  [pscustomobject][ordered]@{
    MediaType                   = $MediaType
    AllPlatforms                = $AllPlatforms
    HasDirectMsi                = $HasDirectMsi
    HasCompressedMainPackage    = $HasCompressedMain
    HasMsixPayload              = $HasMsix
    HasPlatformPayloadSelection = $null -ne $PlatformPayloadSelection
    PlatformPayloadSelection    = $PlatformPayloadSelection
    HasExternalResources        = $ExternalResources.Count -gt 0
    ExternalResources           = [object[]]$ExternalResources
    MissingExternalResources    = [object[]]$MissingExternalResources
    HasOpaquePayloadTransform   = $OpaqueEntries.Count -gt 0
    OpaquePayloads              = [object[]]$OpaqueEntries
    HasPrerequisitePayloads     = $PrerequisitePayloads.Count -gt 0
    PrerequisitePayloads        = [object[]]$PrerequisitePayloads
  }
}

function Get-AdvancedInstallerAnalysisContext {
  <#
  .SYNOPSIS
    Parse the outer bootstrapper once and retain all immutable format evidence.
  .PARAMETER Path
    Path to an Advanced Installer bootstrapper executable.
  .PARAMETER Stream
    Optional readable, seekable stream of the same complete installer. It is left open and its position is restored.
  .PARAMETER EmbeddedOnly
    Use only the supplied stream. Reject declared external media without resolving sibling paths.
  #>
  [OutputType([pscustomobject])]
  param ([string]$Path, [IO.Stream]$Stream, [switch]$EmbeddedOnly)

  $InstallerPath = if (!$EmbeddedOnly) { (Get-Item -LiteralPath $Path -Force).FullName }
  $OwnsStream = $null -eq $Stream
  if ($OwnsStream) { $Stream = [IO.File]::OpenRead($InstallerPath) }
  if (!$Stream.CanSeek -or !$Stream.CanRead) { throw 'Advanced Installer requires a readable, seekable stream.' }
  $StartPosition = $Stream.Position
  try {
    $FooterOffset = Find-AdvancedInstallerFooterOffset -Stream $Stream -PreserveReadError:$EmbeddedOnly
    $FooterRouteId = 'footer-v1'
    $FooterRoute = $Script:AdvancedInstallerCatalog.FooterRoutes[$FooterRouteId]
    $FooterHandler = $Script:AdvancedInstallerFooterHandlers[$FooterRouteId]
    if (-not $FooterRoute -or -not $FooterHandler) { throw "Unknown Advanced Installer footer route: $FooterRouteId" }
    $Footer = & $FooterHandler -Stream $Stream -FooterOffset $FooterOffset -Route $FooterRoute
    if ($EmbeddedOnly -and $Footer.ExternalFileCount) {
      throw [NotSupportedException]::new('Advanced Installer external media is not inspected from a borrowed source.')
    }

    # A catalog candidate is accepted only when all records consume the exact declared range.
    # This lets old ANSI and current Unicode media share the footer without version branching.
    $CatalogResult = $null
    $CatalogErrors = [Collections.Generic.List[string]]::new()
    foreach ($RouteId in 'catalog-v1-unicode', 'catalog-v0-unicode', 'catalog-v0-ansi') {
      try {
        $CatalogHandler = $Script:AdvancedInstallerCatalogHandlers[$RouteId]
        if (-not $CatalogHandler) { throw "Unknown Advanced Installer catalog route: $RouteId" }
        $CatalogResult = & $CatalogHandler -Stream $Stream -Footer $Footer -RouteId $RouteId
        break
      } catch {
        $Cause = $_.Exception.GetBaseException()
        if ($EmbeddedOnly -and $Cause -is [IO.IOException] -and $Cause -isnot [IO.EndOfStreamException] -and $Cause -isnot [IO.InvalidDataException]) { throw }
        $CatalogErrors.Add("${RouteId}: $($_.Exception.Message)")
      }
    }
    if (-not $CatalogResult) {
      throw [IO.InvalidDataException]::new("No Advanced Installer catalog route validated: $($CatalogErrors -join '; ')")
    }

    $ExternalRouteId = $CatalogResult.CharacterMode -eq 'Unicode' ? 'external-v1-unicode' : 'external-v1-ansi'
    $ExternalResult = [pscustomobject]@{ RouteId = $ExternalRouteId; Files = [object[]]@() }
    if ($Footer.ExternalFileCount -gt 0) {
      $ExternalHandler = $Script:AdvancedInstallerExternalResourceHandlers[$ExternalRouteId]
      if (-not $ExternalHandler) { throw "Unknown Advanced Installer external-resource route: $ExternalRouteId" }
      $ExternalResult = & $ExternalHandler -Stream $Stream -Footer $Footer -RouteId $ExternalRouteId -InstallerPath $InstallerPath
    }

    # External declarations participate in the same selector model as embedded entries, but retain
    # their sibling source paths so later reads and extraction never seek them inside setup.exe.
    $Files = [object[]]@($CatalogResult.Files) + [object[]]@($ExternalResult.Files)
    $ConfigurationEntry = $Files | Where-Object {
      $_.SelectorType -eq 0 -and $_.SelectorGroup -eq 3 -and [IO.Path]::GetExtension($_.Name) -ieq '.ini'
    } | Select-Object -First 1
    $Configuration = $null
    $ConfigurationCharacterMode = 'Unknown'
    $ConfigurationRouteId = 'ini-auto-v1'
    if ($ConfigurationEntry) {
      if ($ConfigurationEntry.MissingExternal) {
        # A bootstrapper can be analyzed without the rest of an external media set. Selection and
        # configuration evidence stay partial until the declared INI is supplied beside setup.exe.
      } elseif (-not $ConfigurationEntry.CanExtract) {
        throw [IO.InvalidDataException]::new('The Advanced Installer configuration uses an unsupported payload transform')
      } else {
        $ConfigurationBytes = Read-AdvancedInstallerEntryData -Stream $Stream -Entry $ConfigurationEntry -MaximumBytes $Script:ADVANCED_INSTALLER_MAXIMUM_CONFIGURATION_SIZE
        $ConfigurationCharacterMode = Get-AdvancedInstallerConfigurationCharacterMode -Bytes $ConfigurationBytes
        $ConfigurationRouteId = $ConfigurationCharacterMode -eq 'Unicode' ? 'ini-unicode-v1' : 'ini-ansi-v1'
        $ConfigurationHandler = $Script:AdvancedInstallerConfigurationHandlers[$ConfigurationRouteId]
        if (-not $ConfigurationHandler) { throw "Unknown Advanced Installer configuration route: $ConfigurationRouteId" }
        $Configuration = & $ConfigurationHandler -Bytes $ConfigurationBytes
      }
    }

    $GeneralOptionsProperty = $null -eq $Configuration ? $null : $Configuration.PSObject.Properties['GeneralOptions']
    $GeneralOptions = $null -eq $GeneralOptionsProperty ? $null : $GeneralOptionsProperty.Value
    $LocalizedProductCodeInfo = Get-AdvancedInstallerLocalizedProductCodeInfo -GeneralOptions $GeneralOptions
    $VersionInfo = Get-AdvancedInstallerExplicitVersionInfo -GeneralOptions $GeneralOptions
    $CharacterMode = $CatalogResult.CharacterMode
    $SelectedFormatProfile = Resolve-AdvancedInstallerFormatProfile -StructureVersion $Footer.StructureVersion -CharacterMode $CharacterMode -CatalogRoute $CatalogResult.RouteId -BuilderVersion $VersionInfo.BuilderVersion
    $PayloadRoute = $Script:AdvancedInstallerCatalog.PayloadRoutes[$SelectedFormatProfile.PayloadRoute]
    if (-not $PayloadRoute) { throw "Unknown Advanced Installer payload route: $($SelectedFormatProfile.PayloadRoute)" }
    $MsiPayloadSelection = Get-AdvancedInstallerMsiPayloadSelection -File $Files -GeneralOptions $GeneralOptions -PayloadRoute $PayloadRoute
    $PlatformPayloadSelection = Get-AdvancedInstallerPlatformPayloadSelection -File $Files -GeneralOptions $GeneralOptions -PayloadRoute $PayloadRoute -MsiPayloadSelection $MsiPayloadSelection
    $MediaInfo = Get-AdvancedInstallerMediaInfo -File $Files -GeneralOptions $GeneralOptions -PayloadRoute $PayloadRoute -PlatformPayloadSelection $PlatformPayloadSelection
    $Warnings = [Collections.Generic.List[object]]::new()
    if ($SelectedFormatProfile.IsFallback) {
      $Warnings.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Format.CompatibleFallback' -Source 'AdvancedInstaller' -Message "Advanced Installer structure version '$($Footer.StructureVersion)' used the strictly validated compatibility profile." -Kind Fallback -Areas Detection, Metadata, Extraction -Evidence ([ordered]@{ StructureVersion = $Footer.StructureVersion })))
    }
    if ($MediaInfo.HasOpaquePayloadTransform) {
      $Warnings.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Extraction.UnsupportedTransform' -Source 'AdvancedInstaller' -Message 'One or more Advanced Installer payloads use an unsupported transform; format metadata is available but full extraction is not.' -Kind Unsupported -Areas Extraction))
    }
    foreach ($MissingExternalResource in $MediaInfo.MissingExternalResources) {
      $Warnings.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Extraction.ExternalResourceMissing' -Source 'AdvancedInstaller' -Message "Advanced Installer external resource '$($MissingExternalResource.Name)' is not present beside the bootstrapper; format evidence is retained but extraction is incomplete." -Kind Incomplete -Areas Extraction -Evidence ([ordered]@{ Name = $MissingExternalResource.Name })))
    }
    if ($PlatformPayloadSelection -and $PlatformPayloadSelection.LegacyMsiSelection) {
      $Warnings.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Payload.PlatformConditionalTypes' -Source 'AdvancedInstaller' -Message 'Advanced Installer selects an MSIX/AppX package on supported Windows versions and an MSI on older systems; analyze both nested packages before updating installed-state metadata.' -Kind Ambiguous -Areas Metadata, Installability -AffectedFields InstallerType, NestedInstallerType, Architecture))
    }
    if (-not $LocalizedProductCodeInfo.IsConsistent) {
      foreach ($ParseWarning in $LocalizedProductCodeInfo.ParseWarnings) {
        $Warnings.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Localization.ProductCodeMapInvalid' -Source 'AdvancedInstaller' -Message $ParseWarning -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence ([ordered]@{ RawProductCode = $LocalizedProductCodeInfo.RawProductCode; DefaultProductCode = $LocalizedProductCodeInfo.DefaultProductCode })))
      }
    } elseif ($LocalizedProductCodeInfo.HasMultipleProductCodes) {
      $Warnings.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Localization.LocalizedProductCodesDetected' -Source 'AdvancedInstaller' -Message "Advanced Installer defines $($LocalizedProductCodeInfo.DistinctProductCodes.Count) distinct ProductCode values across languages in GeneralOptions; specify -Locale or lock the runtime language with /exelang <LCID> to resolve one exact ProductCode." -Kind Information -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence ([ordered]@{ DefaultProductCode = $LocalizedProductCodeInfo.DefaultProductCode; LocalizedProductCodes = $LocalizedProductCodeInfo.LocalizedProductCodes })))
    }

    [pscustomobject][ordered]@{
      Path                     = $InstallerPath
      Footer                   = $Footer
      Files                    = $Files
      CatalogRoute             = $CatalogResult.RouteId
      ExternalResourceRoute    = $ExternalResult.RouteId
      ConfigurationRoute       = $ConfigurationRouteId
      ConfigurationEntry       = $ConfigurationEntry
      Configuration            = $Configuration
      GeneralOptions           = $GeneralOptions
      LocalizedProductCodeInfo = $LocalizedProductCodeInfo
      CharacterMode            = $CharacterMode
      Profile                  = $SelectedFormatProfile
      VersionInfo              = $VersionInfo
      MediaInfo                = $MediaInfo
      MsiPayloadSelection      = $MsiPayloadSelection
      PlatformPayloadSelection = $PlatformPayloadSelection
      Diagnostics              = @(Merge-InstallerDiagnostics -Diagnostic @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings.ToArray()) -Source 'AdvancedInstaller' -Kind Incomplete -Areas Metadata))
      Evidence                 = [string[]]@(@(
          "Footer magic ADVINSTSFX at 0x$('{0:X}' -f ($Footer.Offset + 64))"
          "Structure version $($Footer.StructureVersion)"
          "Catalog route $($CatalogResult.RouteId) consumed $($Footer.EmbeddedFileCount) embedded record(s)"
          $(if ($Footer.ExternalFileCount) { "External route $($ExternalResult.RouteId) consumed $($Footer.ExternalFileCount) sibling record(s)" })
          $(if ($ConfigurationEntry) { "Configuration entry $($ConfigurationEntry.Name) uses $CharacterMode text" })
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    }
  } finally {
    if ($OwnsStream) { $Stream.Dispose() } else { $Stream.Position = $StartPosition }
  }
}

function ConvertTo-AdvancedInstallerFormatInfo {
  <#
  .SYNOPSIS
    Project an analysis context into the public format-information contract.
  .PARAMETER Context
    Parsed Advanced Installer analysis context.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][psobject]$Context)

  # A future structure may reuse the physical footer and catalog, but fallback is actionable only
  # when every payload transform remains understood. Known profiles can still expose metadata for
  # opaque optional entries while refusing those entries during extraction.
  $IsSupported = [bool]$Context.Profile.Supported
  if ($Context.Profile.IsFallback -and $Context.MediaInfo.HasOpaquePayloadTransform) {
    $IsSupported = $false
  }
  $Selection = $Context.MsiPayloadSelection

  [pscustomobject][ordered]@{
    IsAdvancedInstaller           = $true
    IsSupported                   = $IsSupported
    FormatGeneration              = $Context.Profile.FormatGeneration
    FormatProfileId               = $Context.Profile.Id
    StructureVersion              = $Context.Footer.StructureVersion
    BuilderVersion                = $Context.VersionInfo.BuilderVersion
    BuilderVersionSource          = $Context.VersionInfo.BuilderVersionSource
    BuilderVersionRange           = $Context.Profile.BuilderVersionRange
    ProjectSchemaVersion          = $Context.VersionInfo.ProjectSchemaVersion
    MediaType                     = $Context.MediaInfo.MediaType
    CharacterMode                 = $Context.CharacterMode
    ArchitectureSelection         = $null -eq $Selection ? $null : $Selection.ArchitectureSelectionMode
    ArchitectureSelectionEvidence = $null -eq $Selection ? $null : [pscustomobject][ordered]@{
      AllPlatforms = $Selection.AllPlatforms
      BaseMsiPath  = $Selection.BaseMsiPath
      X86MsiPath   = $Selection.X86MsiPath
      X64MsiPath   = $Selection.X64MsiPath
      Arm64MsiPath = $Selection.Arm64MsiPath
      MainAppUrl   = $Selection.MainAppUrl
    }
    PlatformPayloadSelection      = $Context.PlatformPayloadSelection
    FooterRoute                   = $Context.Profile.FooterRoute
    CatalogRoute                  = $Context.CatalogRoute
    ExternalResourceRoute         = $Context.ExternalResourceRoute
    ExternalResourceCount         = [int]$Context.Footer.ExternalFileCount
    ConfigurationRoute            = $Context.ConfigurationRoute
    PayloadRoute                  = $Context.Profile.PayloadRoute
    TransformRoute                = $Context.Profile.TransformRoute
    BootstrapperIdRoute           = $Context.Profile.BootstrapperIdRoute
    BootstrapperId                = $Context.Footer.BootstrapperId
    SupportedMediaModes           = [string[]]@($Context.Profile.SupportedMediaModes)
    Capabilities                  = [string[]]@($Context.Profile.Capabilities)
    ValidationStatus              = $Context.Profile.ValidationStatus
    ValidatedBuilderVersions      = [string[]]@($Context.Profile.ValidatedBuilderVersions)
    ValidationNotes               = $Context.Profile.ValidationNotes
    IsFallback                    = [bool]$Context.Profile.IsFallback
    Evidence                      = [string[]]$Context.Evidence
    Diagnostics                   = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Context.Diagnostics) -Source 'AdvancedInstaller' -Kind Incomplete -Areas Metadata)
  }
}

function Get-AdvancedInstallerFormatInfo {
  <#
  .SYNOPSIS
    Identify the Advanced Installer bootstrapper format generation and selected parser routes.
  .PARAMETER Path
    Path to the candidate installer executable.
  .PARAMETER AsProbe
    Return registry applicability and the outer inspection result from the same catalog parse.
  .OUTPUTS
    A structured result. IsAdvancedInstaller is false when no complete footer/catalog route validates.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path, [switch]$AsProbe)

  process {
    try {
      $Context = Get-AdvancedInstallerAnalysisContext -Path $Path
      $Format = ConvertTo-AdvancedInstallerFormatInfo -Context $Context
    } catch {
      if ($AsProbe -and $_.Exception.GetBaseException() -isnot [IO.InvalidDataException]) { throw }
      $Applicability = ($_.FullyQualifiedErrorId -split ',')[0] -eq 'AdvancedInstaller.FooterNotFound' ? 'mismatch' : 'indeterminate'
      $Format = [pscustomobject][ordered]@{
        IsAdvancedInstaller           = $false
        IsSupported                   = $false
        FormatGeneration              = $null
        FormatProfileId               = $null
        StructureVersion              = $null
        BuilderVersion                = $null
        BuilderVersionSource          = $null
        BuilderVersionRange           = $null
        ProjectSchemaVersion          = $null
        MediaType                     = $null
        CharacterMode                 = $null
        ArchitectureSelection         = $null
        ArchitectureSelectionEvidence = $null
        PlatformPayloadSelection      = $null
        FooterRoute                   = $null
        CatalogRoute                  = $null
        ExternalResourceRoute         = $null
        ExternalResourceCount         = 0
        ConfigurationRoute            = $null
        PayloadRoute                  = $null
        TransformRoute                = $null
        BootstrapperIdRoute           = $null
        BootstrapperId                = $null
        SupportedMediaModes           = [string[]]@()
        Capabilities                  = [string[]]@()
        IsFallback                    = $false
        Evidence                      = [string[]]@()
        Diagnostics                   = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]@($_.Exception.Message)) -Source 'AdvancedInstaller' -Kind Incomplete -Areas Metadata)
      }
    }
    if (-not $AsProbe) { return $Format }
    $Installer = $null
    if ($Format.IsAdvancedInstaller) {
      $Applicability = 'match'
      if ($Format.IsSupported) {
        $Installer = ConvertTo-AdvancedInstallerInfo -Context $Context -FormatInfo $Format
        # Outer inspection does not select a nested MSI implicitly.
        $Installer | Add-Member -NotePropertyName MsiInfo -NotePropertyValue $null
      }
    }
    $Format | Add-Member -NotePropertyName Installer -NotePropertyValue $Installer
    return [pscustomobject]@{
      Applicability = $Applicability
      Role          = 'outer'
      Context       = $Format
      Unsupported   = [bool]($Format.IsAdvancedInstaller -and -not $Format.IsSupported)
    }
  }
}

function Get-AdvancedInstallerInfo {
  <#
  .SYNOPSIS
    Get metadata from an Advanced Installer executable
  .PARAMETER Path
    The path to the installer
  .LINK
    https://raw.githubusercontent.com/HydraDragonAntivirus/HydraDragonAntivirus/refs/heads/development-version/hydradragon/decompilers/advancedInstallerExtractor.py
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path
  )

  process {
    $Context = Get-AdvancedInstallerAnalysisContext -Path $Path
    $FormatInfo = ConvertTo-AdvancedInstallerFormatInfo -Context $Context
    return ConvertTo-AdvancedInstallerInfo -Context $Context -FormatInfo $FormatInfo
  }
}

function Find-AdvancedInstallerMsiRange {
  <#
  .SYNOPSIS
    Locate a bootstrapper-selected MSI with a validated byte mapping.
  .PARAMETER BootstrapperPath
    Filesystem path to resolve external records. Omit to examine embedded-only media.
  .PARAMETER Stream
    Caller-owned, readable and seekable stream containing the entire bootstrapper.
  .PARAMETER Architecture
    Required when the bootstrapper selects different MSI paths by host architecture.
  .OUTPUTS
    Supported ranges have an absolute byte Offset and Length. PrefixXorBytes is zero for plain data.
    Unsupported results carry no partial offsets or MSI information.
  #>
  [CmdletBinding()]
  param(
    [string]$BootstrapperPath,
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [ValidateSet('x86', 'x64', 'arm64')][string]$Architecture
  )

  $Context = Get-AdvancedInstallerAnalysisContext -Path $BootstrapperPath -Stream $Stream -EmbeddedOnly:(!$BootstrapperPath)
  $Selection = $Context.MsiPayloadSelection
  $Result = [pscustomobject][ordered]@{
    Status = 'Unsupported'; Reason = $null; SourceKind = $Selection.SourceKind
    SelectedMsiPath = $null; Offset = $null; Length = $null; PrefixXorBytes = $null
  }
  if (!$Selection) { $Result.Reason = 'NoSelectedMsi'; return $Result }
  if ($Selection.SourceKind -in 'EmbeddedArchive', 'ExternalArchive') { $Result.Reason = 'CompressedOrEncrypted'; return $Result }
  if ($Selection.SourceKind -ne 'EmbeddedMsi') { $Result.Reason = 'NotEmbedded'; return $Result }
  if (!$Architecture -and $Selection.AllPlatforms) { $Result.Reason = 'ArchitectureRequired'; return $Result }
  $SelectedName = if ($Architecture) { $Selection."${Architecture}MsiPath" } else { $Selection.BaseMsiPath }
  if (!$SelectedName) { $Result.Reason = 'NoSelectedMsi'; return $Result }
  $Result.SelectedMsiPath = $SelectedName

  $SelectedEntries = @($Context.Files | Where-Object { $_.Name.Replace('/', '\') -ieq $SelectedName.Replace('/', '\') })
  if ($SelectedEntries.Count -ne 1) { $Result.Reason = $SelectedEntries.Count ? 'AmbiguousSelectedMsi' : 'MissingSelectedMsi'; return $Result }
  $Entry = $SelectedEntries[0]
  $PayloadRoute = $Script:AdvancedInstallerCatalog.PayloadRoutes[$Context.Profile.PayloadRoute]
  if ($Entry.IsExternal -or !(Test-AdvancedInstallerPayloadSelector -Entry $Entry -Selector $PayloadRoute.DirectMsiSelector)) {
    $Result.Reason = 'NotEmbedded'; return $Result
  }
  if ($Entry.EncodingFlag -notin 0, 2) { $Result.Reason = 'UnsupportedTransform'; return $Result }
  if ($Entry.Size -lt 512 -or $Entry.Offset -lt $Context.Footer.PayloadOffset -or
    $Entry.Offset -gt $Context.Footer.CatalogOffset -or $Entry.Size -gt ($Context.Footer.CatalogOffset - $Entry.Offset) -or
    $Entry.Offset -gt $Stream.Length -or $Entry.Size -gt ($Stream.Length - $Entry.Offset)) {
    throw [IO.InvalidDataException]::new('The selected Advanced Installer MSI exceeds its declared payload bounds.')
  }
  $PrefixXorBytes = $Entry.EncodingFlag -eq 2 ? [int][Math]::Min($Entry.Size, $ADVANCED_INSTALLER_XOR_HEADER_SIZE) : 0
  $Signature = Read-BinaryBytes -Stream $Stream -Offset $Entry.Offset -Count 8
  if ($PrefixXorBytes) { for ($i = 0; $i -lt $Signature.Length; $i++) { $Signature[$i] = $Signature[$i] -bxor 0xff } }
  if (!(Test-BinarySequence -Left $Signature -Right ([Convert]::FromHexString('D0CF11E0A1B11AE1')))) {
    $Result.Reason = 'NotCompoundFile'; return $Result
  }
  if ($PrefixXorBytes) {
    $null = Import-InstallerManagedSource -Path (Join-Path $PSScriptRoot '../../Source/Managed/AdvancedInstallerMsi/PrefixXorStream.cs') `
      -TypeName 'Dumplings.AdvancedInstaller.PrefixXorStream'
  }
  $Result.Status = 'Supported'
  $Result.Offset = [long]$Entry.Offset
  $Result.Length = [long]$Entry.Size
  $Result.PrefixXorBytes = $PrefixXorBytes
  $Result
}

function Get-AdvancedInstallerMsiRange {
  <#
  .SYNOPSIS
    Locate the authored direct MSI in an Advanced Installer bootstrapper.
  .PARAMETER BootstrapperPath
    Optional local path for legacy sibling resolution. The local form returns
    the existing range result and does not use the embedded-only read budget.
  .PARAMETER Stream
    Borrowed readable, seekable bootstrapper at offset zero. Its position is
    restored and it remains open. Without BootstrapperPath no filesystem lookup
    is performed and declared external media is unsupported.
  .PARAMETER Architecture
    Required when the bootstrapper selects different MSI paths by host architecture.
  .PARAMETER MaximumReadBytes
    Cumulative logical bytes for discovery and the synchronous callback in the
    embedded-only form. Apply independent budgets to any HTTP source and MSI reader.
  .PARAMETER MaximumMsiReadBytes
    Optional tighter logical budget on the MSI view alone. When supplied, also
    pass MaximumReadBytes to the callback, as for other selected-MSI readers.
  .PARAMETER ReadMsi
    Optional synchronous scriptblock receiving Stream, Offset (zero), and Length.
    The stream is a bounded MSI view with any supported prefix XOR applied. It is
    disposed after the callback. Return one detached Complete/Incomplete MSI
    evidence result with Boolean EvidenceOnly true and WholeFileVerified and
    TransformsApplied false. Complete requires Metadata; Incomplete omits it.
  .OUTPUTS
    The physical range when supported, and, in embedded-only mode, Info and read
    counters. Unsupported or failed discovery publishes no range or MSI data.
    Mapping support does not imply that the injected MSI reader completed.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Embedded')]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Local')][Alias('Path')][ValidateNotNullOrEmpty()][string]$BootstrapperPath,
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [ValidateSet('x86', 'x64', 'arm64')][string]$Architecture,
    [Parameter(ParameterSetName = 'Embedded')][ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = $ADVANCED_INSTALLER_DEFAULT_MAX_READ_BYTES,
    [Parameter(ParameterSetName = 'Embedded')][scriptblock]$ReadMsi,
    [Parameter(ParameterSetName = 'Embedded')][ValidateRange(1, 33554432)][int]$MaximumMsiReadBytes
  )
  $Arguments = @{}
  if ($Architecture) { $Arguments.Architecture = $Architecture }
  if ($PSCmdlet.ParameterSetName -eq 'Local') {
    return Find-AdvancedInstallerMsiRange -BootstrapperPath $BootstrapperPath -Stream $Stream @Arguments
  }

  if (!$Stream.CanSeek -or !$Stream.CanRead) { throw [ArgumentException]::new('Advanced Installer requires a readable, seekable source.', 'Stream') }
  $Saved = $Stream.Position
  $Outer = $Member = $Decoded = $Result = $Info = $null
  $Status = 'Incomplete'
  $Reason = $Diagnostic = $null
  try {
    $Outer = New-BoundedReadStream -Stream $Stream -Offset 0 -Length $Stream.Length -LeaveOpen -MaximumReadBytes $MaximumReadBytes
    $Result = Find-AdvancedInstallerMsiRange -Stream $Outer @Arguments
    if ($Result.Status -ceq 'Supported' -and $ReadMsi) {
      $ReadOptions = @{}
      if ($PSBoundParameters.ContainsKey('MaximumMsiReadBytes')) { $ReadOptions.MaximumReadBytes = $MaximumMsiReadBytes }
      $Member = New-BoundedReadStream -Stream $Outer -Offset $Result.Offset -Length $Result.Length -LeaveOpen @ReadOptions
      $Decoded = $Result.PrefixXorBytes ? [Dumplings.AdvancedInstaller.PrefixXorStream]::new($Member, $Result.PrefixXorBytes) : $Member
      $Read = @(& $ReadMsi -Stream $Decoded -Offset 0L -Length $Result.Length @ReadOptions)
      if ($Read.Count -ne 1 -or $null -eq $Read[0]) {
        throw [IO.InvalidDataException]::new('The MSI callback did not return atomic partial evidence.')
      }
      $Envelope = $Read[0] -is [Collections.IDictionary] ? [pscustomobject]$Read[0] : $Read[0]
      $Fields = $Envelope.PSObject.Properties
      $ReadStatus = ($Fields['Status'])?.Value
      $Metadata = ($Fields['Metadata'])?.Value
      $EvidenceOnly = ($Fields['EvidenceOnly'])?.Value
      $WholeFileVerified = ($Fields['WholeFileVerified'])?.Value
      $TransformsApplied = ($Fields['TransformsApplied'])?.Value
      if ($ReadStatus -cnotin 'Complete', 'Incomplete' -or
        $EvidenceOnly -isnot [bool] -or !$EvidenceOnly -or
        $WholeFileVerified -isnot [bool] -or $WholeFileVerified -or
        $TransformsApplied -isnot [bool] -or $TransformsApplied -or
        ($ReadStatus -ceq 'Complete' -and $null -eq $Metadata) -or
        ($ReadStatus -ceq 'Incomplete' -and $null -ne $Metadata)) {
        throw [IO.InvalidDataException]::new('The MSI callback did not return atomic partial evidence.')
      }
      $Info = $Read[0]
    }
    $Status = $Result.Status
    $Reason = $Result.Reason
  } catch [Management.Automation.PipelineStoppedException], [OperationCanceledException] { throw }
  catch {
    $Result = $null
    $Info = $null
    $Cause = $_.Exception.GetBaseException()
    $Reason = if ($Cause.GetType().FullName -ceq 'Dumplings.InstallerInfrastructure.ReadBudgetExceededException') { 'LimitExceeded' }
    elseif ($Cause -is [NotSupportedException]) { $Status = 'Unsupported'; 'UnsupportedMedia' }
    elseif ($Cause -is [IO.InvalidDataException] -or $Cause -is [IO.EndOfStreamException]) { 'Malformed' }
    else { 'ReadError' }
    $Diagnostic = $Cause.Message
  } finally {
    if ($Decoded -and ![object]::ReferenceEquals($Decoded, $Member)) { $Decoded.Dispose() }
    ${Member}?.Dispose()
    ${Outer}?.Dispose()
    $Stream.Position = $Saved
  }
  [pscustomobject][ordered]@{
    Status = $Status; Reason = $Reason; Diagnostic = $Diagnostic
    SourceKind = $Result.SourceKind; SelectedMsiPath = $Result.SelectedMsiPath
    Offset = $Result.Offset; Length = $Result.Length; PrefixXorBytes = $Result.PrefixXorBytes
    Info = $Info; BytesRead = $Outer ? $Outer.BytesRead : 0L; MsiBytesRead = $Member ? $Member.BytesRead : 0L
    EvidenceOnly = $true; WholeFileVerified = $false
  }
}

function Get-AdvancedInstallerPartialMsiInfo {
  <#
  .SYNOPSIS
    Report the authored embedded MSI as one atomic family evidence group.
  .PARAMETER Stream
    Borrowed seekable bootstrapper at offset zero. Never resolves sibling media.
  .PARAMETER Architecture
    Explicit architecture for launchers with multiple authored MSI paths.
  .PARAMETER ReadMsi
    Synchronous aggregate MSI reader accepting Stream, Offset, Length and MaximumReadBytes.
  .PARAMETER MaximumReadBytes
    Cumulative outer source read limit, including reads through the MSI view.
  .PARAMETER MaximumMsiReadBytes
    Logical byte limit for the selected MSI view within the outer source budget.
  #>
  [CmdletBinding(PositionalBinding = $false)]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [ValidateSet('x86', 'x64', 'arm64')][string]$Architecture,
    [Parameter(Mandatory)][scriptblock]$ReadMsi,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = $ADVANCED_INSTALLER_DEFAULT_MAX_READ_BYTES,
    [ValidateRange(1, 33554432)][int]$MaximumMsiReadBytes = $ADVANCED_INSTALLER_DEFAULT_MAX_MSI_READ_BYTES
  )
  $Arguments = @{}
  if ($Architecture) { $Arguments.Architecture = $Architecture }
  $Range = Get-AdvancedInstallerMsiRange -Stream $Stream -ReadMsi $ReadMsi -MaximumReadBytes $MaximumReadBytes -MaximumMsiReadBytes $MaximumMsiReadBytes @Arguments
  $Supported = $Range.Status -ceq 'Supported'
  $Complete = $Supported -and $Range.Info.Status -ceq 'Complete'
  [pscustomobject][ordered]@{
    Status            = $Complete ? 'Complete' : 'Incomplete'
    Reason            = $Supported ? $Range.Info.Reason : ($Range.Status -ceq 'Unsupported' ? 'Unsupported' : $Range.Reason)
    Diagnostic        = $Supported ? $Range.Info.Diagnostic : ($Range.Diagnostic ?? $Range.Reason)
    EvidenceScope = 'SelectedMsiBaseDatabase'; EvidenceOnly = $true; WholeFileVerified = $false
    SourceRange       = [pscustomobject]@{ Offset = 0L; Length = $Stream.Length }
    Selection         = $(if ($Supported) {
        [pscustomobject][ordered]@{
          FilePath = $Range.SelectedMsiPath; SourceKind = $Range.SourceKind
          Offset = $Range.Offset; Length = $Range.Length; PrefixXorBytes = $Range.PrefixXorBytes
          Acquisition = 'DirectMsiRange'
        }
      })
    RequestedFields   = [string[]]@('Msi')
    ObtainedFields    = [string[]]($Complete ? @('Msi') : @())
    UnavailableFields = [string[]]($Complete ? @() : @('Msi'))
    BytesRead = $Range.BytesRead; MsiBytesRead = $Range.MsiBytesRead
    Metadata          = $(if ($Complete) { [pscustomobject]@{ Msi = $Range.Info } })
  }
}

function ConvertTo-AdvancedInstallerInfo {
  param([Parameter(Mandatory, ValueFromPipeline)]$Context, [Parameter(Mandatory)]$FormatInfo)

  process {
    # The outer SFX catalog selects payloads but does not itself prove the
    # nested package's identity or visible ARP registration.
    return [pscustomobject][ordered]@{
      Path                          = $Context.Path
      InstallerType                 = 'exe'
      ProductCode                   = $null
      UpgradeCode                   = $null
      DisplayName                   = $null
      DisplayVersion                = $null
      Publisher                     = $null
      Scope                         = $null
      DefaultInstallLocation        = $null
      WritesAppsAndFeaturesEntry    = $null
      AppsAndFeaturesProductCode    = $null
      AppsAndFeaturesInstallerType  = $null
      Diagnostics                   = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Context.Diagnostics) -Source 'AdvancedInstaller' -Kind Incomplete -Areas Metadata)
      UnresolvedFields              = [string[]]@()
      ArpProfile                    = New-InstallerArpProfile -State 'Unknown' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'AdvancedInstaller'
      Family                        = 'Advanced Installer'
      FooterOffset                  = [long]$Context.Footer.Offset
      InfoOffset                    = [long]$Context.Footer.CatalogOffset
      CatalogEndOffset              = [long]$Context.Footer.CatalogEndOffset
      FileOffset                    = [long]$Context.Footer.PayloadOffset
      FileCount                     = [int]$Context.Footer.FileCount
      ExternalResourceCount         = [int]$Context.Footer.ExternalFileCount
      Files                         = [object[]]$Context.Files
      ExternalResources             = [object[]]$Context.MediaInfo.ExternalResources
      HasPrerequisitePayloads       = [bool]$Context.MediaInfo.HasPrerequisitePayloads
      PrerequisitePayloads          = [object[]]$Context.MediaInfo.PrerequisitePayloads
      ConfigurationEntry            = $null -eq $Context.ConfigurationEntry ? $null : $Context.ConfigurationEntry.Name
      Configuration                 = $Context.Configuration
      GeneralOptions                = $Context.GeneralOptions
      LocalizedProductCodes         = $Context.LocalizedProductCodeInfo.LocalizedProductCodes
      LocalizedProductCodeEntries   = $Context.LocalizedProductCodeInfo.Entries
      DefaultProductCode            = $Context.LocalizedProductCodeInfo.DefaultProductCode
      HasLocalizedProductCodes      = $Context.LocalizedProductCodeInfo.HasLocalizedProductCodes
      HasMultipleProductCodes       = $Context.LocalizedProductCodeInfo.HasMultipleProductCodes
      LocalizedProductCodeInfo      = $Context.LocalizedProductCodeInfo
      MsiPayloadSelection           = $Context.MsiPayloadSelection
      PlatformPayloadSelection      = $Context.PlatformPayloadSelection
      IsSupported                   = $FormatInfo.IsSupported
      FormatGeneration              = $FormatInfo.FormatGeneration
      FormatProfileId               = $FormatInfo.FormatProfileId
      StructureVersion              = $FormatInfo.StructureVersion
      BuilderVersion                = $FormatInfo.BuilderVersion
      BuilderVersionSource          = $FormatInfo.BuilderVersionSource
      BuilderVersionRange           = $FormatInfo.BuilderVersionRange
      ProjectSchemaVersion          = $FormatInfo.ProjectSchemaVersion
      MediaType                     = $FormatInfo.MediaType
      CharacterMode                 = $FormatInfo.CharacterMode
      ArchitectureSelection         = $FormatInfo.ArchitectureSelection
      ArchitectureSelectionEvidence = $FormatInfo.ArchitectureSelectionEvidence
      PlatformSelectionMethod       = $null -eq $Context.PlatformPayloadSelection ? $null : $Context.PlatformPayloadSelection.SelectionMethod
      FooterRoute                   = $FormatInfo.FooterRoute
      CatalogRoute                  = $FormatInfo.CatalogRoute
      ExternalResourceRoute         = $FormatInfo.ExternalResourceRoute
      ConfigurationRoute            = $FormatInfo.ConfigurationRoute
      PayloadRoute                  = $FormatInfo.PayloadRoute
      TransformRoute                = $FormatInfo.TransformRoute
      BootstrapperIdRoute           = $FormatInfo.BootstrapperIdRoute
      BootstrapperId                = $FormatInfo.BootstrapperId
      SupportedMediaModes           = [string[]]$FormatInfo.SupportedMediaModes
      Capabilities                  = [string[]]$FormatInfo.Capabilities
      ValidationStatus              = $FormatInfo.ValidationStatus
      ValidatedBuilderVersions      = [string[]]$FormatInfo.ValidatedBuilderVersions
      ValidationNotes               = $FormatInfo.ValidationNotes
      IsFallback                    = $FormatInfo.IsFallback
      FormatEvidence                = [string[]]$FormatInfo.Evidence
      MediaInfo                     = $Context.MediaInfo
      ParserVersionInfo             = [pscustomobject][ordered]@{
        CatalogVersion           = $Script:AdvancedInstallerCatalog.CatalogVersion
        FormatGeneration         = $FormatInfo.FormatGeneration
        FormatProfileId          = $FormatInfo.FormatProfileId
        StructureVersion         = $FormatInfo.StructureVersion
        BuilderVersion           = $FormatInfo.BuilderVersion
        BuilderVersionSource     = $FormatInfo.BuilderVersionSource
        BuilderVersionRange      = $FormatInfo.BuilderVersionRange
        ProjectSchemaVersion     = $FormatInfo.ProjectSchemaVersion
        MediaType                = $FormatInfo.MediaType
        CharacterMode            = $FormatInfo.CharacterMode
        FooterRoute              = $FormatInfo.FooterRoute
        CatalogRoute             = $FormatInfo.CatalogRoute
        ExternalResourceRoute    = $FormatInfo.ExternalResourceRoute
        ConfigurationRoute       = $FormatInfo.ConfigurationRoute
        PayloadRoute             = $FormatInfo.PayloadRoute
        TransformRoute           = $FormatInfo.TransformRoute
        BootstrapperIdRoute      = $FormatInfo.BootstrapperIdRoute
        BootstrapperId           = $FormatInfo.BootstrapperId
        ValidationStatus         = $FormatInfo.ValidationStatus
        ValidatedBuilderVersions = [string[]]$FormatInfo.ValidatedBuilderVersions
        ValidationNotes          = $FormatInfo.ValidationNotes
        PlatformSelectionMethod  = $null -eq $Context.PlatformPayloadSelection ? $null : $Context.PlatformPayloadSelection.SelectionMethod
        IsFallback               = $FormatInfo.IsFallback
      }
    }
  }
}

function Expand-AdvancedInstaller {
  <#
  .SYNOPSIS
    Extract the embedded payloads from an Advanced Installer executable
  .PARAMETER Path
    The path to the installer
  .PARAMETER Installer
    The parsed Advanced Installer metadata object
  .PARAMETER DestinationPath
    The destination directory for the extracted payloads
  .PARAMETER Name
    Optional wildcard selecting catalog payload paths or file names. All payloads are extracted when omitted.
  .PARAMETER CollisionAction
    Behavior when a destination path already exists or catalog names collide.
  .PARAMETER MaximumExpandedBytes
    Maximum aggregate bytes allowed across outer payload writes and nested MSI archive expansion.
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Installer', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The parsed Advanced Installer metadata object')]
    [psobject]$Installer,

    [Parameter(HelpMessage = 'The destination directory for the extracted payloads')]
    [string]$DestinationPath,

    [string]$Name = '*',

    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')]
    [string]$CollisionAction = 'Prompt',

    [ValidateRange(1, [long]::MaxValue)]
    [long]$MaximumExpandedBytes = [long](Get-InstallerToolkitLimits).ArchiveMaximumExpandedBytes,

    [switch]$MsiOnly
  )

  process {
    $Installer = switch ($PSCmdlet.ParameterSetName) {
      'Path' { Get-AdvancedInstallerInfo -Path (Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf) }
      'Installer' { $Installer }
      default { throw 'Invalid parameter set.' }
    }

    if ([string]::IsNullOrWhiteSpace($DestinationPath)) {
      $DestinationPath = Split-Path -Path $Installer.Path -Parent
    }
    $DestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
    $null = New-Item -Path $DestinationPath -ItemType Directory -Force
    $ReservedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    [long]$TotalWritten = 0
    $PayloadRoute = $Script:AdvancedInstallerCatalog.PayloadRoutes['selector-v1']

    # Export catalog entries by their declared names. Only archives that actually contain MSI
    # databases are expanded; large application-file archives remain opaque. Outer writes and
    # nested MSI archive expansion share the same MaximumExpandedBytes budget.
    foreach ($Entry in $Installer.Files) {
      if (-not (Test-ExtractionPattern -Path $Entry.Name -Pattern $Name)) { continue }
      $IsArchiveMsiSelector = $null -ne $Entry.PSObject.Properties['SelectorType'] -and
      $null -ne $Entry.PSObject.Properties['SelectorGroup'] -and
      $null -ne $Entry.SelectorType -and
      $null -ne $Entry.SelectorGroup -and
      (Test-AdvancedInstallerPayloadSelector -Entry $Entry -Selector ([object[]]$PayloadRoute.ArchiveMsiSelector))
      $EntryExt = [IO.Path]::GetExtension($Entry.Name)
      if ($MsiOnly) {
        if (Test-AdvancedInstallerIsApplicationFilesArchive -Entry $Entry) { continue }
        if (-not $IsArchiveMsiSelector -and $EntryExt -ine '.msi' -and $EntryExt -ine '.7z') { continue }
      }
      $CanExtractProperty = $Entry.PSObject.Properties['CanExtract']
      if ($CanExtractProperty -and -not [bool]$CanExtractProperty.Value) {
        if ($Entry.PSObject.Properties['MissingExternal'] -and $Entry.MissingExternal) {
          throw "The Advanced Installer external resource is missing: $($Entry.Name)"
        }
        throw "The Advanced Installer payload '$($Entry.Name)' uses unsupported transform flag '$($Entry.EncodingFlag)'"
      }
      $DeclaredTargetPath = Resolve-SafeExtractionPath -DestinationPath $DestinationPath -RelativePath $Entry.Name
      $IsExternalEntry = $Entry.PSObject.Properties['IsExternal'] -and [bool]$Entry.IsExternal
      $ExternalSourceIsTarget = $IsExternalEntry -and $Entry.SourcePath -eq $DeclaredTargetPath
      $Target = if ($ExternalSourceIsTarget) {
        [pscustomobject]@{ Path = $DeclaredTargetPath; ShouldWrite = $true }
      } else {
        Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $Entry.Name `
          -CollisionAction $CollisionAction -ReservedPath $ReservedPaths
      }
      if (-not $Target.ShouldWrite) { continue }
      $CompressedMainWithPackageName = $Entry.SelectorType -eq 3 -and $Entry.SelectorGroup -eq 7 -and [IO.Path]::GetExtension($Target.Path) -ine '.7z'
      $IsNestedArchiveEntry = $IsArchiveMsiSelector -or ($EntryExt -ieq '.7z' -and -not (Test-AdvancedInstallerIsApplicationFilesArchive -Entry $Entry))

      # Under -MsiOnly, inspect external archives in place or stream oversized embedded 7z entries
      # directly from the bootstrapper so >2 GiB archives do not copy non-MSI blobs to disk.
      if ($MsiOnly -and $IsNestedArchiveEntry) {
        $RemainingBudget = $MaximumExpandedBytes - $TotalWritten
        if ($IsExternalEntry -and -not [string]::IsNullOrWhiteSpace([string]$Entry.SourcePath) -and (Test-Path -LiteralPath $Entry.SourcePath -PathType Leaf)) {
          $ArchiveInfo = Get-AdvancedInstallerArchiveInfo -Path $Entry.SourcePath
          if ($ArchiveInfo.IsEncrypted) {
            throw "The Advanced Installer payload '$($Entry.Name)' is AES-256 encrypted and cannot be expanded without its authoring password"
          }
          if ($null -eq $ArchiveInfo.HasMsi) {
            throw "Failed to inspect the Advanced Installer nested archive '$($Entry.Name)'."
          }
          if ($ArchiveInfo.HasMsi) {
            if ($RemainingBudget -le 0) {
              throw [System.IO.InvalidDataException]::new("Advanced Installer extraction exceeds the maximum expanded byte limit ($MaximumExpandedBytes).")
            }
            [long]$NestedWritten = 0
            Expand-AdvancedInstallerArchive -Path $Entry.SourcePath -DestinationPath ([IO.Path]::GetDirectoryName($Target.Path)) `
              -Name '*.msi' -CollisionAction $CollisionAction -MaximumExpandedBytes $RemainingBudget -WrittenBytes ([ref]$NestedWritten) | Out-Null
            $TotalWritten += $NestedWritten
          }
          continue
        }
        if (-not $IsExternalEntry -and [long]$Entry.Size -ge $RemainingBudget -and $Entry.EncodingFlag -in 0, 2 -and $null -ne $Entry.Offset -and [long]$Entry.Offset -ge 0) {
          $RawStream = [IO.File]::Open($Installer.Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
          $SubStream = $null
          $DecodedStream = $null
          try {
            $SubStream = New-BoundedReadStream -Stream $RawStream -Offset ([long]$Entry.Offset) -Length ([long]$Entry.Size) -LeaveOpen
            $ArchiveStream = if ($Entry.EncodingFlag -eq 2) {
              $null = Import-InstallerManagedSource -Path (Join-Path $PSScriptRoot '../../Source/Managed/AdvancedInstallerMsi/PrefixXorStream.cs') `
                -TypeName 'Dumplings.AdvancedInstaller.PrefixXorStream'
              $DecodedStream = [Dumplings.AdvancedInstaller.PrefixXorStream]::new($SubStream, [int][Math]::Min([long]$Entry.Size, $ADVANCED_INSTALLER_XOR_HEADER_SIZE))
              $DecodedStream
            } else {
              $SubStream
            }
            $ArchiveInfo = Get-AdvancedInstallerArchiveInfo -Stream $ArchiveStream
            if ($ArchiveInfo.IsEncrypted) {
              throw "The Advanced Installer payload '$($Entry.Name)' is AES-256 encrypted and cannot be expanded without its authoring password"
            }
            if ($null -eq $ArchiveInfo.HasMsi) {
              throw "Failed to inspect the Advanced Installer nested archive '$($Entry.Name)'."
            }
            if ($ArchiveInfo.HasMsi) {
              if ($RemainingBudget -le 0) {
                throw [System.IO.InvalidDataException]::new("Advanced Installer extraction exceeds the maximum expanded byte limit ($MaximumExpandedBytes).")
              }
              $ArchiveStream.Position = 0
              [long]$NestedWritten = 0
              Expand-AdvancedInstallerArchive -Stream $ArchiveStream -DestinationPath ([IO.Path]::GetDirectoryName($Target.Path)) `
                -Name '*.msi' -CollisionAction $CollisionAction -MaximumExpandedBytes $RemainingBudget -WrittenBytes ([ref]$NestedWritten) | Out-Null
              $TotalWritten += $NestedWritten
            }
            continue
          } finally {
            if ($DecodedStream) { $DecodedStream.Dispose() }
            if ($SubStream) { $SubStream.Dispose() }
            $RawStream.Dispose()
          }
        }
      }

      $EntryWritePath = ($CompressedMainWithPackageName -or ($MsiOnly -and $IsNestedArchiveEntry)) ? "$($Target.Path).$([guid]::NewGuid().ToString('N')).7z" : $Target.Path
      $CleanupTempArchive = $CompressedMainWithPackageName -or ($MsiOnly -and $IsNestedArchiveEntry)
      $WritesToDisk = -not ($ExternalSourceIsTarget -and -not $CleanupTempArchive)
      if ($WritesToDisk -and [long]$Entry.Size -gt ($MaximumExpandedBytes - $TotalWritten)) {
        throw [System.IO.InvalidDataException]::new("Advanced Installer extraction exceeds the maximum expanded byte limit ($MaximumExpandedBytes).")
      }

      # Advanced Installer commonly nests the actual MSI payload inside a dedicated 7z archive.
      # Skip non-MSI archives such as FILES.7z to keep validation and task runs bounded.
      try {
        $EntryFile = Write-AdvancedInstallerEntry -Path $Installer.Path -Entry $Entry -DestinationPath $EntryWritePath
        $EntryTempReserve = ($WritesToDisk -and $MsiOnly -and $IsNestedArchiveEntry) ? [long]$Entry.Size : 0L
        if ($WritesToDisk -and $EntryTempReserve -eq 0L) { $TotalWritten += [long]$Entry.Size }
        if (Test-AdvancedInstallerNestedArchiveCandidate -Entry $Entry -Path $EntryFile.FullName) {
          $ArchiveInfo = Get-AdvancedInstallerArchiveInfo -Path $EntryFile.FullName
          if ($ArchiveInfo.IsEncrypted) {
            throw "The Advanced Installer payload '$($Entry.Name)' is AES-256 encrypted and cannot be expanded without its authoring password"
          }
          if ($MsiOnly -and $null -eq $ArchiveInfo.HasMsi) {
            throw "Failed to inspect the Advanced Installer nested archive '$($Entry.Name)'."
          }
          if ($ArchiveInfo.HasMsi) {
            $RemainingBudget = $MaximumExpandedBytes - $TotalWritten - $EntryTempReserve
            if ($RemainingBudget -le 0) {
              throw [System.IO.InvalidDataException]::new("Advanced Installer extraction exceeds the maximum expanded byte limit ($MaximumExpandedBytes).")
            }
            [long]$NestedWritten = 0
            $ExpandName = $MsiOnly ? '*.msi' : '*'
            Expand-AdvancedInstallerArchive -Path $EntryFile.FullName -DestinationPath ([IO.Path]::GetDirectoryName($Target.Path)) `
              -Name $ExpandName -CollisionAction $CollisionAction -MaximumExpandedBytes $RemainingBudget -WrittenBytes ([ref]$NestedWritten) | Out-Null
            $TotalWritten += $NestedWritten
          } elseif ($CompressedMainWithPackageName) {
            Move-Item -LiteralPath $EntryFile.FullName -Destination $Target.Path -Force
            if ($EntryTempReserve -gt 0L) { $TotalWritten += $EntryTempReserve }
          }
        }
      } finally {
        if ($CleanupTempArchive -and (Test-Path -LiteralPath $EntryWritePath -PathType Leaf)) {
          Remove-Item -LiteralPath $EntryWritePath -Force -ErrorAction SilentlyContinue
        }
      }
    }

    return (Get-Item -Path $DestinationPath -Force).FullName
  }
}

function Resolve-AdvancedInstallerMsiFile {
  <#
  .SYNOPSIS
    Resolve the MSI path that the Advanced Installer bootstrapper would launch
  .PARAMETER Installer
    The parsed Advanced Installer metadata object
  .PARAMETER Item
    The extracted MSI candidates
  .PARAMETER ExtractionPath
    The extraction root used to calculate payload-relative paths
  .PARAMETER Pattern
    The optional MSI file name or wildcard constraint
  .PARAMETER Architecture
    The target host architecture whose bootstrapper path should be reproduced
  .PARAMETER NameWasSpecified
    Whether the caller explicitly supplied the pattern
  #>
  [OutputType([System.IO.FileInfo])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The parsed Advanced Installer metadata object')]
    [psobject]$Installer,

    [Parameter(Mandatory, HelpMessage = 'The extracted MSI candidates')]
    [System.IO.FileInfo[]]$Item,

    [Parameter(Mandatory, HelpMessage = 'The extraction root used to calculate payload-relative paths')]
    [string]$ExtractionPath,

    [Parameter(Mandatory, HelpMessage = 'The optional MSI file name or wildcard constraint')]
    [string]$Pattern,

    [string]$Architecture,

    [bool]$NameWasSpecified
  )

  $SelectionProperty = $Installer.PSObject.Properties['MsiPayloadSelection']
  $Selection = $null -eq $SelectionProperty ? $null : $SelectionProperty.Value
  if ($Selection -and $Selection.SourceKind -eq 'Download') {
    throw "Advanced Installer obtains its main payload from MainAppURL '$($Selection.MainAppUrl)'; no embedded MSI represents the runtime selection"
  }

  # The caller's pattern narrows the extracted set, but it never replaces the SFX-selected relative
  # path when configuration metadata is available.
  $Candidates = @($Item | Where-Object {
      $_.Name -like $Pattern -or $_.FullName -like $Pattern -or ([System.IO.Path]::GetRelativePath($ExtractionPath, $_.FullName)) -like $Pattern
    })
  if (-not $Candidates) { throw "No Advanced Installer MSI matched the pattern: $Pattern" }

  # Resolve the architecture branch exactly as the bootstrapper would. Ambiguous all-platform
  # packages require an explicit host architecture instead of guessing from MSI metadata.
  $SelectedRelativePath = if ($Selection -and $Architecture) {
    $ArchitecturePropertyName = "$($Architecture.Substring(0, 1).ToUpperInvariant())$($Architecture.Substring(1))MsiPath"
    $ArchitecturePathProperty = $Selection.PSObject.Properties[$ArchitecturePropertyName]
    if ($null -eq $ArchitecturePathProperty -or [string]::IsNullOrWhiteSpace([string]$ArchitecturePathProperty.Value)) {
      throw "The Advanced Installer payload metadata does not define an MSI path for '$Architecture'"
    }
    [string]$ArchitecturePathProperty.Value
  } elseif ($Selection -and -not $Selection.AllPlatforms) {
    [string]$Selection.BaseMsiPath
  } elseif ($Selection -and $NameWasSpecified -and $Candidates.Count -eq 1) {
    return $Candidates[0]
  } elseif ($Selection -and $Selection.AllPlatforms) {
    throw 'This Advanced Installer bootstrapper selects different MSI paths by host architecture; specify -Architecture'
  } else {
    $null
  }

  if (-not [string]::IsNullOrWhiteSpace($SelectedRelativePath)) {
    $Selected = @($Candidates | Where-Object {
        [System.IO.Path]::GetRelativePath($ExtractionPath, $_.FullName).Equals($SelectedRelativePath, [System.StringComparison]::OrdinalIgnoreCase)
      })
    if ($Selected.Count -eq 1) { return $Selected[0] }
    if ($Selected.Count -gt 1) { throw "Multiple extracted MSI files have the bootstrapper-selected path: $SelectedRelativePath" }
    throw "The bootstrapper-selected MSI path was not extracted: $SelectedRelativePath"
  }

  return Resolve-AdvancedInstallerMatch -Item $Candidates -Pattern $Pattern
}

function Get-AdvancedInstallerCommandLineLanguageId {
  <#
  .SYNOPSIS
    Extract a standalone Advanced Installer /exelang <langId> numeric LCID from a command line.
  .PARAMETER CommandLine
    Combined silent/custom command-line switches for an installer entry.
  #>
  [OutputType([pscustomobject])]
  param ([AllowNull()][AllowEmptyString()][string]$CommandLine)

  if ([string]::IsNullOrWhiteSpace($CommandLine)) {
    return [pscustomobject]@{ Found = $false; Lcid = $null; Conflict = $false }
  }
  $Tokens = [Collections.Generic.List[object]]::new()
  $Current = [Text.StringBuilder]::new()
  $InQuotes = $false
  $WasQuoted = $false
  for ($Index = 0; $Index -lt $CommandLine.Length; $Index++) {
    $Ch = $CommandLine[$Index]
    if ($Ch -eq '"') {
      $InQuotes = -not $InQuotes
      $WasQuoted = $true
      continue
    }
    if (-not $InQuotes -and [char]::IsWhiteSpace($Ch)) {
      if ($Current.Length -gt 0 -or $WasQuoted) {
        $Tokens.Add([pscustomobject]@{ Text = $Current.ToString(); Quoted = $WasQuoted })
        $null = $Current.Clear()
        $WasQuoted = $false
      }
      continue
    }
    $null = $Current.Append($Ch)
  }
  if ($Current.Length -gt 0 -or $WasQuoted) {
    $Tokens.Add([pscustomobject]@{ Text = $Current.ToString(); Quoted = $WasQuoted })
  }

  $Lcids = [Collections.Generic.HashSet[int]]::new()
  $HasMalformed = $false
  for ($Index = 0; $Index -lt $Tokens.Count; $Index++) {
    $Token = $Tokens[$Index]
    if ($Token.Quoted -or $Token.Text -ine '/exelang') { continue }
    if ($Index + 1 -ge $Tokens.Count) { $HasMalformed = $true; continue }
    $Next = $Tokens[$Index + 1]
    [int]$ParsedLcid = 0
    if ($Next.Text -match '^\d+$' -and [int]::TryParse($Next.Text, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedLcid) -and $ParsedLcid -gt 0) {
      $null = $Lcids.Add($ParsedLcid)
      $Index++
    } else {
      $HasMalformed = $true
    }
  }

  if ($Lcids.Count -gt 1 -or ($HasMalformed -and $Lcids.Count -gt 0)) {
    return [pscustomobject]@{ Found = $true; Lcid = $null; Conflict = $true }
  }
  if ($Lcids.Count -eq 1) {
    foreach ($SingleLcid in $Lcids) { return [pscustomobject]@{ Found = $true; Lcid = [string]$SingleLcid; Conflict = $false } }
  }
  return [pscustomobject]@{ Found = $false; Lcid = $null; Conflict = $HasMalformed }
}

function Get-AdvancedInstallerMsiInfo {
  <#
  .SYNOPSIS
    Read MSI metadata from a statically extracted Advanced Installer payload
  .DESCRIPTION
    Load a Get-MsiInstallerInfo provider in the current session before calling this command.
  .PARAMETER Path
    The path to the installer
  .PARAMETER Installer
    The parsed Advanced Installer metadata object
  .PARAMETER Name
    The MSI file name or wildcard pattern to locate after extraction
  .PARAMETER Architecture
    The target host architecture used to reproduce the bootstrapper's MSI path selection
  .PARAMETER Locale
    Optional BCP-47 locale tag or decimal LCID used to resolve a language-specific ProductCode
    from Advanced Installer GeneralOptions when the bootstrapper defines distinct ProductCodes per language.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Installer', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The parsed Advanced Installer metadata object')]
    [psobject]$Installer,

    [Parameter(HelpMessage = 'The MSI file name or wildcard pattern to locate after extraction')]
    [string]$Name = '*.msi',

    [Parameter(HelpMessage = "The target host architecture used to reproduce the bootstrapper's MSI path selection")]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture,

    [Parameter(HelpMessage = 'Optional BCP-47 locale tag or decimal LCID for multi-language ProductCode selection')]
    [AllowNull()]
    [AllowEmptyString()]
    [string]$Locale,

    [Parameter(HelpMessage = 'Optional command line containing /exelang <LCID> switches')]
    [AllowNull()]
    [AllowEmptyString()]
    [string]$CommandLine
  )

  process {
    $NameWasSpecified = $PSBoundParameters.ContainsKey('Name')
    $CommandLineLang = Get-AdvancedInstallerCommandLineLanguageId -CommandLine $CommandLine
    $HasConflictingCommandLineLang = $CommandLineLang.Conflict
    if (-not $HasConflictingCommandLineLang -and $CommandLineLang.Found -and -not [string]::IsNullOrWhiteSpace($CommandLineLang.Lcid)) {
      $Locale = $CommandLineLang.Lcid
    }
    $LocaleWasSpecified = -not [string]::IsNullOrWhiteSpace($Locale)
    $Installer = switch ($PSCmdlet.ParameterSetName) {
      'Path' { Get-AdvancedInstallerInfo -Path $Path }
      'Installer' { $Installer }
      default { throw 'Invalid parameter set.' }
    }

    $ExpandedPath = New-AdvancedInstallerTempFolder

    try {
      # Expansion recovers only MSI-relevant catalog paths (skipping large application-file
      # archives and non-MSI blobs), then selection metadata chooses the one runtime MSI.
      Expand-AdvancedInstaller -Installer $Installer -DestinationPath $ExpandedPath -CollisionAction Rename -MsiOnly | Out-Null
      $MsiFiles = @(Get-ChildItem -Path $ExpandedPath -Filter '*.msi' -Recurse -File | Sort-Object -Property FullName)
      $MsiFile = Resolve-AdvancedInstallerMsiFile -Installer $Installer -Item $MsiFiles -ExtractionPath $ExpandedPath -Pattern $Name -Architecture $Architecture -NameWasSpecified $NameWasSpecified
      if (-not (Get-Command -Name 'Get-MsiInstallerInfo' -ListImported -ErrorAction Ignore)) {
        throw 'Reading embedded MSI metadata requires a loaded Get-MsiInstallerInfo provider.'
      }
      $MsiInfo = Get-MsiInstallerInfo -Path $MsiFile.FullName

      # MSI metadata validates the already selected payload; it is not used as the selector.
      if ($Architecture -and $MsiInfo.PackageArchitecture -cne $Architecture) {
        throw "Advanced Installer selected '$($MsiFile.Name)' for '$Architecture', but the MSI package architecture is '$($MsiInfo.PackageArchitecture)'"
      }

      $SelectionProperty = $Installer.PSObject.Properties['MsiPayloadSelection']
      $SelectionMethod = $null -eq $SelectionProperty ? $null : $SelectionProperty.Value.SelectionMethod
      $ArchitectureSelectionMode = $null -eq $SelectionProperty ? $null : $SelectionProperty.Value.ArchitectureSelectionMode

      $LocInfoProperty = $Installer.PSObject.Properties['LocalizedProductCodeInfo']
      $LocInfo = if ($null -ne $LocInfoProperty -and $null -ne $LocInfoProperty.Value) {
        $LocInfoProperty.Value
      } else {
        $GenOptProp = $Installer.PSObject.Properties['GeneralOptions']
        Get-AdvancedInstallerLocalizedProductCodeInfo -GeneralOptions ($null -eq $GenOptProp ? $null : $GenOptProp.Value)
      }

      $EffectiveProductCode = $MsiInfo.ProductCode
      $EffectiveArpProductCode = $MsiInfo.AppsAndFeaturesProductCode
      $SelectedLocale = $null
      $SelectedLcid = $null
      $ExtraDiagnostics = [Collections.Generic.List[object]]::new()
      $UnresolvedList = [Collections.Generic.List[string]]::new()
      foreach ($Field in @($MsiInfo.UnresolvedFields)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$Field)) { $UnresolvedList.Add([string]$Field) }
      }

      $MsiMatchesIniMap = -not [string]::IsNullOrWhiteSpace([string]$MsiInfo.ProductCode) -and (
        ($LocInfo.DistinctProductCodes -icontains [string]$MsiInfo.ProductCode) -or
        ($LocInfo.DefaultProductCode -and $LocInfo.DefaultProductCode.Equals([string]$MsiInfo.ProductCode, [StringComparison]::OrdinalIgnoreCase))
      )
      $CanApplyIniLanguageMap = -not $NameWasSpecified -and $LocInfo.IsConsistent -and $MsiMatchesIniMap

      $UsesDistinctCustomArpKey = -not [string]::IsNullOrWhiteSpace([string]$MsiInfo.AppsAndFeaturesProductCode) -and
        -not [string]::IsNullOrWhiteSpace([string]$MsiInfo.ProductCode) -and
        -not ([string]$MsiInfo.AppsAndFeaturesProductCode).Equals([string]$MsiInfo.ProductCode, [StringComparison]::OrdinalIgnoreCase)

      $ArpIdentityMode = 'Single'
      $ArpEntries = [Collections.Generic.List[object]]::new()
      $ArpProfileUnresolved = [Collections.Generic.List[string]]::new()

      if ($HasConflictingCommandLineLang) {
        $ExtraDiagnostics.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Localization.ConflictingCommandLineLanguage' -Source 'AdvancedInstaller' -Message 'Conflicting or malformed /exelang switches were found in the installer command line; ProductCode remains unresolved.' -Kind Ambiguous -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries')))
        if (-not $UnresolvedList.Contains('ProductCode')) { $UnresolvedList.Add('ProductCode') }
        if (-not $UnresolvedList.Contains('AppsAndFeaturesEntries.ProductCode')) { $UnresolvedList.Add('AppsAndFeaturesEntries.ProductCode') }
        $ArpIdentityMode = 'Unknown'
        $ArpProfileUnresolved.Add('ProductCode')
      } elseif ($LocInfo.HasMultipleProductCodes -or -not $LocInfo.IsConsistent) {
        if (-not $CanApplyIniLanguageMap) {
          $Reason = if ($NameWasSpecified) {
            'explicit -Name selection bypassed primary bootstrapper payload mapping'
          } elseif (-not $LocInfo.IsConsistent) {
            'the GeneralOptions ProductCode language map contains conflicting or malformed entries'
          } else {
            "the selected MSI ProductCode '$($MsiInfo.ProductCode)' does not match the bootstrapper GeneralOptions language map (for example an alternate architecture payload)"
          }
          $ExtraDiagnostics.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Localization.LanguageMapNotApplicable' -Source 'AdvancedInstaller' -Message "Advanced Installer defines localized ProductCode metadata, but the INI language map could not be safely applied because $Reason; preserving base MSI metadata and marking ProductCode unresolved." -Kind Ambiguous -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence ([ordered]@{ MsiProductCode = $MsiInfo.ProductCode; DefaultProductCode = $LocInfo.DefaultProductCode; LocalizedProductCodes = $LocInfo.LocalizedProductCodes })))
          if (-not $UnresolvedList.Contains('ProductCode')) { $UnresolvedList.Add('ProductCode') }
          if (-not $UnresolvedList.Contains('AppsAndFeaturesEntries.ProductCode')) { $UnresolvedList.Add('AppsAndFeaturesEntries.ProductCode') }
          if (-not $UsesDistinctCustomArpKey) {
            $ArpIdentityMode = 'Unknown'
            $ArpProfileUnresolved.Add('ProductCode')
          }
        } elseif ($LocaleWasSpecified) {
          $MatchResult = Resolve-AdvancedInstallerLocaleProductCode -LocalizationInfo $LocInfo -Locale $Locale
          if ($MatchResult.Matched) {
            $SelectedEntry = $MatchResult.Entry
            $SelectedLcid = [int]$SelectedEntry.Lcid
            $SelectedLocale = $SelectedEntry.CultureName ?? ([string]$SelectedLcid)
            $EffectiveProductCode = [string]$SelectedEntry.ProductCode
            if (-not $UsesDistinctCustomArpKey) {
              $EffectiveArpProductCode = $EffectiveProductCode
            }
          } else {
            $ExtraDiagnostics.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Localization.LocaleNotFound' -Source 'AdvancedInstaller' -Message "Requested locale '$Locale' did not uniquely match any LCID in Advanced Installer GeneralOptions ($($MatchResult.Reason)). Available LCIDs: $(@($LocInfo.Entries | ForEach-Object { if ($_.CultureName) { "$($_.Lcid) ($($_.CultureName))" } else { "$($_.Lcid)" } }) -join ', ')." -Kind Mismatch -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence ([ordered]@{ RequestedLocale = $Locale; Reason = $MatchResult.Reason; LocalizedProductCodes = $LocInfo.LocalizedProductCodes })))
            if (-not $UnresolvedList.Contains('ProductCode')) { $UnresolvedList.Add('ProductCode') }
            if (-not $UnresolvedList.Contains('AppsAndFeaturesEntries.ProductCode')) { $UnresolvedList.Add('AppsAndFeaturesEntries.ProductCode') }
            if (-not $UsesDistinctCustomArpKey) {
              $ArpIdentityMode = 'Unknown'
              $ArpProfileUnresolved.Add('ProductCode')
            }
          }
        } else {
          $ExtraDiagnostics.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.Localization.MultipleProductCodes' -Source 'AdvancedInstaller' -Message "Advanced Installer uses $($LocInfo.DistinctProductCodes.Count) distinct ProductCodes depending on installation language. Specify -Locale (or lock the EXE language with /exelang <LCID>) to select a deterministic ProductCode." -Kind Ambiguous -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence ([ordered]@{ DefaultProductCode = $LocInfo.DefaultProductCode; LocalizedProductCodes = $LocInfo.LocalizedProductCodes })))
          if (-not $UnresolvedList.Contains('ProductCode')) { $UnresolvedList.Add('ProductCode') }
          if (-not $UnresolvedList.Contains('AppsAndFeaturesEntries.ProductCode')) { $UnresolvedList.Add('AppsAndFeaturesEntries.ProductCode') }
          if (-not $UsesDistinctCustomArpKey) {
            # Generate variants for the visible ARP key; multiple native MSI GUIDs that map
            # to a single stable custom key remain Single.
            $ArpIdentityMode = 'MultiVariant'
            $AdvMultiUpgradeCode = ([string]$MsiInfo.AppsAndFeaturesInstallerType -in @('msi', 'wix', '')) ? $MsiInfo.UpgradeCode : $null
            foreach ($LocEntry in @($LocInfo.Entries)) {
              $VariantKey = if (-not [string]::IsNullOrWhiteSpace([string]$LocEntry.CultureName)) { [string]$LocEntry.CultureName } else { [string]$LocEntry.Lcid }
              $ArpEntries.Add((New-InstallerArpEntry `
                    -ProductCode ([string]$LocEntry.ProductCode) `
                    -NativeProductCode ([string]$LocEntry.ProductCode) `
                    -UpgradeCode $AdvMultiUpgradeCode `
                    -DisplayName $MsiInfo.DisplayName `
                    -DisplayVersion $MsiInfo.DisplayVersion `
                    -DisplayVersionSource 'PropertyTable' `
                    -Publisher $MsiInfo.Publisher `
                    -InstallerType $MsiInfo.AppsAndFeaturesInstallerType `
                    -Scope $MsiInfo.Scope `
                    -VariantKey $VariantKey))
            }
          }
        }
      } elseif ($LocaleWasSpecified -and $LocInfo.HasLocalizedProductCodes -and $CanApplyIniLanguageMap) {
        $MatchResult = Resolve-AdvancedInstallerLocaleProductCode -LocalizationInfo $LocInfo -Locale $Locale
        if ($MatchResult.Matched) {
          $SelectedLcid = [int]$MatchResult.Entry.Lcid
          $SelectedLocale = $MatchResult.Entry.CultureName ?? ([string]$SelectedLcid)
        }
      }

      $AdvArpProfile = if ($MsiInfo.WritesAppsAndFeaturesEntry -eq $true) {
        if ($ArpIdentityMode -ceq 'Single') {
          $AdvSingleUpgradeCode = ([string]$MsiInfo.AppsAndFeaturesInstallerType -in @('msi', 'wix', '')) ? $MsiInfo.UpgradeCode : $null
          $ArpEntries.Add((New-InstallerArpEntry `
                -ProductCode $EffectiveArpProductCode `
                -NativeProductCode $EffectiveProductCode `
                -UpgradeCode $AdvSingleUpgradeCode `
                -DisplayName $MsiInfo.DisplayName `
                -DisplayVersion $MsiInfo.DisplayVersion `
                -DisplayVersionSource ($UsesDistinctCustomArpKey ? 'Arp' : 'PropertyTable') `
                -Publisher $MsiInfo.Publisher `
                -InstallerType $MsiInfo.AppsAndFeaturesInstallerType `
                -Scope $MsiInfo.Scope `
                -VariantKey $SelectedLocale))
        }
        $MsiProfileUnresolved = if ($MsiInfo.PSObject.Properties['ArpProfile'] -and $null -ne $MsiInfo.ArpProfile) { @($MsiInfo.ArpProfile.UnresolvedFields) } else { @() }
        New-InstallerArpProfile -State 'Present' -IdentityMode $ArpIdentityMode -OwnerKind 'Product' -Source 'AdvancedInstaller' -Entries $ArpEntries.ToArray() -UnresolvedFields (@($ArpProfileUnresolved.ToArray()) + $MsiProfileUnresolved)
      } elseif ($MsiInfo.WritesAppsAndFeaturesEntry -eq $false) {
        New-InstallerArpProfile -State 'Hidden' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'AdvancedInstaller'
      } else {
        New-InstallerArpProfile -State 'Unknown' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'AdvancedInstaller'
      }

      $CombinedDiagnostics = @(Merge-InstallerDiagnostics -Diagnostic (@(ConvertTo-InstallerDiagnostic -InputObject @([object[]]@($MsiInfo.Diagnostics)) -Source 'AdvancedInstaller' -Kind Incomplete -Areas Metadata) + @($ExtraDiagnostics.ToArray())))

      return [pscustomobject][ordered]@{
        Path                          = $MsiFile.FullName
        InstallerType                 = $MsiInfo.InstallerType
        ProductCode                   = $EffectiveProductCode
        UpgradeCode                   = $MsiInfo.UpgradeCode
        DisplayName                   = $MsiInfo.DisplayName
        DisplayVersion                = $MsiInfo.DisplayVersion
        Publisher                     = $MsiInfo.Publisher
        Scope                         = $MsiInfo.Scope
        DefaultInstallLocation        = $MsiInfo.DefaultInstallLocation
        WritesAppsAndFeaturesEntry    = $MsiInfo.WritesAppsAndFeaturesEntry
        AppsAndFeaturesProductCode    = $EffectiveArpProductCode
        AppsAndFeaturesInstallerType  = $MsiInfo.AppsAndFeaturesInstallerType
        Diagnostics                   = $CombinedDiagnostics
        UnresolvedFields              = [string[]]@($UnresolvedList | Select-Object -Unique)
        ArpProfile                    = $AdvArpProfile
        Name                          = $MsiFile.Name
        PackageArchitecture           = $MsiInfo.PackageArchitecture
        Template                      = $MsiInfo.Template
        InstallerBuilder              = $MsiInfo.InstallerBuilder
        InstallerBuilderVersion       = $MsiInfo.InstallerBuilderVersion
        InstallerBuilderVersionSource = $MsiInfo.InstallerBuilderVersionSource
        InstallLocationProperty       = $MsiInfo.InstallLocationProperty
        InstallLocationSwitch         = $MsiInfo.InstallLocationSwitch
        Protocols                     = $MsiInfo.Protocols
        FileExtensions                = $MsiInfo.FileExtensions
        RegistryAssociationInfo       = $MsiInfo.RegistryAssociationInfo
        SelectionMethod               = $SelectionMethod
        ArchitectureSelectionMode     = $ArchitectureSelectionMode
        SelectedMsiPath               = [System.IO.Path]::GetRelativePath($ExpandedPath, $MsiFile.FullName)
        LocalizedProductCodes         = $LocInfo.LocalizedProductCodes
        LocalizedProductCodeEntries   = $LocInfo.Entries
        DefaultProductCode            = $LocInfo.DefaultProductCode
        HasLocalizedProductCodes      = $LocInfo.HasLocalizedProductCodes
        HasMultipleProductCodes       = $LocInfo.HasMultipleProductCodes
        SelectedLocale                = $SelectedLocale
        SelectedLcid                  = $SelectedLcid
      }
    } finally {
      Remove-Item -Path $ExpandedPath -Recurse -Force -ErrorAction 'Continue' -ProgressAction 'SilentlyContinue'
    }
  }
}

function Read-ProductVersionFromAdvancedInstaller {
  <#
  .SYNOPSIS
    Read the ProductVersion property value from the MSI payload inside an Advanced Installer executable
  .PARAMETER Path
    The path to the installer
  .PARAMETER Installer
    The parsed Advanced Installer metadata object
  .PARAMETER Name
    The MSI file name or wildcard pattern to locate after extraction
  .PARAMETER Architecture
    The target host architecture used to reproduce the bootstrapper's MSI path selection
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Installer', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The parsed Advanced Installer metadata object')]
    [psobject]$Installer,

    [Parameter(HelpMessage = 'The MSI file name or wildcard pattern to locate after extraction')]
    [string]$Name = '*.msi',

    [Parameter(HelpMessage = "The target host architecture used to reproduce the bootstrapper's MSI path selection")]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  process {
    (Get-AdvancedInstallerMsiInfo @PSBoundParameters).DisplayVersion
  }
}

function Read-ProductCodeFromAdvancedInstaller {
  <#
  .SYNOPSIS
    Read the ProductCode property value from the MSI payload inside an Advanced Installer executable
  .PARAMETER Path
    The path to the installer
  .PARAMETER Installer
    The parsed Advanced Installer metadata object
  .PARAMETER Name
    The MSI file name or wildcard pattern to locate after extraction
  .PARAMETER Architecture
    The target host architecture used to reproduce the bootstrapper's MSI path selection
  .PARAMETER Locale
    Optional BCP-47 locale tag or decimal LCID for multi-language ProductCode selection
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Installer', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The parsed Advanced Installer metadata object')]
    [psobject]$Installer,

    [Parameter(HelpMessage = 'The MSI file name or wildcard pattern to locate after extraction')]
    [string]$Name = '*.msi',

    [Parameter(HelpMessage = "The target host architecture used to reproduce the bootstrapper's MSI path selection")]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture,

    [Parameter(HelpMessage = 'Optional BCP-47 locale tag or decimal LCID for multi-language ProductCode selection')]
    [AllowNull()]
    [AllowEmptyString()]
    [string]$Locale
  )

  process {
    (Get-AdvancedInstallerMsiInfo @PSBoundParameters).ProductCode
  }
}

function Read-UpgradeCodeFromAdvancedInstaller {
  <#
  .SYNOPSIS
    Read the UpgradeCode property value from the MSI payload inside an Advanced Installer executable
  .PARAMETER Path
    The path to the installer
  .PARAMETER Installer
    The parsed Advanced Installer metadata object
  .PARAMETER Name
    The MSI file name or wildcard pattern to locate after extraction
  .PARAMETER Architecture
    The target host architecture used to reproduce the bootstrapper's MSI path selection
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the installer')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Installer', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The parsed Advanced Installer metadata object')]
    [psobject]$Installer,

    [Parameter(HelpMessage = 'The MSI file name or wildcard pattern to locate after extraction')]
    [string]$Name = '*.msi',

    [Parameter(HelpMessage = "The target host architecture used to reproduce the bootstrapper's MSI path selection")]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  process {
    (Get-AdvancedInstallerMsiInfo @PSBoundParameters).UpgradeCode
  }
}

Export-ModuleMember -Function Get-AdvancedInstallerFormatInfo, Get-AdvancedInstallerInfo, Expand-AdvancedInstaller, Get-AdvancedInstallerMsiRange, Get-AdvancedInstallerPartialMsiInfo, Get-AdvancedInstallerMsiInfo, Get-AdvancedInstallerCommandLineLanguageId, Read-ProductVersionFromAdvancedInstaller, Read-ProductCodeFromAdvancedInstaller, Read-UpgradeCodeFromAdvancedInstaller
