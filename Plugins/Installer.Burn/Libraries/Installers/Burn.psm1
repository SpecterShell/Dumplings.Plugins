# SPDX-License-Identifier: Apache-2.0
# Format sources:
# - https://github.com/wixtoolset/wix/blob/main/src/wix/WixToolset.Core.Burn/Bundles/BurnCommon.cs
# - https://github.com/wixtoolset/wix/blob/main/src/wix/WixToolset.Core.Burn/Bundles/BurnReader.cs
# - https://github.com/wixtoolset/wix/blob/main/src/wix/WixToolset.Core.Burn/CommandLine/ExtractSubcommand.cs
# Burn binary structure consumed here (section-relative, little-endian integers):
#
#   PE bundle
#   +-- .wixburn
#   |   Offset  Size  Field
#   |   0x00       4  Magic: 00 43 F1 00 (uint32 0x00F14300)
#   |   0x04       4  Format version (2)
#   |   0x08      16  Bundle GUID
#   |   0x18       4  StubSize -> absolute UX CAB offset
#   |   0x1C      12  original checksum/signature metadata
#   |   0x28       4  container format (1 = CAB)
#   |   0x2C       4  container count, including UX
#   |   0x30     4*N  UX size followed by attached-container sizes
#   +-- [StubSize, StubSize + UXSize) UX CAB
#   |   +-- entry "0" -> UX\manifest.xml
#   |   `-- u* entries -> UX\<Payload.FilePath>
#   +-- optional padding and original engine signature -> EngineSize
#   +-- [EngineSize, ...] attached CAB slots in header order
#   |   `-- a* entries -> <Container.Id>\<Payload.FilePath>
#   `-- optional current Authenticode signature after attached containers
#
# Every CAB is exposed through an exact declared range. BurnManifest XML maps
# opaque CAB source IDs to logical output paths and identifies detached/external
# payloads whose bytes are not present in the bundle.

# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

# .wixburn field offsets are relative to the section's raw file range.
$BURN_SECTION_OFFSET_MAGIC = 0
$BURN_SECTION_OFFSET_VERSION = 4
$BURN_SECTION_OFFSET_BUNDLEGUID = 8
$BURN_SECTION_OFFSET_STUBSIZE = 24
$BURN_SECTION_OFFSET_ORIGINALCHECKSUM = 28
$BURN_SECTION_OFFSET_ORIGINALSIGNATUREOFFSET = 32
$BURN_SECTION_OFFSET_ORIGINALSIGNATURESIZE = 36
$BURN_SECTION_OFFSET_FORMAT = 40
$BURN_SECTION_OFFSET_COUNT = 44
$BURN_SECTION_OFFSET_UXSIZE = 48
$BURN_SECTION_MIN_SIZE = 52
$BURN_SECTION_MAGIC = 0x00f14300
$BURN_SECTION_VERSION = 0x00000002
$BURN_MAXIMUM_CONTAINER_COUNT = 65536
$BURN_MAXIMUM_CABINET_ENTRIES = 65536

function Get-BurnEngineInfo {
  <#
  .SYNOPSIS
    Get the engine header layout from a WiX bundle file
  .DESCRIPTION
    Read the .wixburn section header: bundle code, format version, stub size,
    signature boundary, container layout, and engine size.
  .PARAMETER Path
    The path to the WiX bundle file
  .PARAMETER Stream
    The binary stream of the WiX bundle file
  .LINK
    https://github.com/wixtoolset/wix/blob/main/src/wix/WixToolset.Core.Burn/Bundles/BurnCommon.cs
  #>
  [CmdletBinding()]
  param(
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Stream', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The binary stream of the WiX bundle file')]
    [System.IO.Stream]$Stream
  )

  process {
    $OwnsStream = $PSCmdlet.ParameterSetName -eq 'Path'
    if ($OwnsStream) {
      $Path = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
      $Stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    }
    if (-not $Stream.CanRead -or -not $Stream.CanSeek) { throw 'Burn parsing requires a readable, seekable stream.' }
    $OriginalPosition = $Stream.Position

    try {
      # Shared PE parsing validates DOS/NT headers, section ranges, and the
      # current Authenticode certificate directory without duplicating PE code.
      $PELayout = Get-PELayout -Stream $Stream
      if (-not $PELayout) { throw [IO.InvalidDataException]::new('The file is not a valid PE image.') }
      $WixBurnSections = @($PELayout.Sections | Where-Object Name -CEQ '.wixburn')
      if ($WixBurnSections.Count -ne 1) { throw [IO.InvalidDataException]::new('Missing or ambiguous .wixburn section. Not a valid WiX Burn installer.') }
      $WixBurnSection = $WixBurnSections[0]
      [long]$WixBurnDataOffset = $WixBurnSection.RawOffset
      [long]$WixBurnRawDataSize = $WixBurnSection.RawSize
      if ($WixBurnRawDataSize -lt $Script:BURN_SECTION_MIN_SIZE) { throw [IO.InvalidDataException]::new('.wixburn section too small. Invalid installer.') }
      if ($WixBurnDataOffset -lt 0 -or $WixBurnRawDataSize -gt $Stream.Length - $WixBurnDataOffset) { throw [IO.InvalidDataException]::new('.wixburn section range is outside the installer.') }

      # Read only the fixed prefix first. The declared count then determines the
      # exact number of uint32 size records needed from the section.
      $WixBurnPrefix = Read-BinaryBytes -Stream $Stream -Offset $WixBurnDataOffset -Count $Script:BURN_SECTION_MIN_SIZE
      $Magic = [BitConverter]::ToUInt32($WixBurnPrefix, $Script:BURN_SECTION_OFFSET_MAGIC)
      if ($Magic -ne $Script:BURN_SECTION_MAGIC) { throw [IO.InvalidDataException]::new('Invalid WiX Burn magic number.') }
      $Version = [BitConverter]::ToUInt32($WixBurnPrefix, $Script:BURN_SECTION_OFFSET_VERSION)
      if ($Version -ne $Script:BURN_SECTION_VERSION) { throw [NotSupportedException]::new("Unsupported WiX Burn section version: $Version") }
      $Format = [BitConverter]::ToUInt32($WixBurnPrefix, $Script:BURN_SECTION_OFFSET_FORMAT)
      if ($Format -ne 1) { throw [NotSupportedException]::new("Unknown Burn container format: $Format") }
      [uint32]$ContainerCount = [BitConverter]::ToUInt32($WixBurnPrefix, $Script:BURN_SECTION_OFFSET_COUNT)
      [long]$MaximumSectionContainers = [Math]::Floor(($WixBurnRawDataSize - $Script:BURN_SECTION_OFFSET_UXSIZE) / 4)
      if ($ContainerCount -gt $MaximumSectionContainers -or $ContainerCount -gt $Script:BURN_MAXIMUM_CONTAINER_COUNT) { throw [IO.InvalidDataException]::new('The Burn container count exceeds the section or parser limit.') }
      [int]$BurnHeaderSize = $Script:BURN_SECTION_OFFSET_UXSIZE + ([int]$ContainerCount * 4)
      $WixBurnBytes = Read-BinaryBytes -Stream $Stream -Offset $WixBurnDataOffset -Count $BurnHeaderSize

      $BundleGuidBytes = [byte[]]::new(16)
      [Array]::Copy($WixBurnBytes, $Script:BURN_SECTION_OFFSET_BUNDLEGUID, $BundleGuidBytes, 0, $BundleGuidBytes.Length)
      $BundleCode = [Guid]::new($BundleGuidBytes)
      [long]$StubSize = [BitConverter]::ToUInt32($WixBurnBytes, $Script:BURN_SECTION_OFFSET_STUBSIZE)
      $OriginalChecksum = [BitConverter]::ToUInt32($WixBurnBytes, $Script:BURN_SECTION_OFFSET_ORIGINALCHECKSUM)
      [long]$OriginalSignatureOffset = [BitConverter]::ToUInt32($WixBurnBytes, $Script:BURN_SECTION_OFFSET_ORIGINALSIGNATUREOFFSET)
      [long]$OriginalSignatureSize = [BitConverter]::ToUInt32($WixBurnBytes, $Script:BURN_SECTION_OFFSET_ORIGINALSIGNATURESIZE)
      if ($StubSize -le 0 -or $StubSize -gt $Stream.Length) { throw [IO.InvalidDataException]::new('The Burn stub size is outside the installer.') }

      $CertificateDirectory = $PELayout.DataDirectories['Certificate']
      [long]$CurrentSignatureOffset = if ($CertificateDirectory -and $CertificateDirectory.Size -gt 0 -and $CertificateDirectory.Offset -ge 0) { $CertificateDirectory.Offset } else { 0 }
      [long]$CurrentSignatureSize = if ($CurrentSignatureOffset -gt 0) { $CertificateDirectory.Size } else { 0 }
      if ($CurrentSignatureOffset -gt 0 -and $CurrentSignatureSize -gt $Stream.Length - $CurrentSignatureOffset) { throw [IO.InvalidDataException]::new('The current Authenticode signature range is outside the installer.') }

      $ContainerSizes = [Collections.Generic.List[long]]::new([int]$ContainerCount)
      for ($Index = 0; $Index -lt $ContainerCount; $Index++) {
        [long]$Size = [BitConverter]::ToUInt32($WixBurnBytes, $Script:BURN_SECTION_OFFSET_UXSIZE + ($Index * 4))
        if ($Size -le 0) { throw [IO.InvalidDataException]::new("Burn container $Index has an invalid size.") }
        $ContainerSizes.Add($Size)
      }
      [long]$UXSize = $ContainerCount -gt 0 ? $ContainerSizes[0] : 0
      if ($UXSize -gt $Stream.Length - $StubSize) { throw [IO.InvalidDataException]::new('The Burn UX container range is outside the installer.') }
      [long]$UXEnd = $StubSize + $UXSize
      if ($CurrentSignatureOffset -gt 0 -and $CurrentSignatureOffset -lt $UXEnd) { throw [IO.InvalidDataException]::new('The current Authenticode signature overlaps the Burn UX container.') }

      # Match WiX BurnCommon: attached containers begin after the preserved
      # original engine signature, or after the current signature for a
      # UX-only bundle, otherwise immediately after the UX cabinet.
      [long]$EngineSize = if ($OriginalSignatureOffset -gt 0) {
        if ($OriginalSignatureOffset -lt $UXEnd) { throw [IO.InvalidDataException]::new('The original Burn signature overlaps the UX container.') }
        if ($OriginalSignatureSize -gt $Stream.Length - $OriginalSignatureOffset) { throw [IO.InvalidDataException]::new('The original Burn signature range is outside the installer.') }
        $OriginalSignatureOffset + $OriginalSignatureSize
      } elseif ($CurrentSignatureOffset -gt 0 -and $ContainerCount -lt 2) {
        $CurrentSignatureOffset + $CurrentSignatureSize
      } else {
        $UXEnd
      }
      if ($EngineSize -lt $UXEnd -or $EngineSize -gt $Stream.Length) { throw [IO.InvalidDataException]::new('The Burn engine boundary is inconsistent with the UX container.') }

      $Containers = [Collections.Generic.List[object]]::new([int]$ContainerCount)
      [long]$AttachedOffset = $EngineSize
      for ($Index = 0; $Index -lt $ContainerCount; $Index++) {
        [long]$Offset = $Index -eq 0 ? $StubSize : $AttachedOffset
        [long]$Size = $ContainerSizes[$Index]
        if ($Size -gt $Stream.Length - $Offset) { throw [IO.InvalidDataException]::new("Burn container $Index extends beyond the installer.") }
        $Containers.Add([pscustomobject][ordered]@{
            Index  = $Index
            Kind   = $Index -eq 0 ? 'UX' : 'Attached'
            Offset = $Offset
            Size   = $Size
          })
        if ($Index -gt 0) { $AttachedOffset += $Size }
      }
      if ($CurrentSignatureOffset -gt 0 -and $ContainerCount -gt 1 -and $AttachedOffset -gt $CurrentSignatureOffset) { throw [IO.InvalidDataException]::new('The attached Burn containers overlap the current Authenticode signature.') }

      [pscustomobject][ordered]@{
        Path                    = $Path
        MachineType             = $PELayout.Machine
        BundleCode              = $BundleCode
        Version                 = $Version
        StubSize                = $StubSize
        UXAddress               = $StubSize
        UXSize                  = $UXSize
        OriginalChecksum        = $OriginalChecksum
        OriginalSignatureOffset = $OriginalSignatureOffset
        OriginalSignatureSize   = $OriginalSignatureSize
        CurrentSignatureOffset  = $CurrentSignatureOffset
        CurrentSignatureSize    = $CurrentSignatureSize
        ContainerCount          = $ContainerCount
        AttachedContainers      = $Containers.ToArray()
        EngineSize              = $EngineSize
        WixburnRawDataSize      = $WixBurnRawDataSize
        WixburnDataOffset       = $WixBurnDataOffset
      }
    } finally {
      if ($OwnsStream) {
        $Stream.Dispose()
      } else {
        $null = $Stream.Seek($OriginalPosition, [IO.SeekOrigin]::Begin)
      }
    }
  }
}

function Get-BurnStub {
  <#
  .SYNOPSIS
    Extract the Burn stub (embedded CAB) from a WiX bundle file and return its path
  .PARAMETER Path
    The path to the WiX bundle file
  .PARAMETER Stream
    The binary stream of the WiX bundle file
  #>
  [OutputType([string])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Stream', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The binary stream of the WiX bundle file')]
    [System.IO.Stream]$Stream
  )

  process {
    $OwnsStream = $PSCmdlet.ParameterSetName -eq 'Path'
    if ($OwnsStream) {
      $Path = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
      $Stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    }
    if (-not $Stream.CanRead -or -not $Stream.CanSeek) { throw 'Burn extraction requires a readable, seekable stream.' }
    $OriginalPosition = $Stream.Position
    $CabPath = [IO.Path]::GetTempFileName()
    $Succeeded = $false

    try {
      $BurnInfo = Get-BurnEngineInfo -Stream $Stream
      if ($BurnInfo.ContainerCount -eq 0) { throw 'The Burn bundle has no UX container.' }
      $UXContainer = $BurnInfo.AttachedContainers[0]
      $CabStream = [IO.File]::Open($CabPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
      try {
        # Stream.CopyTo's second argument is a buffer size, not a byte limit.
        # Copy the exact source-declared CAB range through the bounded helper.
        Copy-BinaryStreamRange -Source $Stream -Destination $CabStream -Offset $UXContainer.Offset -Length $UXContainer.Size
      } finally {
        $CabStream.Dispose()
      }
      $Succeeded = $true
      return $CabPath
    } finally {
      if (-not $Succeeded) { Remove-Item -LiteralPath $CabPath -Force -ErrorAction SilentlyContinue }
      if ($OwnsStream) {
        $Stream.Dispose()
      } else {
        $null = $Stream.Seek($OriginalPosition, [IO.SeekOrigin]::Begin)
      }
    }
  }
}

function Read-BurnBoundedXmlDocument {
  <#
  .SYNOPSIS
    Parse a Burn XML document from a stream or text reader under a strict size and DTD budget.
  #>
  [OutputType([xml])]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(Mandatory, ParameterSetName = 'Reader')][IO.TextReader]$Reader,
    [ValidateRange(1, 16777216)][int]$MaximumCharacters = 4MB
  )

  if ($PSCmdlet.ParameterSetName -ceq 'Stream') {
    return (Read-InstallerXmlDocument -Stream $Stream -MaximumBytes $MaximumCharacters -MaximumCharacters $MaximumCharacters)
  }
  return (ConvertFrom-InstallerXml -Reader $Reader -MaximumCharacters $MaximumCharacters)
}

function Get-BurnManifest {
  <#
  .SYNOPSIS
    Get the Burn manifest from a WiX bundle file
  .PARAMETER Path
    The path to the WiX bundle file
  .PARAMETER StubPath
    The path to the extracted Burn stub CAB file
  #>
  [OutputType([xml])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'StubPath', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the extracted Burn stub CAB file')]
    [string]$StubPath
  )

  process {
    $OwnsStub = $PSCmdlet.ParameterSetName -eq 'Path'
    $StubPath = switch ($PSCmdlet.ParameterSetName) {
      'Path' { Get-BurnStub -Path $Path }
      'StubPath' { Resolve-InstallerFileSystemPath -Path $StubPath -PathType Leaf }
      default { throw 'Invalid parameter set.' }
    }
    $StubStream = $null
    $ManifestStream = $null
    $ManifestReader = $null
    try {
      # Open entry 0 through the bounded managed cabinet stream first so member
      # bytes (4 MiB) and folder decode bytes (128 MiB) are capped before XML
      # parsing. Fall back to Windows DTF only for unsupported cabinet variants.
      $UseNativeFallback = $false
      try {
        $StubStream = [IO.File]::OpenRead($StubPath)
        $ManifestStream = Open-CabinetMemberStream -Stream $StubStream -Name '0' -MaximumBytes 4MB -MaximumDecodedBytes 128MB
        return (Read-BurnBoundedXmlDocument -Stream $ManifestStream -MaximumCharacters 4MB)
      } catch [NotSupportedException] {
        if (-not $IsWindows) { throw }
        $UseNativeFallback = $true
      } finally {
        if ($ManifestStream) { $ManifestStream.Dispose(); $ManifestStream = $null }
        if ($StubStream) { $StubStream.Dispose(); $StubStream = $null }
      }

      if ($UseNativeFallback) {
        Import-CabinetDependency
        $Stub = [Microsoft.Deployment.Compression.Cab.CabInfo]::new($StubPath)
        $ManifestReader = $Stub.OpenText('0')
        return (Read-BurnBoundedXmlDocument -Reader $ManifestReader -MaximumCharacters 4MB)
      }
    } finally {
      if ($ManifestReader) { $ManifestReader.Dispose() }
      if ($OwnsStub) { Remove-Item -LiteralPath $StubPath -Force -ErrorAction SilentlyContinue }
    }
  }
}

function Export-BurnContainerRange {
  <#
  .SYNOPSIS
    Materialize one exact Burn container range as a temporary cabinet
  .PARAMETER Stream
    Caller-owned, readable, seekable bundle stream. Its position is restored by
    the shared range-copy helper.
  .PARAMETER Container
    Validated Get-BurnEngineInfo container evidence containing Offset and Size.
  .PARAMETER DestinationPath
    Resolved temporary cabinet path to create or replace.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [Parameter(Mandatory)]$Container,
    [Parameter(Mandatory)][string]$DestinationPath
  )

  $DestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
  $Output = [IO.File]::Open($DestinationPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
  try {
    Copy-BinaryStreamRange -Source $Stream -Destination $Output -Offset $Container.Offset -Length $Container.Size
  } finally {
    $Output.Dispose()
  }
  return $DestinationPath
}

function ConvertTo-BurnExtractionPath {
  <#
  .SYNOPSIS
    Validate and normalize one untrusted Burn manifest or cabinet-relative path
  .PARAMETER Path
    Relative path from Burn XML or a cabinet catalog. Drive, UNC, parent, invalid,
    and Windows reserved-name components are rejected before output reservation.
  .PARAMETER Description
    Human-readable record identity included in malformed-input errors.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Description
  )

  if ([string]::IsNullOrWhiteSpace($Path) -or $Path.IndexOf([char]0) -ge 0) { throw [IO.InvalidDataException]::new("$Description has an empty or invalid path.") }
  $Normalized = $Path.Replace('/', '\')
  if ($Normalized.StartsWith('\') -or [IO.Path]::IsPathRooted($Normalized) -or $Normalized -match '^[A-Za-z]:') { throw [IO.InvalidDataException]::new("$Description has a rooted path: $Path") }
  $Components = $Normalized.Split('\')
  foreach ($Component in $Components) {
    if ([string]::IsNullOrEmpty($Component) -or $Component -in '.', '..') { throw [IO.InvalidDataException]::new("$Description contains a path traversal or empty segment: $Path") }
    # Burn names target Windows even when the parser runs on Linux. Host-specific
    # invalid-character APIs would otherwise accept alternate-stream syntax there.
    if ($Component -match '[<>:"|?*\x00-\x1F]' -or $Component.EndsWith('.') -or $Component.EndsWith(' ')) {
      throw [IO.InvalidDataException]::new("$Description contains an invalid Windows path component: $Path")
    }
    if ($Component -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') {
      throw [IO.InvalidDataException]::new("$Description contains a reserved Windows path component: $Path")
    }
  }
  return $Components -join '\'
}

function Add-BurnPayloadMapping {
  <#
  .SYNOPSIS
    Add one source-backed Burn payload mapping to a container lookup
  .PARAMETER Map
    Case-insensitive dictionary keyed by normalized CAB source path.
  .PARAMETER SourcePath
    Burn manifest SourcePath naming the physical CAB entry.
  .PARAMETER FilePath
    Burn manifest FilePath projected beneath UX or the authored container ID.
  .PARAMETER FileSize
    Optional Burn manifest uncompressed payload size. Empty values remain unknown.
  #>
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Map,
    [Parameter(Mandatory)][string]$SourcePath,
    [Parameter(Mandatory)][string]$FilePath,
    [string]$FileSize
  )

  $SourceKey = $SourcePath.Replace('/', '\').TrimStart('\')
  if ([string]::IsNullOrWhiteSpace($SourceKey)) { throw [IO.InvalidDataException]::new('A Burn payload has no cabinet SourcePath.') }
  if ([string]::IsNullOrWhiteSpace($FilePath)) { throw [IO.InvalidDataException]::new("Burn payload '$SourcePath' has no FilePath.") }
  $SourceKey = ConvertTo-BurnExtractionPath -Path $SourceKey -Description "Burn payload '$SourcePath' SourcePath"
  $FilePath = ConvertTo-BurnExtractionPath -Path $FilePath -Description "Burn payload '$SourcePath' FilePath"
  [long]$ExpectedSize = -1
  if (-not [string]::IsNullOrWhiteSpace($FileSize) -and (-not [long]::TryParse($FileSize, [ref]$ExpectedSize) -or $ExpectedSize -lt 0)) {
    throw [IO.InvalidDataException]::new("Burn payload '$SourcePath' has an invalid FileSize.")
  }
  if (-not $Map.ContainsKey($SourceKey)) { $Map[$SourceKey] = [Collections.Generic.List[object]]::new() }
  $Map[$SourceKey].Add([pscustomobject][ordered]@{
      FilePath     = $FilePath
      ExpectedSize = $ExpectedSize
    })
}

function Get-BurnExtractionManifestInfo {
  <#
  .SYNOPSIS
    Resolve Burn manifest container slots and logical payload mappings
  .PARAMETER Manifest
    Parsed BurnManifest XML from UX cabinet entry 0.
  .PARAMETER EngineInfo
    Validated physical container ranges from Get-BurnEngineInfo.
  .OUTPUTS
    Container IDs by physical index, UX and attached source maps, and unavailable
    external or detached payload paths.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][xml]$Manifest,
    [Parameter(Mandatory)]$EngineInfo
  )

  $Root = $Manifest.DocumentElement
  if (-not $Root -or $Root.LocalName -ne 'BurnManifest') { throw [IO.InvalidDataException]::new('UX cabinet entry 0 is not a BurnManifest document.') }
  [int]$AttachedSlotCount = [Math]::Max(0, [int]$EngineInfo.ContainerCount - 1)
  $ContainerByIndex = [Collections.Generic.Dictionary[int, string]]::new()
  $IndexByContainer = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::OrdinalIgnoreCase)
  $ContainerIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $DetachedContainerIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $UnindexedAttachedIds = [Collections.Generic.List[string]]::new()

  # AttachedIndex is the source-backed relation between a physical .wixburn
  # size slot and an authored Burn container ID. Detached containers have no
  # physical range in the bundle and are retained only as unavailable evidence.
  foreach ($ContainerNode in @($Root.ChildNodes | Where-Object LocalName -EQ 'Container')) {
    $ContainerId = $ContainerNode.GetAttribute('Id')
    if ([string]::IsNullOrWhiteSpace($ContainerId)) { throw [IO.InvalidDataException]::new('A Burn Container element has no Id.') }
    $ContainerId = ConvertTo-BurnExtractionPath -Path $ContainerId -Description "Burn container ID '$ContainerId'"
    if ($ContainerId.Contains('\')) { throw [IO.InvalidDataException]::new("Burn container ID '$ContainerId' is not a single output directory name.") }
    if (!$ContainerIds.Add($ContainerId)) { throw [IO.InvalidDataException]::new("Burn container ID '$ContainerId' is duplicated.") }
    $AttachedValue = $ContainerNode.GetAttribute('Attached')
    $AttachedIndexText = $ContainerNode.GetAttribute('AttachedIndex')
    $IsAttached = $AttachedValue -in 'yes', 'true', '1'
    $IsDetached = -not [string]::IsNullOrWhiteSpace($AttachedValue) -and -not $IsAttached

    if (-not [string]::IsNullOrWhiteSpace($AttachedIndexText)) {
      [int]$AttachedIndex = 0
      if (-not [int]::TryParse($AttachedIndexText, [ref]$AttachedIndex) -or $AttachedIndex -lt 1 -or $AttachedIndex -gt $AttachedSlotCount) {
        throw [IO.InvalidDataException]::new("Burn container '$ContainerId' has an invalid AttachedIndex.")
      }
      if ($IsDetached) { throw [IO.InvalidDataException]::new("Burn container '$ContainerId' is both detached and assigned an AttachedIndex.") }
      if ($ContainerByIndex.ContainsKey($AttachedIndex)) { throw [IO.InvalidDataException]::new("More than one Burn container uses AttachedIndex $AttachedIndex.") }
      $ContainerByIndex.Add($AttachedIndex, $ContainerId)
      $IndexByContainer.Add($ContainerId, $AttachedIndex)

      $FileSizeText = $ContainerNode.GetAttribute('FileSize')
      if (-not [string]::IsNullOrWhiteSpace($FileSizeText)) {
        [long]$DeclaredSize = 0
        if (-not [long]::TryParse($FileSizeText, [ref]$DeclaredSize) -or $DeclaredSize -ne $EngineInfo.AttachedContainers[$AttachedIndex].Size) {
          throw [IO.InvalidDataException]::new("Burn container '$ContainerId' does not match the size declared by .wixburn.")
        }
      }
    } elseif ($IsAttached) {
      $UnindexedAttachedIds.Add($ContainerId)
    } else {
      $null = $DetachedContainerIds.Add($ContainerId)
    }
  }

  if ($AttachedSlotCount -eq 1) {
    if ($ContainerByIndex.ContainsKey(1)) {
      if ($UnindexedAttachedIds.Count -gt 0) { throw [IO.InvalidDataException]::new('The single attached Burn slot has additional unindexed container candidates.') }
    } else {
      if ($UnindexedAttachedIds.Count -gt 1) { throw [IO.InvalidDataException]::new('The single attached Burn slot has more than one possible container ID.') }
      $ContainerId = $UnindexedAttachedIds.Count -eq 1 ? $UnindexedAttachedIds[0] : 'WixAttachedContainer'
      $ContainerByIndex.Add(1, $ContainerId)
      $IndexByContainer.Add($ContainerId, 1)
    }
  } elseif ($AttachedSlotCount -gt 1) {
    if ($UnindexedAttachedIds.Count -gt 0 -or $ContainerByIndex.Count -ne $AttachedSlotCount) {
      throw [IO.InvalidDataException]::new('The Burn manifest does not unambiguously map every attached container slot.')
    }
  } elseif ($UnindexedAttachedIds.Count -gt 0 -or $ContainerByIndex.Count -gt 0) {
    throw [IO.InvalidDataException]::new('The Burn manifest describes attached containers that are absent from the bundle.')
  }

  $UXMappings = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  $UXNodes = @($Root.ChildNodes | Where-Object LocalName -EQ 'UX')
  if ($UXNodes.Count -ne 1) { throw [IO.InvalidDataException]::new('The Burn manifest does not contain exactly one UX element.') }
  foreach ($PayloadNode in @($UXNodes[0].ChildNodes | Where-Object LocalName -EQ 'Payload')) {
    Add-BurnPayloadMapping -Map $UXMappings -SourcePath $PayloadNode.GetAttribute('SourcePath') `
      -FilePath $PayloadNode.GetAttribute('FilePath') -FileSize $PayloadNode.GetAttribute('FileSize')
  }

  $AttachedMappings = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  $UnavailablePaths = [Collections.Generic.List[string]]::new()
  [int]$ExternalPayloadCount = 0
  [int]$DetachedPayloadCount = 0
  foreach ($PayloadNode in @($Root.ChildNodes | Where-Object LocalName -EQ 'Payload')) {
    $Packaging = $PayloadNode.GetAttribute('Packaging')
    $FilePath = $PayloadNode.GetAttribute('FilePath')
    $ContainerId = $PayloadNode.GetAttribute('Container')
    if ($Packaging -ine 'embedded') {
      $ExternalPayloadCount++
      if (-not [string]::IsNullOrWhiteSpace($FilePath)) { $UnavailablePaths.Add($FilePath) }
      continue
    }

    if ([string]::IsNullOrWhiteSpace($ContainerId)) {
      if ($AttachedSlotCount -ne 1) { throw [IO.InvalidDataException]::new("Embedded Burn payload '$FilePath' has no unambiguous container.") }
      $ContainerId = $ContainerByIndex[1]
    }
    if ($DetachedContainerIds.Contains($ContainerId)) {
      $DetachedPayloadCount++
      if (-not [string]::IsNullOrWhiteSpace($FilePath)) { $UnavailablePaths.Add([IO.Path]::Combine($ContainerId, $FilePath)) }
      continue
    }
    if (-not $IndexByContainer.ContainsKey($ContainerId)) { throw [IO.InvalidDataException]::new("Embedded Burn payload '$FilePath' references unknown container '$ContainerId'.") }
    if (-not $AttachedMappings.ContainsKey($ContainerId)) {
      $AttachedMappings[$ContainerId] = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    }
    Add-BurnPayloadMapping -Map $AttachedMappings[$ContainerId] -SourcePath $PayloadNode.GetAttribute('SourcePath') `
      -FilePath $FilePath -FileSize $PayloadNode.GetAttribute('FileSize')
  }

  return [pscustomobject][ordered]@{
    ContainerByIndex       = $ContainerByIndex
    UXMappings             = $UXMappings
    AttachedMappings       = $AttachedMappings
    DetachedContainerIds   = $DetachedContainerIds
    UnavailablePaths       = $UnavailablePaths.ToArray()
    ExternalPayloadCount   = $ExternalPayloadCount
    DetachedPayloadCount   = $DetachedPayloadCount
    DetachedContainerCount = $DetachedContainerIds.Count
  }
}

function Get-BurnCabinetCatalog {
  <#
  .SYNOPSIS
    Project one physical Burn cabinet catalog into logical WiX extraction paths
  .PARAMETER Path
    Exact temporary cabinet path for one validated Burn container.
  .PARAMETER RootPath
    Logical `UX` or authored container-ID directory beneath the destination.
  .PARAMETER Mapping
    Case-insensitive SourcePath-to-FilePath mapping from BurnManifest XML.
  .PARAMETER ContainerIndex
    Physical .wixburn container slot index used for deterministic ordering.
  .PARAMETER UX
    Treat source entry 0 as UX manifest.xml.
  .PARAMETER MaximumEntries
    Maximum physical records accepted from this cabinet.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$RootPath,
    [Parameter(Mandatory)][Collections.IDictionary]$Mapping,
    [Parameter(Mandatory)][int]$ContainerIndex,
    [switch]$UX,
    [ValidateRange(1, [int]::MaxValue)][int]$MaximumEntries = 65536
  )

  $Entries = @(Get-CabinetEntry -Path $Path -MaximumEntries $MaximumEntries)
  $SeenSources = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $MatchedMappings = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $Catalog = [Collections.Generic.List[object]]::new()
  foreach ($Entry in $Entries) {
    $SourceKey = ConvertTo-BurnExtractionPath -Path $Entry.FullName.Replace('/', '\').TrimStart('\') -Description "Burn cabinet entry '$($Entry.FullName)'"
    if (-not $SeenSources.Add($SourceKey)) { throw "The Burn cabinet contains duplicate source entry '$SourceKey'." }
    if ($UX -and $SourceKey -eq '0') {
      $Catalog.Add([pscustomobject][ordered]@{
          CabinetPath    = $Path
          ContainerIndex = $ContainerIndex
          SourceName     = $Entry.SourceName
          SourcePath     = $SourceKey
          LogicalPath    = [IO.Path]::Combine($RootPath, 'manifest.xml')
          Length         = $Entry.Length
        })
      continue
    }

    if ($Mapping.ContainsKey($SourceKey)) {
      $null = $MatchedMappings.Add($SourceKey)
      foreach ($Target in $Mapping[$SourceKey]) {
        if ($Target.ExpectedSize -ge 0 -and $Target.ExpectedSize -ne $Entry.Length) {
          throw "Burn payload '$SourceKey' does not match its manifest FileSize."
        }
        $Catalog.Add([pscustomobject][ordered]@{
            CabinetPath    = $Path
            ContainerIndex = $ContainerIndex
            SourceName     = $Entry.SourceName
            SourcePath     = $SourceKey
            LogicalPath    = [IO.Path]::Combine($RootPath, $Target.FilePath)
            Length         = $Entry.Length
          })
      }
    } else {
      # WiX extracts every CAB record before applying manifest renames. Retain
      # records absent from the XML under their physical cabinet path.
      $Catalog.Add([pscustomobject][ordered]@{
          CabinetPath    = $Path
          ContainerIndex = $ContainerIndex
          SourceName     = $Entry.SourceName
          SourcePath     = $SourceKey
          LogicalPath    = [IO.Path]::Combine($RootPath, $Entry.FullName)
          Length         = $Entry.Length
        })
    }
  }
  foreach ($SourceKey in $Mapping.Keys) {
    if (-not $MatchedMappings.Contains([string]$SourceKey)) { throw "Burn manifest payload '$SourceKey' is absent from its attached cabinet." }
  }
  return $Catalog.ToArray()
}

function Get-BurnPartialMsiInfo {
  <#
  .SYNOPSIS
    Read one authored MSI payload through bounded Burn and cabinet streams.
  .PARAMETER Path
    Local bundle. The operation closes the source it opens.
  .PARAMETER Stream
    Borrowed readable, seekable bundle source, including an HTTP range stream.
    The original position is restored on every outcome and ownership is retained.
  .PARAMETER ContainerId
    Exact manifest container ID. No detached container is downloaded.
  .PARAMETER PayloadId
    Exact root Payload ID, not a CAB name or a collision-renamed extraction path.
  .PARAMETER ReadMsi
    Synchronous shared reader accepting Stream, Offset, Length and MaximumReadBytes.
    It must return atomic Complete/Incomplete evidence with EvidenceOnly true,
    WholeFileVerified false and no applied MSI transforms.
  .PARAMETER Offset
    Absolute bundle offset within the source, default zero.
  .PARAMETER Length
    Bundle byte length. Defaults to the source remainder after Offset.
  .PARAMETER MaximumSpoolBytes
    Explicit opt-in limit for the selected decoded MSI. Zero refuses MSI spooling.
  .PARAMETER MaximumReadBytes
    Cumulative source reads across headers, manifests, catalogs and decoded members.
    Configure network request, transfer and elapsed-time limits separately.
  .PARAMETER MaximumManifestBytes
    Decoded UX manifest limit, also bounding XML expansion.
  .PARAMETER MaximumCabinetDecodedBytes
    Per-cabinet decoded-byte limit, including skipped prefix blocks. Applied to
    the UX manifest and selected attached member independently.
  .PARAMETER MaximumMsiReadBytes
    Logical read limit for the decoded MSI, separate from outer source work.
  .OUTPUTS
    Selected-MSI evidence with physical CAB coordinates and logical member identity.
    Compressed member offsets are not represented as physical installer offsets.
    No whole-file hash, signature or final installed-state claim is made.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ContainerId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PayloadId,
    [Parameter(Mandatory)][scriptblock]$ReadMsi,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(0, [long]::MaxValue)][long]$MaximumSpoolBytes = 0,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = 64MB,
    [ValidateRange(1, 16777216)][int]$MaximumManifestBytes = 4MB,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumCabinetDecodedBytes = 128MB,
    [ValidateRange(1, 33554432)][int]$MaximumMsiReadBytes = 8MB
  )

  $Source = $View = $Cabinet = $ManifestStream = $XmlReader = $Member = $MsiView = $null
  $Position = $MemberLength = $Selected = $Metadata = $null
  $OwnsStream = $PSCmdlet.ParameterSetName -eq 'Path'
  $Status = 'Incomplete'
  $Reason = $Diagnostic = $null
  try {
    $Source = $OwnsStream ? [IO.File]::OpenRead((Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf)) : $Stream
    $Position = $Source.Position
    $MemberLength = $PSBoundParameters.ContainsKey('Length') ? $Length : $Source.Length - $Offset
    $View = New-BoundedReadStream -Stream $Source -Offset $Offset -Length $MemberLength -LeaveOpen -MaximumReadBytes $MaximumReadBytes
    $Engine = Get-BurnEngineInfo -Stream $View
    if (!$Engine.ContainerCount) { throw [NotSupportedException]::new('The Burn bundle has no attached UX cabinet.') }
    $UX = $Engine.AttachedContainers[0]
    $Cabinet = New-BoundedReadStream -Stream $View -Offset $UX.Offset -Length $UX.Size -LeaveOpen
    $ManifestStream = Open-CabinetMemberStream -Stream $Cabinet -Name '0' -MaximumBytes $MaximumManifestBytes -MaximumDecodedBytes $MaximumCabinetDecodedBytes
    $Manifest = Read-InstallerXmlDocument -Stream $ManifestStream -MaximumBytes $MaximumManifestBytes -MaximumCharacters $MaximumManifestBytes
    $ManifestStream.Dispose(); $ManifestStream = $null
    $Cabinet.Dispose(); $Cabinet = $null
    $Mapping = Get-BurnExtractionManifestInfo -Manifest $Manifest -EngineInfo $Engine

    # IDs belong to the authored manifest. A repeated basename or CAB collision
    # suffix cannot select a payload or override its container relationship.
    $Payloads = @($Manifest.DocumentElement.ChildNodes | Where-Object { $_.LocalName -ceq 'Payload' -and $_.GetAttribute('Id') -ceq $PayloadId })
    if ($Payloads.Count -ne 1) { throw [IO.InvalidDataException]::new('The Burn payload ID is absent or ambiguous.') }
    $Payload = $Payloads[0]
    if ($Payload.GetAttribute('Packaging') -ine 'embedded') { throw [NotSupportedException]::new('The selected Burn payload is external; no bytes are acquired.') }
    if ($Mapping.DetachedContainerIds.Contains($ContainerId)) { throw [NotSupportedException]::new('The selected Burn container is detached; no bytes are acquired.') }
    $Slots = @($Mapping.ContainerByIndex.GetEnumerator() | Where-Object { $_.Value -ceq $ContainerId })
    if ($Slots.Count -ne 1) { throw [IO.InvalidDataException]::new('The Burn container ID is absent or ambiguous.') }
    $AuthoredContainer = $Payload.GetAttribute('Container')
    if (($AuthoredContainer -and $AuthoredContainer -cne $ContainerId) -or (!$AuthoredContainer -and $Mapping.ContainerByIndex.Count -ne 1)) {
      throw [IO.InvalidDataException]::new('The selected Burn payload does not belong to this container.')
    }
    $Container = $Engine.AttachedContainers[$Slots[0].Key]
    $SourceName = ConvertTo-BurnExtractionPath -Path $Payload.GetAttribute('SourcePath') -Description 'Burn payload source'
    $LogicalPath = ConvertTo-BurnExtractionPath -Path $Payload.GetAttribute('FilePath') -Description 'Burn payload path'
    $Cabinet = New-BoundedReadStream -Stream $View -Offset $Container.Offset -Length $Container.Size -LeaveOpen
    $Catalog = Get-CabinetPartialInfo -Stream $Cabinet -MaximumReadBytes $MaximumReadBytes
    if ($Catalog.Status -cne 'Complete') {
      # Preserve a nested reader's failure category. A bounded catalog read can
      # exceed its budget without making the source cabinet malformed.
      $Reason = $Catalog.Reason
      $Diagnostic = $Catalog.Diagnostic
    } else {
      $Entries = @($Catalog.Metadata.Entries | Where-Object { $_.FullName -ieq $SourceName })
      if ($Entries.Count -ne 1) { throw [IO.InvalidDataException]::new('The selected CAB source is absent or ambiguous.') }
      $Entry = $Entries[0]
      $SizeText = $Payload.GetAttribute('FileSize')
      if ($SizeText -and [long]$SizeText -ne $Entry.Length) { throw [IO.InvalidDataException]::new('The selected CAB member disagrees with the manifest size.') }
      $Selected = [pscustomobject][ordered]@{
        ContainerId = $ContainerId; PayloadId = $PayloadId; SourceName = $Entry.SourceName; FilePath = $LogicalPath
        CabinetOffset = $Offset + $Container.Offset; CabinetLength = $Container.Size
        Length = $Entry.Length; Acquisition = 'DecodedCabinetMember'
      }
      if (!$MaximumSpoolBytes) { throw [NotSupportedException]::new('The selected MSI requires explicit MaximumSpoolBytes permission.') }
      if ($Entry.Length -gt $MaximumSpoolBytes) { throw [Dumplings.InstallerInfrastructure.CabinetLimitException]::new('The selected MSI exceeds MaximumSpoolBytes.') }
      $Member = Open-CabinetMemberStream -Stream $Cabinet -Name $Entry.SourceName -MaximumBytes $MaximumSpoolBytes -MaximumDecodedBytes $MaximumCabinetDecodedBytes
      $MsiView = New-BoundedReadStream -Stream $Member -Offset 0 -Length $Member.Length -LeaveOpen -MaximumReadBytes $MaximumMsiReadBytes
      $Info = @(& $ReadMsi -Stream $MsiView -Offset 0L -Length $Member.Length -MaximumReadBytes $MaximumMsiReadBytes)
      if ($Info.Count -ne 1 -or $Info[0].Status -cnotin 'Complete', 'Incomplete' -or
        $Info[0].EvidenceOnly -isnot [bool] -or $Info[0].EvidenceOnly -cne $true -or
        $Info[0].WholeFileVerified -isnot [bool] -or $Info[0].WholeFileVerified -cne $false -or
        $Info[0].TransformsApplied -isnot [bool] -or $Info[0].TransformsApplied -cne $false -or
        ($Info[0].Status -ceq 'Complete' -and $null -eq $Info[0].Metadata) -or
        ($Info[0].Status -ceq 'Incomplete' -and $null -ne $Info[0].Metadata)) {
        throw [IO.InvalidDataException]::new('The MSI callback did not return atomic partial evidence.')
      }
      if ($Info[0].Status -ceq 'Complete') { $Metadata = [pscustomobject]@{ Msi = $Info[0] }; $Status = 'Complete' }
      else { $Reason = $Info[0].Reason; $Diagnostic = $Info[0].Diagnostic }
    }
  } catch [System.Management.Automation.PipelineStoppedException], [OperationCanceledException] { throw }
  catch {
    $Failure = $_.Exception.GetBaseException()
    $Reason = if ($Failure.GetType().FullName -cin 'Dumplings.InstallerInfrastructure.ReadBudgetExceededException', 'Dumplings.InstallerInfrastructure.CabinetLimitException') { 'LimitExceeded' }
    elseif ($Failure -is [NotSupportedException]) { 'Unsupported' }
    elseif ($Failure -is [IO.InvalidDataException] -or $Failure -is [IO.EndOfStreamException] -or $Failure -is [Xml.XmlException]) { 'Malformed' }
    else { 'ReadError' }
    $Diagnostic = $Failure.Message
  } finally {
    foreach ($Resource in $MsiView, $Member, $XmlReader, $ManifestStream, $Cabinet, $View) { if ($Resource) { $Resource.Dispose() } }
    if ($Source) { if ($OwnsStream) { $Source.Dispose() } elseif ($null -ne $Position) { $Source.Position = $Position } }
  }
  [pscustomobject][ordered]@{
    Status = $Status; Reason = $Reason; Diagnostic = $Diagnostic
    EvidenceScope = 'SelectedMsiBaseDatabase'; EvidenceOnly = $true; WholeFileVerified = $false
    SourceRange       = [pscustomobject]@{ Offset = $Offset; Length = $MemberLength }
    Selection         = $Selected
    RequestedFields   = [string[]]@('Msi')
    ObtainedFields    = [string[]]($Status -ceq 'Complete' ? @('Msi') : @())
    UnavailableFields = [string[]]($Status -ceq 'Complete' ? @() : @('Msi'))
    BytesRead         = $View ? $View.BytesRead : 0L
    MsiBytesRead      = $MsiView ? $MsiView.BytesRead : 0L
    Metadata          = $Metadata
  }
}

function Expand-BurnInstaller {
  <#
  .SYNOPSIS
    Extract embedded WiX Burn payloads using a WiX 7-style directory projection
  .DESCRIPTION
    Writes UX payloads beneath UX and attached payloads beneath their authored
    container IDs. External payloads and detached containers are reported but
    never downloaded. The installer is parsed and copied only as data.
  .PARAMETER Path
    Path to the Burn bundle executable. The path is resolved with PowerShell
    provider semantics before .NET opens it.
  .PARAMETER DestinationPath
    Output directory. A temporary directory is created when omitted.
  .PARAMETER Name
    Optional wildcard matching projected paths, source CAB paths, or leaf names.
    All embedded files are selected when omitted.
  .PARAMETER CollisionAction
    Behavior when a projected path already exists or another payload projects to
    the same path. Prompt asks only after a collision is detected.
  .PARAMETER MaximumExpandedBytes
    Maximum aggregate bytes written across all selected logical outputs.
  #>
  [CmdletBinding()]
  [OutputType([IO.FileInfo[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path,
    [string]$DestinationPath,
    [string]$Name = '*',
    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')][string]$CollisionAction = 'Prompt',
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumExpandedBytes = 17179869184
  )

  process {
    $Path = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
    if ([string]::IsNullOrWhiteSpace($DestinationPath)) { $DestinationPath = New-TempFolder }
    $DestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
    $TemporaryPath = New-TempFolder
    $BundleStream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $EngineInfo = Get-BurnEngineInfo -Stream $BundleStream
      if ($EngineInfo.ContainerCount -eq 0) { throw 'The Burn bundle has no embedded UX container.' }

      # The UX container must be decoded first because entry 0 owns the logical
      # mappings and physical AttachedIndex assignments for every later CAB.
      $CabinetPaths = [Collections.Generic.Dictionary[int, string]]::new()
      $UXCabinetPath = Join-Path $TemporaryPath 'container-00000000.cab'
      $null = Export-BurnContainerRange -Stream $BundleStream -Container $EngineInfo.AttachedContainers[0] -DestinationPath $UXCabinetPath
      $CabinetPaths.Add(0, $UXCabinetPath)
      $Manifest = Get-BurnManifest -StubPath $UXCabinetPath
      $ManifestInfo = Get-BurnExtractionManifestInfo -Manifest $Manifest -EngineInfo $EngineInfo

      $Catalog = [Collections.Generic.List[object]]::new()
      foreach ($Entry in (Get-BurnCabinetCatalog -Path $UXCabinetPath -RootPath 'UX' -Mapping $ManifestInfo.UXMappings `
            -ContainerIndex 0 -UX -MaximumEntries $Script:BURN_MAXIMUM_CABINET_ENTRIES)) {
        $Catalog.Add($Entry)
      }
      if ($Catalog.Count -gt $Script:BURN_MAXIMUM_CABINET_ENTRIES) { throw 'The Burn cabinet catalogs exceed the configured entry limit.' }
      for ($Index = 1; $Index -lt $EngineInfo.ContainerCount; $Index++) {
        $ContainerId = $ManifestInfo.ContainerByIndex[$Index]
        $CabinetPath = Join-Path $TemporaryPath ('container-{0:D8}.cab' -f $Index)
        $null = Export-BurnContainerRange -Stream $BundleStream -Container $EngineInfo.AttachedContainers[$Index] -DestinationPath $CabinetPath
        $CabinetPaths.Add($Index, $CabinetPath)
        $Mapping = $ManifestInfo.AttachedMappings.ContainsKey($ContainerId) ? $ManifestInfo.AttachedMappings[$ContainerId] : [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($Entry in (Get-BurnCabinetCatalog -Path $CabinetPath -RootPath $ContainerId -Mapping $Mapping `
              -ContainerIndex $Index -MaximumEntries $Script:BURN_MAXIMUM_CABINET_ENTRIES)) {
          $Catalog.Add($Entry)
        }
        if ($Catalog.Count -gt $Script:BURN_MAXIMUM_CABINET_ENTRIES) { throw 'The Burn cabinet catalogs exceed the configured entry limit.' }
      }

      # Match both the WiX-projected path and the opaque CAB source path. Leaf
      # matching remains available through Test-ExtractionPattern.
      $MatchingCatalog = [Collections.Generic.List[object]]::new()
      foreach ($Entry in $Catalog) {
        if ((Test-ExtractionPattern -Path $Entry.LogicalPath -Pattern $Name) -or
          (Test-ExtractionPattern -Path $Entry.SourcePath -Pattern $Name)) {
          $MatchingCatalog.Add($Entry)
        }
      }
      if ($MatchingCatalog.Count -eq 0) {
        $UnavailableMatch = @($ManifestInfo.UnavailablePaths | Where-Object { Test-ExtractionPattern -Path $_ -Pattern $Name })
        if ($UnavailableMatch.Count -gt 0) { throw "Burn selector '$Name' matches only external or detached payloads whose bytes are not embedded." }
        throw "No embedded Burn payload matches selector '$Name'."
      }

      # Resolve and reserve every destination before any CAB is decompressed so
      # duplicate manifest FilePath values use the same collision semantics as
      # pre-existing files.
      $ReservedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      $Selected = [Collections.Generic.List[object]]::new()
      [long]$TotalExpandedBytes = 0
      foreach ($Entry in $MatchingCatalog) {
        $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $Entry.LogicalPath `
          -CollisionAction $CollisionAction -ReservedPath $ReservedPaths
        if (-not $Target.ShouldWrite) { continue }
        if ($Entry.Length -gt $MaximumExpandedBytes - $TotalExpandedBytes) { throw 'The selected Burn payloads exceed the configured output limit.' }
        $TotalExpandedBytes += $Entry.Length
        $Selected.Add([pscustomobject][ordered]@{
            CabinetPath     = $Entry.CabinetPath
            ContainerIndex  = $Entry.ContainerIndex
            SourceName      = $Entry.SourceName
            DestinationPath = $Target.Path
            Length          = $Entry.Length
          })
      }

      # Decode each physical cabinet once. The shared helper deduplicates source
      # entries that project to several logical aliases.
      foreach ($ContainerIndex in @($Selected.ContainerIndex | Sort-Object -Unique)) {
        $ContainerSelection = @($Selected | Where-Object ContainerIndex -EQ $ContainerIndex)
        if ($ContainerSelection.Count -eq 0) { continue }
        $null = Export-CabinetSelection -Path $CabinetPaths[$ContainerIndex] -Selection $ContainerSelection `
          -MaximumEntries $Script:BURN_MAXIMUM_CABINET_ENTRIES -MaximumExpandedBytes $MaximumExpandedBytes
      }

      if ($ManifestInfo.ExternalPayloadCount -gt 0 -or $ManifestInfo.DetachedContainerCount -gt 0) {
        $Diagnostic = New-InstallerDiagnostic -Id 'Burn.Extraction.ExternalPayloadOmitted' -Source 'Burn' `
          -Message ('Burn extraction omitted {0} external payload(s) and {1} detached container(s) because their bytes are not embedded.' -f $ManifestInfo.ExternalPayloadCount, $ManifestInfo.DetachedContainerCount) `
          -Kind Unsupported -Areas Extraction -Evidence ([ordered]@{ ExternalPayloadCount = $ManifestInfo.ExternalPayloadCount; DetachedContainerCount = $ManifestInfo.DetachedContainerCount })
        Write-InstallerDiagnostics -Diagnostic @($Diagnostic) -Scenario Extraction
      }
      $Results = [Collections.Generic.List[IO.FileInfo]]::new($Selected.Count)
      foreach ($Item in $Selected) { $Results.Add((Get-Item -LiteralPath $Item.DestinationPath -Force)) }
      return $Results.ToArray()
    } finally {
      $BundleStream.Dispose()
      Remove-Item -LiteralPath $TemporaryPath -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}

function Get-BurnUXPayload {
  <#
  .SYNOPSIS
    Get cabinet-backed UX payloads from a WiX bundle.
  .PARAMETER Path
    Extract the UX cabinet from this WiX bundle. After consuming all returned
    entries and closing any open readers, remove the cabinet at Cabinet.FullName.
  .PARAMETER StubPath
    Use a caller-owned UX cabinet, which remains in place.
  .PARAMETER Name
    Logical payload name in the Burn manifest, such as BootstrapperApplicationData.xml.
  .OUTPUTS
    CabFileInfo objects with RealName. Their contents remain backed by the UX
    cabinet, which must stay available until the caller finishes reading them.
  #>
  [OutputType([Microsoft.Deployment.Compression.Cab.CabFileInfo])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'StubPath', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the extracted Burn stub CAB file')]
    [string]$StubPath,

    [Parameter(Position = 1, HelpMessage = 'The name of the UX payload to extract (e.g. BootstrapperApplicationData.xml)')]
    [string]$Name
  )

  process {
    $StubPath = switch ($PSCmdlet.ParameterSetName) {
      'Path' { Get-BurnStub -Path $Path }
      'StubPath' { (Test-Path -Path $StubPath) ? $StubPath : (throw "The specified Burn stub path '$StubPath' is invalid.") }
      default { throw 'Invalid parameter set.' }
    }
    # BurnManifest maps logical UX FilePath values to cabinet SourcePath entries; use that mapping
    # instead of searching cabinet names heuristically.
    $Manifest = Get-BurnManifest -StubPath $StubPath
    Import-CabinetDependency
    $Stub = [Microsoft.Deployment.Compression.Cab.CabInfo]::new($StubPath)

    $NamespaceManager = [System.Xml.XmlNamespaceManager]::new($Manifest.NameTable)
    $NamespaceManager.AddNamespace('burn', $Manifest.DocumentElement.NamespaceURI)
    if ($Name) {
      $UXPayloads = $Manifest.SelectSingleNode("/burn:BurnManifest/burn:UX/burn:Payload[@FilePath='${Name}']", $NamespaceManager)
      if (-not $UXPayloads) { throw "The UX Payload with the name '${Name}' could not be found." }
    } else {
      $UXPayloads = $Manifest.SelectNodes('/burn:BurnManifest/burn:UX/burn:Payload', $NamespaceManager)
      if (-not $UXPayloads) { throw 'No UX Payloads found in the manifest.' }
    }
    foreach ($UXPayload in $UXPayloads) {
      $UXFileInfo = $Stub.GetFiles($UXPayload.SourcePath)[0]
      Add-Member -InputObject $UXFileInfo -MemberType 'NoteProperty' -Name 'RealName' -Value $UXPayload.FilePath
      Write-Output -InputObject $UXFileInfo
    }
  }
}

function Get-BurnBootstrapperApplicationData {
  <#
  .SYNOPSIS
    Get the Burn BootstrapperApplicationData from a WiX bundle file
  .PARAMETER Path
    Extract a temporary UX cabinet from the bundle and remove it after reading.
  .PARAMETER StubPath
    Use a caller-owned UX cabinet, which remains in place.
  #>
  [OutputType([xml])]
  param (
    [Parameter(ParameterSetName = 'Path', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'StubPath', Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the extracted Burn stub CAB file')]
    [string]$StubPath
  )

  process {
    $OwnsStub = $PSCmdlet.ParameterSetName -eq 'Path'
    if ($OwnsStub) { $StubPath = Get-BurnStub -Path $Path }
    try {
      $Reader = (Get-BurnUXPayload -StubPath $StubPath -Name 'BootstrapperApplicationData.xml').OpenText()
      try {
        Read-BurnBoundedXmlDocument -Reader $Reader -MaximumCharacters 4MB
      } finally {
        $Reader.Close()
      }
    } finally {
      if ($OwnsStub) { Remove-Item -LiteralPath $StubPath -Force -ErrorAction SilentlyContinue }
    }
  }
}

function Convert-BurnMachineTypeToArchitecture {
  <#
  .SYNOPSIS
    Convert a PE machine type to a WinGet architecture name
  .PARAMETER MachineType
    The PE machine type value
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE machine type value')]
    [int]$MachineType
  )

  switch ($MachineType) {
    0x014C { 'x86' }
    0x8664 { 'x64' }
    0xAA64 { 'arm64' }
    0x01C4 { 'arm' }
    default { "unknown:0x$($MachineType.ToString('X4'))" }
  }
}

function Test-BurnArchitectureCondition {
  <#
  .SYNOPSIS
    Evaluate simple Burn architecture conditions for a Windows architecture
  .PARAMETER Condition
    The Burn condition text
  .PARAMETER Architecture
    The WinGet architecture to test
  #>
  [OutputType([bool])]
  param (
    [AllowNull()]
    [string]$Condition,

    [Parameter(Mandatory, HelpMessage = 'The WinGet architecture to test')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  if ([string]::IsNullOrWhiteSpace($Condition)) { return $true }

  $NativeMachine = switch ($Architecture) {
    'x86' { 332L }
    'x64' { 34404L }
    'arm64' { 43620L }
  }
  $IsVersionNT64 = $Architecture -in @('x64', 'arm64')

  # Tokenize strictly within Burn's supported architecture-condition subset.
  # Any token outside this grammar fails permissive ($true) without ever invoking script code.
  $Tokens = [Collections.Generic.List[hashtable]]::new()
  $Pos = 0
  $Len = $Condition.Length
  while ($Pos -lt $Len) {
    $Ch = $Condition[$Pos]
    if ([char]::IsWhiteSpace($Ch)) { $Pos++; continue }
    if ($Ch -eq '(') { $Tokens.Add(@{ Kind = 'LParen' }); $Pos++; continue }
    if ($Ch -eq ')') { $Tokens.Add(@{ Kind = 'RParen' }); $Pos++; continue }
    if ($Pos + 1 -lt $Len) {
      $Two = $Condition.Substring($Pos, 2)
      if ($Two -cin @('<>', '!=', '<=', '>=')) {
        $Tokens.Add(@{ Kind = 'Op'; Value = $Two })
        $Pos += 2
        continue
      }
    }
    if ($Ch -in @('=', '<', '>')) {
      $Tokens.Add(@{ Kind = 'Op'; Value = [string]$Ch })
      $Pos++
      continue
    }
    if ($Ch -ge '0' -and $Ch -le '9') {
      $Start = $Pos
      if ($Ch -eq '0' -and $Pos + 1 -lt $Len -and ($Condition[$Pos + 1] -eq 'x' -or $Condition[$Pos + 1] -eq 'X')) {
        $Pos += 2
        $HexStart = $Pos
        while ($Pos -lt $Len -and (($Condition[$Pos] -ge '0' -and $Condition[$Pos] -le '9') -or ($Condition[$Pos] -ge 'a' -and $Condition[$Pos] -le 'f') -or ($Condition[$Pos] -ge 'A' -and $Condition[$Pos] -le 'F'))) {
          $Pos++
        }
        if ($Pos -eq $HexStart) { return $true }
        [long]$ParsedHex = 0
        if (-not [long]::TryParse($Condition.Substring($HexStart, $Pos - $HexStart), [Globalization.NumberStyles]::AllowHexSpecifier, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedHex)) {
          return $true
        }
        $Tokens.Add(@{ Kind = 'Int'; Value = $ParsedHex })
        continue
      }
      while ($Pos -lt $Len -and $Condition[$Pos] -ge '0' -and $Condition[$Pos] -le '9') { $Pos++ }
      if ($Pos -lt $Len -and ($Condition[$Pos] -eq '.' -or [char]::IsLetter($Condition[$Pos]) -or $Condition[$Pos] -eq '_')) {
        return $true
      }
      [long]$ParsedInt = 0
      if (-not [long]::TryParse($Condition.Substring($Start, $Pos - $Start), [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedInt)) {
        return $true
      }
      $Tokens.Add(@{ Kind = 'Int'; Value = $ParsedInt })
      continue
    }
    if (($Ch -ge 'A' -and $Ch -le 'Z') -or ($Ch -ge 'a' -and $Ch -le 'z') -or $Ch -eq '_') {
      $Start = $Pos
      while ($Pos -lt $Len -and (($Condition[$Pos] -ge 'A' -and $Condition[$Pos] -le 'Z') -or ($Condition[$Pos] -ge 'a' -and $Condition[$Pos] -le 'z') -or ($Condition[$Pos] -ge '0' -and $Condition[$Pos] -le '9') -or $Condition[$Pos] -eq '_')) {
        $Pos++
      }
      $Word = $Condition.Substring($Start, $Pos - $Start)
      switch -Regex ($Word) {
        '^(?i)NOT$' { $Tokens.Add(@{ Kind = 'Not' }); break }
        '^(?i)AND$' { $Tokens.Add(@{ Kind = 'And' }); break }
        '^(?i)OR$' { $Tokens.Add(@{ Kind = 'Or' }); break }
        default { $Tokens.Add(@{ Kind = 'Ident'; Value = $Word }); break }
      }
      continue
    }
    return $true
  }
  if ($Tokens.Count -eq 0) { return $true }

  $State = @{
    Tokens   = $Tokens
    Index    = 0
    Depth    = 0
    MaxDepth = 64
    Valid    = $true
  }

  $ConvertToBool = {
    param([hashtable]$Val)
    if ($Val.Kind -ceq 'Bool') { return [bool]$Val.Value }
    if ($Val.Kind -ceq 'Int') { return ($Val.Value -ne 0L) }
    return $null
  }

  $ParseOr = $null
  $ParseAnd = $null
  $ParseNot = $null
  $ParseComparison = $null
  $ParsePrimary = $null

  $ParsePrimary = {
    if (-not $State.Valid -or $State.Index -ge $State.Tokens.Count) {
      $State.Valid = $false
      return @{ Kind = 'Unknown' }
    }
    $Tok = $State.Tokens[$State.Index]
    if ($Tok.Kind -ceq 'LParen') {
      if ($State.Depth -ge $State.MaxDepth) {
        $State.Valid = $false
        return @{ Kind = 'Unknown' }
      }
      $State.Depth++
      $State.Index++
      $Inner = & $ParseOr
      $State.Depth--
      if (-not $State.Valid -or $State.Index -ge $State.Tokens.Count -or $State.Tokens[$State.Index].Kind -cne 'RParen') {
        $State.Valid = $false
        return @{ Kind = 'Unknown' }
      }
      $State.Index++
      return $Inner
    }
    if ($Tok.Kind -ceq 'Int') {
      $State.Index++
      return @{ Kind = 'Int'; Value = [long]$Tok.Value }
    }
    if ($Tok.Kind -ceq 'Ident') {
      $State.Index++
      if ($Tok.Value -ieq 'VersionNT64') {
        return @{ Kind = 'Bool'; Value = $IsVersionNT64 }
      }
      if ($Tok.Value -ieq 'NativeMachine') {
        return @{ Kind = 'Int'; Value = $NativeMachine }
      }
      return @{ Kind = 'Unknown' }
    }
    $State.Valid = $false
    return @{ Kind = 'Unknown' }
  }

  $ParseComparison = {
    $Left = & $ParsePrimary
    if (-not $State.Valid) { return @{ Kind = 'Unknown' } }
    if ($State.Index -lt $State.Tokens.Count -and $State.Tokens[$State.Index].Kind -ceq 'Op') {
      $Op = $State.Tokens[$State.Index].Value
      $State.Index++
      $Right = & $ParsePrimary
      if (-not $State.Valid) { return @{ Kind = 'Unknown' } }
      if ($Left.Kind -ceq 'Int' -and $Right.Kind -ceq 'Int') {
        $CmpResult = switch ($Op) {
          '=' { $Left.Value -eq $Right.Value }
          '<>' { $Left.Value -ne $Right.Value }
          '!=' { $Left.Value -ne $Right.Value }
          '<' { $Left.Value -lt $Right.Value }
          '<=' { $Left.Value -le $Right.Value }
          '>' { $Left.Value -gt $Right.Value }
          '>=' { $Left.Value -ge $Right.Value }
          default { $null }
        }
        if ($null -ne $CmpResult) { return @{ Kind = 'Bool'; Value = [bool]$CmpResult } }
      }
      # VersionNT64 is modeled as presence only; comparisons against its unknown version stay unknown.
      return @{ Kind = 'Unknown' }
    }
    return $Left
  }

  $ParseNot = {
    if (-not $State.Valid) { return @{ Kind = 'Unknown' } }
    if ($State.Index -lt $State.Tokens.Count -and $State.Tokens[$State.Index].Kind -ceq 'Not') {
      if ($State.Depth -ge $State.MaxDepth) {
        $State.Valid = $false
        return @{ Kind = 'Unknown' }
      }
      $State.Depth++
      $State.Index++
      $Inner = & $ParseNot
      $State.Depth--
      if (-not $State.Valid) { return @{ Kind = 'Unknown' } }
      $InnerBool = & $ConvertToBool $Inner
      if ($null -eq $InnerBool) { return @{ Kind = 'Unknown' } }
      return @{ Kind = 'Bool'; Value = (-not $InnerBool) }
    }
    return (& $ParseComparison)
  }

  $ParseAnd = {
    $Left = & $ParseNot
    while ($State.Valid -and $State.Index -lt $State.Tokens.Count -and $State.Tokens[$State.Index].Kind -ceq 'And') {
      $State.Index++
      $Right = & $ParseNot
      if (-not $State.Valid) { return @{ Kind = 'Unknown' } }
      $LeftBool = & $ConvertToBool $Left
      $RightBool = & $ConvertToBool $Right
      if ($LeftBool -eq $false -or $RightBool -eq $false) {
        $Left = @{ Kind = 'Bool'; Value = $false }
      } elseif ($LeftBool -eq $true -and $RightBool -eq $true) {
        $Left = @{ Kind = 'Bool'; Value = $true }
      } else {
        $Left = @{ Kind = 'Unknown' }
      }
    }
    return $Left
  }

  $ParseOr = {
    $Left = & $ParseAnd
    while ($State.Valid -and $State.Index -lt $State.Tokens.Count -and $State.Tokens[$State.Index].Kind -ceq 'Or') {
      $State.Index++
      $Right = & $ParseAnd
      if (-not $State.Valid) { return @{ Kind = 'Unknown' } }
      $LeftBool = & $ConvertToBool $Left
      $RightBool = & $ConvertToBool $Right
      if ($LeftBool -eq $true -or $RightBool -eq $true) {
        $Left = @{ Kind = 'Bool'; Value = $true }
      } elseif ($LeftBool -eq $false -and $RightBool -eq $false) {
        $Left = @{ Kind = 'Bool'; Value = $false }
      } else {
        $Left = @{ Kind = 'Unknown' }
      }
    }
    return $Left
  }

  $Evaluated = & $ParseOr
  if (-not $State.Valid -or $State.Index -ne $Tokens.Count) { return $true }
  $FinalBool = & $ConvertToBool $Evaluated
  if ($null -eq $FinalBool) { return $true }
  return [bool]$FinalBool
}

function Get-BurnPackageArchitectureInfo {
  <#
  .SYNOPSIS
    Read supported and unsupported Windows architectures from Burn package conditions
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    $BurnInfo = Get-BurnEngineInfo -Path $Path
    $BootstrapperApplicationData = $null
    try {
      $BootstrapperApplicationData = Get-BurnBootstrapperApplicationData -Path $Path
    } catch {
      $BootstrapperApplicationData = $null
    }

    $PackageNodes = @()
    if ($BootstrapperApplicationData) {
      $PackageNodes = @($BootstrapperApplicationData.GetElementsByTagName('WixPackageProperties'))
    }

    # Exclude the synthetic Bundle row and evaluate only executable package types that can constrain
    # the host architecture.
    $RelevantPackageNodes = @($PackageNodes | Where-Object {
        $_.Package -ne 'Bundle' -and (
          -not $_.PackageType -or
          $_.PackageType -in @('Exe', 'Msi', 'Msp', 'Msu')
        )
      })

    $Supported = [System.Collections.Generic.List[string]]::new()
    foreach ($Architecture in @('x86', 'x64', 'arm64')) {
      if (-not $RelevantPackageNodes) {
        # If the package manifest is unavailable, fall back to the bundle PE
        # machine. This is weaker than package conditions but still useful for
        # native x64/arm64 bootstrapper stubs.
        $BundleArchitecture = Convert-BurnMachineTypeToArchitecture -MachineType $BurnInfo.MachineType
        if ($BundleArchitecture -eq 'x86' -or $Architecture -eq $BundleArchitecture -or ($BundleArchitecture -eq 'x64' -and $Architecture -eq 'arm64')) {
          $Supported.Add($Architecture)
        }
        continue
      }

      foreach ($Package in $RelevantPackageNodes) {
        if (Test-BurnArchitectureCondition -Condition $Package.InstallCondition -Architecture $Architecture) {
          if (-not $Supported.Contains($Architecture)) { $Supported.Add($Architecture) }
          break
        }
      }
    }

    if ($Supported.Count -eq 3) {
      # Conditions that omit architecture can appear universal. Corroborate with explicit payload
      # folder/name markers only when they consistently indicate one native family.
      $Manifest = Get-BurnManifest -Path $Path
      $ManifestText = $Manifest.OuterXml
      $HasX64Marker = $ManifestText -match '(?i)(ProgramFiles64Folder|System64Folder|\bx64\b|_x64\b|x64Setup|SetupX64|amd64)'
      $HasX86Marker = $ManifestText -match '(?i)(ProgramFilesFolder(?!64)|FilePath="[^"]*(\bx86\b|_x86\b|x86Setup|SetupX86)[^"]*")'
      $HasArm64Marker = $ManifestText -match '(?i)(\barm64\b|_arm64\b|arm64Setup|SetupArm64)'

      if ($HasX64Marker -and -not $HasX86Marker -and -not $HasArm64Marker) {
        $Supported = [System.Collections.Generic.List[string]]::new()
        $Supported.Add('x64')
        $Supported.Add('arm64')
      } elseif ($HasArm64Marker -and -not $HasX64Marker -and -not $HasX86Marker) {
        $Supported = [System.Collections.Generic.List[string]]::new()
        $Supported.Add('arm64')
      }
    }

    $SupportedArchitectures = @('x86', 'x64', 'arm64') | Where-Object { $Supported.Contains($_) }
    [PSCustomObject]@{
      BundleArchitecture       = Convert-BurnMachineTypeToArchitecture -MachineType $BurnInfo.MachineType
      SupportedArchitectures   = $SupportedArchitectures
      UnsupportedArchitectures = @('x86', 'x64', 'arm64') | Where-Object { $_ -notin $SupportedArchitectures }
      Packages                 = $RelevantPackageNodes
    }
  }
}

function Convert-BurnPerMachineToScope {
  <#
  .SYNOPSIS
    Convert Burn PerMachine metadata to a WinGet scope
  .PARAMETER PerMachine
    The Burn PerMachine value
  #>
  [OutputType([string])]
  param (
    [AllowNull()]
    [string]$PerMachine
  )

  switch -Regex ($PerMachine) {
    '^(?i)(yes|1|true)$' { return 'machine' }
    '^(?i)(no|0|false)$' { return 'user' }
    default { return $null }
  }
}

function Get-BurnScopeInfo {
  <#
  .SYNOPSIS
    Read static install scope metadata from a WiX Burn bundle
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    $BootstrapperApplicationData = $null
    try {
      $BootstrapperApplicationData = Get-BurnBootstrapperApplicationData -Path $Path
    } catch {
      $BootstrapperApplicationData = $null
    }
    $Manifest = Get-BurnManifest -Path $Path

    # BootstrapperApplicationData provides the authored BA view; fall back to the engine manifest's
    # Registration element when BA data is unavailable.
    $BundlePerMachine = $null
    if ($BootstrapperApplicationData) {
      $BundleProperties = @($BootstrapperApplicationData.GetElementsByTagName('WixBundleProperties') | Select-Object -First 1)
      if ($BundleProperties) { $BundlePerMachine = $BundleProperties[0].GetAttribute('PerMachine') }
    }
    if ([string]::IsNullOrWhiteSpace($BundlePerMachine)) {
      $Registration = @($Manifest.GetElementsByTagName('Registration') | Select-Object -First 1)
      if ($Registration) { $BundlePerMachine = $Registration[0].GetAttribute('PerMachine') }
    }

    $DefaultScope = Convert-BurnPerMachineToScope -PerMachine $BundlePerMachine
    # Non-permanent chain packages provide supporting scope evidence but do not replace the bundle's
    # registration scope.
    $PackageScopes = @(
      $Manifest.GetElementsByTagName('*') |
        Where-Object { $_.Name -match 'Package$' -and $_.GetAttribute('Permanent') -ne 'yes' -and $_.HasAttribute('PerMachine') } |
        ForEach-Object { Convert-BurnPerMachineToScope -PerMachine $_.GetAttribute('PerMachine') } |
        Where-Object { $_ } |
        Select-Object -Unique
    )

    $OverridableVariables = @()
    if ($BootstrapperApplicationData) {
      $OverridableVariables = @($BootstrapperApplicationData.GetElementsByTagName('WixStdbaOverridableVariable') | ForEach-Object { $_.GetAttribute('Name') } | Where-Object { $_ })
    }
    $VariableNames = @($Manifest.GetElementsByTagName('Variable') | ForEach-Object { $_.GetAttribute('Id') } | Where-Object { $_ })
    $PackageIds = @($Manifest.GetElementsByTagName('*') | Where-Object { $_.Name -match 'Package$' } | ForEach-Object { $_.GetAttribute('Id') } | Where-Object { $_ })

    # Python-style Burn bundles expose both all-users and just-for-me package
    # groups, and make InstallAllUsers overridable from the command line.
    $HasAllUsersPackage = [bool]($PackageIds | Where-Object { $_ -match '(?i)(^|_)AllUsers($|_)' })
    $HasJustForMePackage = [bool]($PackageIds | Where-Object { $_ -match '(?i)(^|_)JustForMe($|_)' })
    $HasInstallAllUsersVariable = $VariableNames -contains 'InstallAllUsers'
    $HasInstallAllUsersOverride = $OverridableVariables -contains 'InstallAllUsers'
    $SupportsDualScope = $HasAllUsersPackage -and $HasJustForMePackage -and $HasInstallAllUsersVariable -and $HasInstallAllUsersOverride

    $SupportedScopes = if ($SupportsDualScope) {
      @('user', 'machine')
    } elseif ($DefaultScope) {
      @($DefaultScope)
    } else {
      @()
    }

    $OverridableSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Name in $OverridableVariables) { $null = $OverridableSet.Add([string]$Name) }
    $VariableSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Name in $VariableNames) { $null = $VariableSet.Add([string]$Name) }
    $UserTargetDirVariable = if ($VariableSet.Contains('DefaultJustForMeTargetDir') -and $OverridableSet.Contains('DefaultJustForMeTargetDir')) { 'DefaultJustForMeTargetDir' } else { $null }
    $MachineTargetDirVariable = if ($VariableSet.Contains('DefaultAllUsersTargetDir') -and $OverridableSet.Contains('DefaultAllUsersTargetDir')) { 'DefaultAllUsersTargetDir' } else { $null }
    $OverridableScopeVariables = @($OverridableVariables | Where-Object { $_ -match '(?i)^(InstallAllUsers|InstallPerMachine|PerMachine|AllUsers)$' })
    $DualScopeVariable = if ($OverridableScopeVariables -contains 'InstallAllUsers') { 'InstallAllUsers' } elseif ($OverridableScopeVariables.Count -eq 1) { [string]$OverridableScopeVariables[0] } else { $null }

    [PSCustomObject]@{
      DefaultScope              = $DefaultScope
      SupportedScopes           = $SupportedScopes
      SupportsDualScope         = $SupportsDualScope
      BundlePerMachine          = $BundlePerMachine
      PackageScopes             = $PackageScopes
      ScopeVariables            = @($VariableNames | Where-Object { $_ -match '(?i)(InstallAllUsers|InstallPerMachine|PerMachine|AllUsers)' })
      OverridableScopeVariables = @($OverridableVariables | Where-Object { $_ -match '(?i)(InstallAllUsers|InstallPerMachine|PerMachine|AllUsers)' })
      DualScopeVariable         = $DualScopeVariable
      UserTargetDirVariable     = $UserTargetDirVariable
      MachineTargetDirVariable  = $MachineTargetDirVariable
    }
  }
}

function Read-ScopeFromBurn {
  <#
  .SYNOPSIS
    Read the default install scope from a WiX Burn bundle
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    (Get-BurnScopeInfo -Path $Path).DefaultScope
  }
}

function Read-SupportedScopesFromBurn {
  <#
  .SYNOPSIS
    Read install scopes supported by a WiX Burn bundle
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    (Get-BurnScopeInfo -Path $Path).SupportedScopes
  }
}

function Test-BurnDualScope {
  <#
  .SYNOPSIS
    Test whether a WiX Burn bundle statically exposes both user and machine scope
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    (Get-BurnScopeInfo -Path $Path).SupportsDualScope
  }
}

function Read-UnsupportedArchitecturesFromBurn {
  <#
  .SYNOPSIS
    Read Windows architectures that the Burn installer does not support
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    (Get-BurnPackageArchitectureInfo -Path $Path).UnsupportedArchitectures
  }
}

function Test-BurnUnsupportedArchitecture {
  <#
  .SYNOPSIS
    Test whether the Burn installer does not support a Windows architecture
  .PARAMETER Path
    The path to the WiX bundle file
  .PARAMETER Architecture
    The Windows architecture to test
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The Windows architecture to test')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  process {
    (Get-BurnPackageArchitectureInfo -Path $Path).UnsupportedArchitectures -contains $Architecture
  }
}

function Read-ProductCodeFromBurn {
  <#
  .SYNOPSIS
    Read the ProductCode property of the WiX bundle file
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    try {
      $BootstrapperApplicationData = Get-BurnBootstrapperApplicationData -Path $Path
      if ($BootstrapperApplicationData.BootstrapperApplicationData.WixBundleProperties.HasAttribute('Code')) {
        # WiX v6+
        Write-Output -InputObject $BootstrapperApplicationData.BootstrapperApplicationData.WixBundleProperties.Code
      } else {
        Write-Output -InputObject $BootstrapperApplicationData.BootstrapperApplicationData.WixBundleProperties.Id
      }
    } catch {
      $Manifest = Get-BurnManifest -Path $Path
      if ($Manifest.BurnManifest.Registration.HasAttribute('Code')) {
        # WiX v6+
        Write-Output -InputObject $Manifest.BurnManifest.Registration.Code
      } else {
        Write-Output -InputObject $Manifest.BurnManifest.Registration.Id
      }
    }
  }
}

function Read-UpgradeCodeFromBurn {
  <#
  .SYNOPSIS
    Read the UpgradeCode property of the WiX bundle file
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    try {
      $BootstrapperApplicationData = Get-BurnBootstrapperApplicationData -Path $Path
      Write-Output -InputObject $BootstrapperApplicationData.BootstrapperApplicationData.WixBundleProperties.UpgradeCode
    } catch {
      $Manifest = Get-BurnManifest -Path $Path
      if ($Manifest.BurnManifest.RelatedBundle.HasAttribute('Code')) {
        # WiX v6+
        Write-Output -InputObject $Manifest.BurnManifest.RelatedBundle.Code
      } else {
        Write-Output -InputObject $Manifest.BurnManifest.RelatedBundle.Id
      }
    }
  }
}

function Read-ProductNameFromBurn {
  <#
  .SYNOPSIS
    Read the ProductName property of the WiX bundle file
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    try {
      $BootstrapperApplicationData = Get-BurnBootstrapperApplicationData -Path $Path
      Write-Output -InputObject $BootstrapperApplicationData.BootstrapperApplicationData.WixBundleProperties.DisplayName
    } catch {
      $Manifest = Get-BurnManifest -Path $Path
      Write-Output -InputObject $Manifest.BurnManifest.Registration.Arp.DisplayName
    }
  }
}

function Get-BurnInfo {
  <#
  .SYNOPSIS
    Get static metadata from a WiX Burn bootstrapper bundle
  .DESCRIPTION
    Read the Burn manifest registration, ARP, and related-bundle elements and
    the bundle scope evidence in one pass, matching the metadata contract of
    the other installer-family parsers.
  .PARAMETER Path
    The path to the WiX bundle file
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the WiX bundle file')]
    [string]$Path
  )

  process {
    $null = Get-BurnEngineInfo -Path $Path
    $Manifest = Get-BurnManifest -Path $Path
    $Registration = @($Manifest.GetElementsByTagName('Registration') | Select-Object -First 1)
    if ($Registration.Count -eq 0) { throw 'The Burn manifest does not contain a Registration element' }
    $Registration = $Registration[0]
    $Arp = @($Registration.ChildNodes | Where-Object LocalName -EQ 'Arp' | Select-Object -First 1)
    $RelatedBundle = @($Manifest.GetElementsByTagName('RelatedBundle') | Select-Object -First 1)
    $ProductCode = $Registration.GetAttribute('Code')
    if ([string]::IsNullOrWhiteSpace($ProductCode)) { $ProductCode = $Registration.GetAttribute('Id') }
    $UpgradeCode = if ($RelatedBundle.Count -gt 0) {
      $Value = $RelatedBundle[0].GetAttribute('Code')
      [string]::IsNullOrWhiteSpace($Value) ? $RelatedBundle[0].GetAttribute('Id') : $Value
    } else { $null }
    $ScopeInfo = Get-BurnScopeInfo -Path $Path
    $HasArpElement = $Arp.Count -gt 0
    $ArpRegisterAttr = if ($HasArpElement) { [string]$Arp[0].GetAttribute('Register') } else { '' }
    $ArpDisableRemove = if ($HasArpElement) { [string]$Arp[0].GetAttribute('DisableRemove') } else { '' }
    $ArpDisableModify = if ($HasArpElement) { [string]$Arp[0].GetAttribute('DisableModify') } else { '' }
    $ArpSystemComponent = if ($HasArpElement) { [string]$Arp[0].GetAttribute('SystemComponent') } else { '' }
    $IsHiddenArp = (-not $HasArpElement) -or
      ($ArpRegisterAttr -ieq 'no' -or $ArpRegisterAttr -eq '0') -or
      ($ArpSystemComponent -ieq 'yes' -or $ArpSystemComponent -eq '1') -or
      (($ArpDisableRemove -ieq 'yes' -or $ArpDisableRemove -eq '1') -and ($ArpDisableModify -ieq 'yes' -or $ArpDisableModify -eq '1' -or $ArpDisableModify -ieq 'button'))
    $WritesArp = -not $IsHiddenArp

    $ResolvedDisplayName = $HasArpElement ? $Arp[0].GetAttribute('DisplayName') : $null
    if ([string]::IsNullOrWhiteSpace($ResolvedDisplayName)) { $ResolvedDisplayName = Read-ProductNameFromBurn -Path $Path }
    $ArpDisplayVersion = $HasArpElement ? $Arp[0].GetAttribute('DisplayVersion') : $null
    $DisplayVersionSource = 'Arp'
    $ResolvedDisplayVersion = $ArpDisplayVersion
    if ([string]::IsNullOrWhiteSpace($ResolvedDisplayVersion)) {
      $ResolvedDisplayVersion = Read-ProductVersionFromExe -Path $Path
      if (-not [string]::IsNullOrWhiteSpace($ResolvedDisplayVersion)) { $DisplayVersionSource = 'PEFallback' }
    }
    $ResolvedPublisher = $HasArpElement ? $Arp[0].GetAttribute('Publisher') : $null

    $BurnArpProfile = if ($WritesArp) {
      $BurnEntry = New-InstallerArpEntry `
        -ProductCode $ProductCode `
        -UpgradeCode $UpgradeCode `
        -DisplayName $ResolvedDisplayName `
        -DisplayVersion $ResolvedDisplayVersion `
        -DisplayVersionSource $DisplayVersionSource `
        -Publisher $ResolvedPublisher `
        -InstallerType 'burn' `
        -Scope $ScopeInfo.DefaultScope
      New-InstallerArpProfile -State 'Present' -IdentityMode 'Single' -OwnerKind 'Product' -Source 'Burn' -Entries @($BurnEntry)
    } else {
      New-InstallerArpProfile -State 'Hidden' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'Burn'
    }

    $Info = [pscustomobject][ordered]@{
      Path                         = (Get-Item -Path $Path -Force -ErrorAction Stop).FullName
      InstallerType                = 'burn'
      ProductCode                  = $ProductCode
      UpgradeCode                  = $UpgradeCode
      DisplayName                  = $ResolvedDisplayName
      DisplayVersion               = $ResolvedDisplayVersion
      Publisher                    = $ResolvedPublisher
      Scope                        = $ScopeInfo.DefaultScope
      DefaultInstallLocation       = $null
      WritesAppsAndFeaturesEntry   = $WritesArp
      AppsAndFeaturesProductCode   = $WritesArp ? $ProductCode : $null
      AppsAndFeaturesInstallerType = $WritesArp ? 'burn' : $null
      Diagnostics                  = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]@()) -Source 'Burn' -Kind Incomplete -Areas Metadata)
      UnresolvedFields             = [string[]]@()
      ArpProfile                   = $BurnArpProfile
      Family                       = 'Burn'
      SupportedScopes              = $ScopeInfo.SupportedScopes
      SupportsDualScope            = $ScopeInfo.SupportsDualScope
      UserScopeSwitch              = ($ScopeInfo.SupportsDualScope -and $ScopeInfo.DualScopeVariable) ? "$($ScopeInfo.DualScopeVariable)=0" : $null
      MachineScopeSwitch           = ($ScopeInfo.SupportsDualScope -and $ScopeInfo.DualScopeVariable) ? "$($ScopeInfo.DualScopeVariable)=1" : $null
      ScopeInstallLocationSwitches = if ($ScopeInfo.SupportsDualScope -and ($ScopeInfo.UserTargetDirVariable -or $ScopeInfo.MachineTargetDirVariable)) {
        [pscustomobject]@{
          User    = $ScopeInfo.UserTargetDirVariable ? "$($ScopeInfo.UserTargetDirVariable)=`"<INSTALLPATH>`"" : $null
          Machine = $ScopeInfo.MachineTargetDirVariable ? "$($ScopeInfo.MachineTargetDirVariable)=`"<INSTALLPATH>`"" : $null
        }
      } else { $null }
    }
    return $Info
  }
}

Export-ModuleMember -Function Get-BurnEngineInfo, Get-BurnStub, Get-BurnManifest, Get-BurnPartialMsiInfo, Expand-BurnInstaller, Get-BurnUXPayload, Get-BurnBootstrapperApplicationData, Get-BurnPackageArchitectureInfo, Get-BurnScopeInfo, Get-BurnInfo, Read-ScopeFromBurn, Read-SupportedScopesFromBurn, Test-BurnDualScope, Read-UnsupportedArchitecturesFromBurn, Test-BurnUnsupportedArchitecture, Read-ProductCodeFromBurn, Read-UpgradeCodeFromBurn, Read-ProductNameFromBurn
