# SPDX-License-Identifier: MIT
Import-Module (Join-Path $PSScriptRoot 'Runtime.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Binary.psm1') -Scope Local -ErrorAction Stop

function Read-PEFileBytes {
  <#
  .SYNOPSIS
    Read a bounded PE byte range and restore stream position
  #>
  [OutputType([byte[]])]
  param ([Parameter(Mandatory)][IO.Stream]$Stream, [Parameter(Mandatory)][long]$Offset, [Parameter(Mandatory)][int]$Count)
  return , (Read-BinaryBytes -Stream $Stream -Offset $Offset -Count $Count)
}

function Read-PEUInt16 {
  <#
  .SYNOPSIS
    Read a little-endian PE UInt16
  #>
  [OutputType([uint16])]
  param ([Parameter(Mandatory)][IO.Stream]$Stream, [Parameter(Mandatory)][long]$Offset)
  [uint16](Read-BinaryInteger -Stream $Stream -Offset $Offset -Size 2)
}

function Read-PEUInt32 {
  <#
  .SYNOPSIS
    Read a little-endian PE UInt32
  #>
  [OutputType([uint32])]
  param ([Parameter(Mandatory)][IO.Stream]$Stream, [Parameter(Mandatory)][long]$Offset)
  [uint32](Read-BinaryInteger -Stream $Stream -Offset $Offset -Size 4)
}

function Read-PEUInt64 {
  <#
  .SYNOPSIS
    Read a little-endian PE UInt64
  #>
  [OutputType([uint64])]
  param ([Parameter(Mandatory)][IO.Stream]$Stream, [Parameter(Mandatory)][long]$Offset)
  [uint64](Read-BinaryInteger -Stream $Stream -Offset $Offset -Size 8)
}

function Convert-PEVirtualAddressToFileOffset {
  <#
  .SYNOPSIS
    Convert a PE RVA to a file offset
  #>
  [OutputType([long])]
  param ([Parameter(Mandatory)][uint32]$Rva, [Parameter(Mandatory)][Collections.IEnumerable]$Sections)
  $HasFirstSection = $false
  [uint32]$FirstSectionRva = 0
  foreach ($Section in $Sections) {
    $Start = [uint32]$Section.VirtualAddress
    if (-not $HasFirstSection -or $Start -lt $FirstSectionRva) {
      $FirstSectionRva = $Start
      $HasFirstSection = $true
    }
    $Length = [Math]::Max([uint32]$Section.VirtualSize, [uint32]$Section.RawSize)
    if ($Rva -ge $Start -and $Rva -lt $Start + $Length) { return [long]$Section.RawOffset + ($Rva - $Start) }
  }
  if ($Rva -ne 0 -and $HasFirstSection -and $Rva -lt $FirstSectionRva) { return [long]$Rva }
  return -1L
}

function Get-PEMachineName {
  <#
  .SYNOPSIS
    Convert IMAGE_FILE_HEADER.Machine to a readable name
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][uint16]$Machine)
  switch ($Machine) {
    0x014C { 'I386' }; 0x0200 { 'IA64' }; 0x01C0 { 'ARM' }; 0x01C2 { 'Thumb' }; 0x01C4 { 'ARMNT' }
    0x8664 { 'AMD64' }; 0xAA64 { 'ARM64' }; default { "Unknown(0x$($Machine.ToString('X4')))" }
  }
}

function Get-PESubsystemName {
  <#
  .SYNOPSIS
    Convert a PE subsystem value to a readable name
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][uint16]$Subsystem)
  switch ($Subsystem) {
    0 { 'Unknown' }; 1 { 'Native' }; 2 { 'WindowsGui' }; 3 { 'WindowsCui' }; 5 { 'Os2Cui' }; 7 { 'PosixCui' }
    8 { 'NativeWindows' }; 9 { 'WindowsCeGui' }; 10 { 'EfiApplication' }; 11 { 'EfiBootServiceDriver' }
    12 { 'EfiRuntimeDriver' }; 13 { 'EfiRom' }; 14 { 'Xbox' }; 16 { 'WindowsBootApplication' }
    17 { 'XboxCodeCatalog' }; default { "Unknown(0x$($Subsystem.ToString('X4')))" }
  }
}

function Open-PEReaderInput {
  <#
  .SYNOPSIS
    Normalize path and caller-owned stream inputs
  #>
  param ([string]$Path, [IO.Stream]$Stream)
  if ($Stream) { return [pscustomobject]@{ Stream = $Stream; Path = $null; OwnsStream = $false } }
  $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  [pscustomobject]@{
    Stream     = [IO.File]::Open($File.FullName, 'Open', 'Read', 'ReadWrite')
    Path       = $File.FullName
    OwnsStream = $true
  }
}

function ConvertFrom-PEReaderLayout {
  <#
  .SYNOPSIS
    Convert native PEReader data to the stable PowerShell contract
  #>
  param ([Parameter(Mandatory)]$NativeLayout)
  $Directories = [ordered]@{}
  foreach ($Pair in $NativeLayout.DataDirectories.GetEnumerator() | Sort-Object { $_.Value.Index }) {
    $Value = $Pair.Value
    $Directories[$Pair.Key] = [pscustomobject]@{ Index = $Value.Index; Name = $Value.Name; Rva = [uint32]$Value.Rva; Size = [uint32]$Value.Size; Offset = [long]$Value.Offset }
  }
  $Sections = @($NativeLayout.Sections | ForEach-Object {
      [pscustomobject]@{ Name = $_.Name; VirtualAddress = [uint32]$_.VirtualAddress; VirtualSize = [uint32]$_.VirtualSize; RawOffset = [uint32]$_.RawOffset; RawSize = [uint32]$_.RawSize; Characteristics = [uint32]$_.Characteristics }
    })
  [pscustomobject]@{
    PeOffset = [long]$NativeLayout.PeOffset; Machine = [uint16]$NativeLayout.Machine; MachineName = Get-PEMachineName $NativeLayout.Machine
    Characteristics = [uint16]$NativeLayout.Characteristics; OptionalHeaderMagic = [uint16]$NativeLayout.OptionalHeaderMagic
    OptionalHeaderFormat = $NativeLayout.OptionalHeaderFormat; OptionalHeaderSize = [int]$NativeLayout.OptionalHeaderSize
    Subsystem = [uint16]$NativeLayout.Subsystem; SubsystemName = Get-PESubsystemName $NativeLayout.Subsystem
    ImageBase = [uint64]$NativeLayout.ImageBase; SizeOfHeaders = [uint32]$NativeLayout.SizeOfHeaders
    DataDirectories = $Directories; Sections = $Sections; ResourceRva = [uint32]$NativeLayout.ResourceRva
    ResourceSize = [uint32]$NativeLayout.ResourceSize; ResourceOffset = [long]$NativeLayout.ResourceOffset; NativeLayout = $NativeLayout
  }
}

function Get-PELayout {
  <#
  .SYNOPSIS
    Read PE layout from a path or caller-owned stream
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream
  )
  process {
    Import-InstallerInfrastructure
    $ReaderInput = Open-PEReaderInput -Path $Path -Stream $Stream
    try {
      $NativeLayout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($ReaderInput.Stream, $true)
      if ($NativeLayout) { ConvertFrom-PEReaderLayout -NativeLayout $NativeLayout }
    } finally { if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() } }
  }
}

function Get-PESubsystemInfo {
  <#
  .SYNOPSIS
    Read the Windows execution subsystem from a PE file
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path)
  process {
    $File = Get-Item -LiteralPath $Path -Force
    $Layout = Get-PELayout -Path $File.FullName
    if (-not $Layout) { throw "The file is not a supported PE image: $($File.FullName)" }
    [pscustomobject]@{ Path = $File.FullName; Subsystem = $Layout.Subsystem; Name = $Layout.SubsystemName; IsGui = $Layout.Subsystem -eq 2; IsConsole = $Layout.Subsystem -in 3, 5, 7; IsWindowsPE = $Layout.Subsystem -in 2, 3 }
  }
}

function Get-PEOverlayOffset {
  <#
  .SYNOPSIS
    Get the offset immediately after the last PE section
  #>
  [OutputType([long])]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream
  )
  $Layout = if ($PSCmdlet.ParameterSetName -eq 'Path') { Get-PELayout -Path $Path } else { Get-PELayout -Stream $Stream }
  if (-not $Layout) { return 0L }
  $End = 0L
  foreach ($Section in $Layout.Sections) { $End = [Math]::Max($End, [long]$Section.RawOffset + [long]$Section.RawSize) }
  return $End
}

function Get-PEResourceInfo {
  <#
  .SYNOPSIS
    Enumerate bounded PE leaf resources from a path or stream
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(ParameterSetName = 'Stream')][psobject]$Layout,
    [ValidateRange(1, 100000)][int]$MaximumResources = [int](Get-InstallerToolkitLimits).PeMaximumResources
  )
  process {
    Import-InstallerInfrastructure
    $ReaderInput = Open-PEReaderInput -Path $Path -Stream $Stream
    try {
      $NativeLayout = if ($Layout) {
        if (-not $Layout.NativeLayout) { throw 'The supplied PE layout does not contain native layout evidence.' }
        $Layout.NativeLayout
      } else { [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($ReaderInput.Stream, $true) }
      if (-not $NativeLayout) { return }
      foreach ($Resource in [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($ReaderInput.Stream, $NativeLayout, $MaximumResources, $true)) {
        [pscustomobject]@{
          Path = $ReaderInput.Path; SourceStream = if ($ReaderInput.OwnsStream) { $null } else { $ReaderInput.Stream }
          TypeName = $Resource.TypeName; TypeId = $Resource.TypeId; Name = $Resource.Name; Id = $Resource.Id
          LanguageId = $Resource.LanguageId; CodePage = [uint32]$Resource.CodePage; Offset = [long]$Resource.Offset; Size = [long]$Resource.Size
        }
      }
    } finally { if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() } }
  }
}

function Get-PEManagedResourceInfo {
  <#
  .SYNOPSIS
    Enumerate embedded CLR manifest resources without loading the assembly
  .DESCRIPTION
    Reads the CLR ManifestResource metadata table and maps each embedded
    resource into the PE's length-prefixed managed resource blob. Resources
    implemented by another assembly or file are ignored because their bytes
    are not present in this PE image.
  .PARAMETER Path
    Path to the managed PE. The function opens and closes the file itself.
  .PARAMETER Stream
    Caller-owned, readable, seekable PE stream. Its position is restored.
  .PARAMETER Layout
    Optional PE layout already parsed from Stream.
  .PARAMETER Name
    Case-insensitive wildcard patterns selecting resource names.
  .PARAMETER MaximumResources
    Maximum ManifestResource rows accepted from the metadata table.
  .PARAMETER MaximumResourceBytes
    Maximum declared size accepted for one selected resource.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(ParameterSetName = 'Stream')][psobject]$Layout,
    [string[]]$Name = @('*'),
    [ValidateRange(1, 100000)][int]$MaximumResources = [int](Get-InstallerToolkitLimits).PeMaximumResources,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumResourceBytes = 1073741824
  )
  process {
    if ($null -eq $Name -or $Name.Count -eq 0) { return }
    Import-InstallerInfrastructure
    $ReaderInput = Open-PEReaderInput -Path $Path -Stream $Stream
    if (-not $ReaderInput.Stream.CanRead -or -not $ReaderInput.Stream.CanSeek) {
      if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() }
      throw 'CLR manifest-resource parsing requires a readable, seekable PE stream.'
    }

    try {
      $NativeLayout = if ($Layout -and $Layout.NativeLayout) { $Layout.NativeLayout } else { $null }
      $MatchAll = $Name.Count -eq 1 -and $Name[0] -ceq '*'
      $SimpleWildcards = $null
      $NameFilter = $null
      if (-not $MatchAll) {
        $HasComplexPattern = $false
        foreach ($PatternText in $Name) {
          if ($null -ne $PatternText -and ($PatternText.Contains('[') -or $PatternText.Contains('`'))) {
            $HasComplexPattern = $true
            break
          }
        }
        if ($HasComplexPattern) {
          $Patterns = @($Name | ForEach-Object { [WildcardPattern]::new($_, [Management.Automation.WildcardOptions]::IgnoreCase) })
          $NameFilter = [Func[string, bool]] {
            param ([string]$ResourceName)
            foreach ($Pattern in $Patterns) {
              if ($Pattern.IsMatch($ResourceName)) { return $true }
            }
            return $false
          }
        } else {
          $SimpleWildcards = [string[]]$Name
        }
      }
      $ManagedResources = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadManagedResources(
        $ReaderInput.Stream, $NativeLayout, $MaximumResources, $MaximumResourceBytes, $true, $SimpleWildcards, $NameFilter)
      if (-not $ManagedResources.Length) { return }
      foreach ($Resource in $ManagedResources) {
        [pscustomobject]@{
          Path                    = $ReaderInput.Path
          SourceStream            = if ($ReaderInput.OwnsStream) { $null } else { $ReaderInput.Stream }
          TypeName                = 'CLR ManifestResource'
          Name                    = $Resource.Name
          Attributes              = $Resource.Attributes
          Offset                  = [long]$Resource.Offset
          Size                    = [long]$Resource.Size
          ResourceDirectoryOffset = [long]$Resource.ResourceDirectoryOffset
          RelativeOffset          = [long]$Resource.RelativeOffset
        }
      }
    } finally {
      if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() }
    }
  }
}

function Read-PEResourceData {
  <#
  .SYNOPSIS
    Read one bounded PE resource
  #>
  [OutputType([byte[]])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][psobject]$Resource, [ValidateRange(1, 1073741824)][long]$MaximumBytes = [long](Get-InstallerToolkitLimits).PeMaximumResourceBytes)
  process {
    if ($Resource.Size -lt 0 -or $Resource.Size -gt $MaximumBytes -or $Resource.Size -gt [int]::MaxValue) { throw "The PE resource exceeds the $MaximumBytes-byte read limit." }
    if ($Resource.SourceStream) { return , (Read-BinaryBytes -Stream $Resource.SourceStream -Offset $Resource.Offset -Count ([int]$Resource.Size)) }
    $Stream = [IO.File]::Open($Resource.Path, 'Open', 'Read', 'ReadWrite')
    try { return , (Read-BinaryBytes -Stream $Stream -Offset $Resource.Offset -Count ([int]$Resource.Size)) } finally { $Stream.Dispose() }
  }
}

function Export-PEResourceData {
  <#
  .SYNOPSIS
    Export one bounded PE resource without buffering it
  #>
  [OutputType([IO.FileInfo])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory)][psobject]$Resource,
    [Parameter(Mandatory)][string]$DestinationPath,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumBytes = 1073741824,
    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')][string]$CollisionAction = 'Rename'
  )
  process {
    if ($Resource.Size -gt $MaximumBytes) { throw "The PE resource exceeds the $MaximumBytes-byte output limit." }
    $ResolvedDestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
    $Parent = [IO.Path]::GetDirectoryName($ResolvedDestinationPath)
    $Target = Resolve-InstallerExtractionTarget -DestinationPath $Parent -RelativePath ([IO.Path]::GetFileName($ResolvedDestinationPath)) -CollisionAction $CollisionAction
    if (-not $Target.ShouldWrite) { return $null }
    $ResolvedDestinationPath = $Target.Path
    $Parent = [IO.Path]::GetDirectoryName($ResolvedDestinationPath); if ($Parent) { $null = New-Item $Parent -ItemType Directory -Force }
    $Output = [IO.File]::Open($ResolvedDestinationPath, 'Create', 'Write', 'None')
    $InputStream = if ($Resource.SourceStream) { $Resource.SourceStream } else { [IO.File]::Open((Resolve-InstallerFileSystemPath -Path $Resource.Path -PathType Leaf), 'Open', 'Read', 'ReadWrite') }
    try { Copy-BinaryStreamRange -Source $InputStream -Destination $Output -Offset $Resource.Offset -Length $Resource.Size }
    finally { $Output.Dispose(); if (-not $Resource.SourceStream) { $InputStream.Dispose() } }
    Get-Item -LiteralPath $ResolvedDestinationPath -Force
  }
}

function Get-PERequestedExecutionLevel {
  <#
  .SYNOPSIS
    Read requestedExecutionLevel from the PE manifest resource
  #>
  [OutputType([string])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path)
  process {
    Import-InstallerInfrastructure
    $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $Stream = [IO.File]::Open($File.FullName, 'Open', 'Read', 'ReadWrite')
    try {
      $NativeLayout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($Stream, $true)
      if (-not $NativeLayout) { return $null }
      $Manifest = [Dumplings.InstallerInfrastructure.PEImageReader]::FindFirstResourceById($Stream, $NativeLayout, 24, 1, 10000, $true)
      if (-not $Manifest) { return $null }
      [Dumplings.InstallerInfrastructure.PEImageReader]::ReadManifestExecutionLevel($Stream, $Manifest, 1048576, $true)
    } finally { $Stream.Dispose() }
  }
}

function Read-PEManifestExecutionLevel {
  <#
  .SYNOPSIS
    Decode the execution level from an already selected, bounded manifest resource.
  .PARAMETER Resource
    Borrowed resource descriptor. The owning PE stream remains open.
  #>
  param ([AllowNull()][psobject]$Resource)
  if (-not $Resource -or $Resource.Size -gt 1048576) { return $null }
  Import-InstallerInfrastructure
  if ($Resource.SourceStream) {
    $NativeRes = [Dumplings.InstallerInfrastructure.PeResourceData]@{ Offset = [long]$Resource.Offset; Size = [long]$Resource.Size }
    return [Dumplings.InstallerInfrastructure.PEImageReader]::ReadManifestExecutionLevel($Resource.SourceStream, $NativeRes, 1048576, $true)
  }
  $Bytes = Read-PEResourceData -Resource $Resource -MaximumBytes 1048576
  [Dumplings.InstallerInfrastructure.PEImageReader]::ParseManifestExecutionLevel($Bytes)
}

function Read-PEVersionResourceBlock {
  <#
  .SYNOPSIS
    Parse one bounded VS_VERSIONINFO resource block
  #>
  param ([Parameter(Mandatory)][byte[]]$Bytes, [Parameter(Mandatory)][int]$Offset, [Parameter(Mandatory)][int]$Limit, [ValidateRange(0, 32)][int]$Depth = 0)
  if ($Depth -ge 32 -or $Offset -lt 0 -or $Offset + 6 -gt $Limit -or $Limit -gt $Bytes.Length) { throw [IO.InvalidDataException]::new('The PE version resource block is outside the bounded data.') }
  $Length = [BitConverter]::ToUInt16($Bytes, $Offset); $ValueLength = [BitConverter]::ToUInt16($Bytes, $Offset + 2); $Type = [BitConverter]::ToUInt16($Bytes, $Offset + 4)
  if ($Length -lt 8 -or $Offset + $Length -gt $Limit) { throw [IO.InvalidDataException]::new('The PE version resource contains an invalid block length.') }
  $BlockEnd = $Offset + $Length; $KeyOffset = $Offset + 6; $KeyEnd = $KeyOffset
  while ($KeyEnd + 1 -lt $BlockEnd -and ($Bytes[$KeyEnd] -ne 0 -or $Bytes[$KeyEnd + 1] -ne 0)) { $KeyEnd += 2 }
  if ($KeyEnd + 1 -ge $BlockEnd) { throw [IO.InvalidDataException]::new('The PE version resource has an unterminated key.') }
  $Key = [Text.Encoding]::Unicode.GetString($Bytes, $KeyOffset, $KeyEnd - $KeyOffset); $ValueOffset = ($KeyEnd + 5) -band -4
  $ValueByteLength = if ($Type -eq 1) { [int]$ValueLength * 2 } else { [int]$ValueLength }
  # Alignment padding is unnecessary when the record has no value or children.
  if ($ValueByteLength -eq 0 -and $ValueOffset -gt $BlockEnd) { $ValueOffset = $BlockEnd }
  $UsedTerminatedValue = $false
  if ($ValueOffset + $ValueByteLength -gt $BlockEnd) {
    # Some resource writers overstate a text leaf's value length. Accept it
    # only when a UTF-16 terminator and at most three zero padding bytes fit
    # inside its own record. Never borrow bytes from the following sibling.
    $Terminator = $ValueOffset
    if ($Type -eq 1) {
      while ($Terminator + 1 -lt $BlockEnd -and ($Bytes[$Terminator] -ne 0 -or $Bytes[$Terminator + 1] -ne 0)) { $Terminator += 2 }
    }
    $PaddingStart = $Terminator + 2
    $PaddingValid = $Type -eq 1 -and $PaddingStart -le $BlockEnd -and $BlockEnd - $PaddingStart -le 3
    for ($Padding = $PaddingStart; $PaddingValid -and $Padding -lt $BlockEnd; $Padding++) { if ($Bytes[$Padding] -ne 0) { $PaddingValid = $false } }
    if (!$PaddingValid) { throw [IO.InvalidDataException]::new('The PE version resource value is truncated.') }
    $ValueByteLength = $PaddingStart - $ValueOffset
    $UsedTerminatedValue = $true
  }
  $Value = if ($Type -eq 1 -and $ValueByteLength -gt 0) { [Text.Encoding]::Unicode.GetString($Bytes, $ValueOffset, $ValueByteLength).TrimEnd([char]0) } else { $null }
  $Children = [Collections.Generic.List[object]]::new(); $ChildOffset = ($ValueOffset + $ValueByteLength + 3) -band -4
  while ($ChildOffset + 6 -le $BlockEnd) {
    $ChildLength = [BitConverter]::ToUInt16($Bytes, $ChildOffset); if ($ChildLength -eq 0) { break }
    $Child = Read-PEVersionResourceBlock -Bytes $Bytes -Offset $ChildOffset -Limit $BlockEnd -Depth ($Depth + 1); $Children.Add($Child)
    $ChildOffset = ($ChildOffset + $Child.Length + 3) -band -4
  }
  [pscustomobject]@{ Key = $Key; Type = [uint16]$Type; ValueLength = [uint16]$ValueLength; Value = $Value; Offset = $Offset; Length = [uint16]$Length; Children = $Children.ToArray(); UsedTerminatedValue = $UsedTerminatedValue }
}

function Get-PEVersionStringTable {
  <#
  .SYNOPSIS
    Read named strings from PE version resources.
  .PARAMETER Path
    Path to the PE image. The function opens and closes the file itself.
  .PARAMETER Stream
    Caller-owned, readable, seekable PE stream. Its position is restored by the
    shared PE resource reader.
  .PARAMETER Layout
    Optional PE layout already parsed from Stream. Supplying it avoids parsing
    the PE headers again.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(ParameterSetName = 'Stream')][psobject]$Layout
  )
  process {
    Import-InstallerInfrastructure
    $ReaderInput = Open-PEReaderInput -Path $Path -Stream $Stream
    try {
      $NativeLayout = if ($Layout) {
        if (-not $Layout.NativeLayout) { throw 'The supplied PE layout does not contain native layout evidence.' }
        $Layout.NativeLayout
      } else { [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($ReaderInput.Stream, $true) }
      if (-not $NativeLayout) { return [pscustomobject]@{} }
      $NativeResources = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($ReaderInput.Stream, $NativeLayout, 10000, $true)
      $Parsed = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadVersionStrings($ReaderInput.Stream, $NativeResources, 16777216, $true)
      $Strings = [ordered]@{}
      foreach ($Entry in $Parsed.Entries) { $Strings[$Entry.Key] = $Entry.Value }
      [pscustomobject]$Strings
    } finally { if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() } }
  }
}

function ConvertFrom-PEVersionResourceCatalog {
  <#
  .SYNOPSIS
    Project version strings from a previously enumerated PE resource catalog.
  .PARAMETER Resource
    Borrowed descriptors whose source streams stay owned by the caller.
  .PARAMETER MaximumResourceBytes
    Maximum bytes accepted before allocating one selected version resource.
  .PARAMETER Notice
    Optional caller-owned collection receiving noncanonical string-length evidence.
  #>
  param (
    [AllowEmptyCollection()][object[]]$Resource,
    [long]$MaximumResourceBytes = 16777216,
    [Collections.Generic.List[object]]$Notice
  )
  Import-InstallerInfrastructure
  $Strings = [ordered]@{}
  foreach ($Item in $Resource) {
    if ($null -eq $Item -or $Item.TypeId -ne 16) { continue }
    $Bytes = Read-PEResourceData -Resource $Item -MaximumBytes $MaximumResourceBytes
    $Parsed = [Dumplings.InstallerInfrastructure.PEImageReader]::ParseVersionResourceBytes($Bytes, [long]$Item.Offset)
    if ($null -ne $Notice) {
      foreach ($N in $Parsed.Notices) {
        $Notice.Add([pscustomobject]@{ Id = $N.Id; Key = $N.Key; ResourceOffset = $N.ResourceOffset; BlockOffset = $N.BlockOffset; DeclaredValueLength = $N.DeclaredValueLength })
      }
    }
    foreach ($Entry in $Parsed.Entries) {
      if (-not $Strings.Contains($Entry.Key)) { $Strings[$Entry.Key] = $Entry.Value }
    }
  }
  [pscustomobject]$Strings
}

function Get-PEPartialInfo {
  <#
  .SYNOPSIS
    Inspect selected PE metadata through bounded local or remote reads.
  .DESCRIPTION
    Returns detached evidence for the requested metadata only. It never scans
    the overlay, downloads a fallback, executes code, or verifies a whole-file
    hash or signature. A failure returns no partial metadata. Version resources
    may describe a bootstrapper rather than its installed application.
  .PARAMETER Path
    Filesystem PE path. The function owns the opened file.
  .PARAMETER Stream
    Caller-owned readable, seekable source, including an HTTP range stream.
    Position is restored on success and failure; the stream stays open.
  .PARAMETER Offset
    Absolute start of the PE member within the supplied source.
  .PARAMETER Length
    Member length in bytes. Omit to use the source remainder after Offset.
  .PARAMETER Field
    Metadata to obtain. Only Layout avoids resource-directory reads.
  .PARAMETER MaximumReadBytes
    Cumulative logical source bytes, including rereads. Separately configure
    the range transport's byte, request and elapsed-time limits.
  .PARAMETER MaximumResources
    Maximum leaf resources accepted by the catalog reader.
  .PARAMETER MaximumResourceBytes
    Maximum selected version or application-manifest resource allocation.
  .OUTPUTS
    An evidence envelope with Status, Reason, Diagnostic, Metadata, requested
    and obtained fields, logical BytesRead, and explicit non-integrity scope.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateScript({ $_ -in @('Layout', 'ResourceCatalog', 'VersionStrings', 'ExecutionLevel') }, ErrorMessage = "Field '{0}' must be one of: Layout, ResourceCatalog, VersionStrings, ExecutionLevel.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Fields = [ordered]@{
          Layout          = 'PE headers, machine architecture, subsystem, sections, and overlay geometry'
          ResourceCatalog = 'PE resource directory tree (types, names, languages, sizes)'
          VersionStrings  = 'VS_VERSIONINFO string table (FileVersion, ProductName, CompanyName, etc.)'
          ExecutionLevel  = 'Embedded UAC manifest requestedExecutionLevel and uiAccess'
        }
        foreach ($Key in $Fields.Keys) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
            [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Fields[$Key])
          }
        }
      })]
    [string[]]$Field = @('Layout', 'VersionStrings', 'ExecutionLevel'),
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = [long](Get-InstallerToolkitLimits).PePartialMaximumReadBytes,
    [ValidateRange(1, 100000)][int]$MaximumResources = [int](Get-InstallerToolkitLimits).PeMaximumResources,
    [ValidateRange(1, 16777216)][long]$MaximumResourceBytes = [long](Get-InstallerToolkitLimits).PePartialMaximumReadBytes
  )
  $Requested = @('Layout', 'ResourceCatalog', 'VersionStrings', 'ExecutionLevel').Where({ $Field -contains $_ })
  if (!$Requested.Count) { throw 'Select at least one PE metadata field.' }
  $ReaderInput = $View = $null
  $OriginalPosition = $null
  $Metadata = $null
  $MemberLength = $null
  $Notices = [Collections.Generic.List[object]]::new()
  $Status = 'Incomplete'
  $Reason = $Diagnostic = $null
  try {
    Import-InstallerInfrastructure
    $ReaderInput = Open-PEReaderInput -Path $Path -Stream $Stream
    $OriginalPosition = $ReaderInput.Stream.Position
    $MemberLength = $PSBoundParameters.ContainsKey('Length') ? $Length : $ReaderInput.Stream.Length - $Offset
    $View = New-BoundedReadStream -Stream $ReaderInput.Stream -Offset $Offset -Length $MemberLength -LeaveOpen -MaximumReadBytes $MaximumReadBytes
    $NativeLayout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($View, $true)
    if (!$NativeLayout) { throw [IO.InvalidDataException]::new('The member does not contain a PE image.') }
    $Values = [ordered]@{}
    if ($Requested -contains 'Layout') {
      $Layout = ConvertFrom-PEReaderLayout -NativeLayout $NativeLayout
      $Values.Layout = $Layout | Select-Object * -ExcludeProperty NativeLayout
    }
    if (@($Requested.Where({ $_ -ne 'Layout' })).Count) {
      $NativeResources = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($View, $NativeLayout, $MaximumResources, $true)
      if ($Requested -contains 'ResourceCatalog') {
        $CatalogList = [Collections.Generic.List[object]]::new($NativeResources.Length)
        foreach ($Resource in $NativeResources) {
          $CatalogList.Add([pscustomobject]@{
              TypeName = $Resource.TypeName; TypeId = $Resource.TypeId; Name = $Resource.Name; Id = $Resource.Id
              LanguageId = $Resource.LanguageId; CodePage = [uint32]$Resource.CodePage; Offset = [long]$Resource.Offset; Size = [long]$Resource.Size
            })
        }
        $Values.ResourceCatalog = $CatalogList.ToArray()
      }
      if ($Requested -contains 'VersionStrings') {
        foreach ($Resource in $NativeResources) {
          if ($Resource.TypeId -eq 16 -and $Resource.Size -gt $MaximumResourceBytes) {
            throw [Dumplings.InstallerInfrastructure.ReadBudgetExceededException]::new($MaximumResourceBytes, 0, $Resource.Size, 'A selected version resource exceeds the metadata allocation limit.')
          }
        }
        $Parsed = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadVersionStrings($View, $NativeResources, $MaximumResourceBytes, $true)
        foreach ($N in $Parsed.Notices) {
          $Notices.Add([pscustomobject]@{ Id = $N.Id; Key = $N.Key; ResourceOffset = $N.ResourceOffset; BlockOffset = $N.BlockOffset; DeclaredValueLength = $N.DeclaredValueLength })
        }
        $Strings = [ordered]@{}
        foreach ($Entry in $Parsed.Entries) { $Strings[$Entry.Key] = $Entry.Value }
        $Values.VersionStrings = [pscustomobject]$Strings
      }
      if ($Requested -contains 'ExecutionLevel') {
        $Manifest = $null
        foreach ($Resource in $NativeResources) {
          if ($Resource.TypeId -eq 24 -and $Resource.Id -eq 1) { $Manifest = $Resource; break }
        }
        if ($null -ne $Manifest -and $Manifest.Size -gt [Math]::Min($MaximumResourceBytes, 1MB)) {
          throw [Dumplings.InstallerInfrastructure.ReadBudgetExceededException]::new([Math]::Min($MaximumResourceBytes, 1MB), 0, $Manifest.Size, 'The application manifest exceeds the metadata allocation limit.')
        }
        $Values.ExecutionLevel = if ($null -ne $Manifest) {
          [Dumplings.InstallerInfrastructure.PEImageReader]::ReadManifestExecutionLevel($View, $Manifest, [Math]::Min($MaximumResourceBytes, 1MB), $true)
        } else { $null }
      }
    }
    $Metadata = [pscustomobject]$Values
    $Status = 'Complete'
  } catch {
    $Failure = $_.Exception.GetBaseException()
    $Reason = if ($Failure.GetType().FullName -cin @('Dumplings.InstallerInfrastructure.ReadBudgetExceededException', 'Dumplings.InstallerInfrastructure.PeResourceLimitException')) { 'LimitExceeded' }
    elseif ($Failure -is [NotSupportedException]) { 'Unsupported' }
    elseif ($Failure -is [IO.InvalidDataException] -or $Failure -is [BadImageFormatException] -or $Failure -is [IO.EndOfStreamException]) { 'Malformed' }
    else { 'ReadError' }
    $Diagnostic = $Failure.Message
  } finally {
    if ($View) { $View.Dispose() }
    if ($ReaderInput) {
      if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() }
      elseif ($null -ne $OriginalPosition) { $ReaderInput.Stream.Position = $OriginalPosition }
    }
  }
  [pscustomobject][ordered]@{
    Status = $Status; Reason = $Reason; Diagnostic = $Diagnostic
    EvidenceScope = 'PEMetadata'; EvidenceOnly = $true; WholeFileVerified = $false
    SourceRange       = [pscustomobject]@{ Offset = $Offset; Length = $MemberLength }
    RequestedFields   = [string[]]$Requested
    ObtainedFields    = [string[]]($Status -eq 'Complete' ? $Requested : @())
    UnavailableFields = [string[]]($Status -eq 'Complete' ? @() : $Requested)
    BytesRead         = $View ? $View.BytesRead : 0L
    Notices           = $Notices.ToArray()
    Metadata          = $Metadata
  }
}

function Get-PEDataDirectory {
  <#
  .SYNOPSIS
    Get one named directory from PE layout metadata
  #>
  param ([Parameter(Mandatory)][psobject]$Layout, [Parameter(Mandatory)][string]$Name)
  if ($Layout.DataDirectories) { $Layout.DataDirectories[$Name] }
}

function Get-PEImportInternal {
  <#
  .SYNOPSIS
    Read regular or delay-import DLL names through the shared PE reader
  #>
  param ([string]$Path, [IO.Stream]$Stream, [switch]$Delay)
  Import-InstallerInfrastructure
  $ReaderInput = Open-PEReaderInput -Path $Path -Stream $Stream
  try {
    $Layout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($ReaderInput.Stream, $true); if (-not $Layout) { return }
    $Index = 0
    foreach ($Import in [Dumplings.InstallerInfrastructure.PEImageReader]::ReadImports($ReaderInput.Stream, $Layout, $Delay.IsPresent, $true)) {
      [pscustomobject]@{ Path = $ReaderInput.Path; Directory = if ($Delay) { 'DelayImport' } else { 'Import' }; DescriptorIndex = $Index++; DllName = $Import.Name }
    }
  } finally { if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() } }
}

function Get-PEImportedDll {
  <#
  .SYNOPSIS
    Enumerate statically imported DLL names
  #>
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path')][string]$Path, [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream)
  process { Get-PEImportInternal -Path $Path -Stream $Stream }
}

function Get-PEDelayImportedDll {
  <#
  .SYNOPSIS
    Enumerate delay-loaded DLL names
  #>
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path')][string]$Path, [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream)
  process { Get-PEImportInternal -Path $Path -Stream $Stream -Delay }
}

function Get-PEClrHeader {
  <#
  .SYNOPSIS
    Read CLR header metadata from a managed PE
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path')][string]$Path, [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream)
  process {
    Import-InstallerInfrastructure; $ReaderInput = Open-PEReaderInput -Path $Path -Stream $Stream
    try {
      $Layout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($ReaderInput.Stream, $true); if (-not $Layout) { return $null }
      $Header = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadClrHeader($ReaderInput.Stream, $Layout, $true); if (-not $Header) { return $null }
      $Flags = [uint32]$Header.Flags
      [pscustomobject]@{
        HeaderSize = [uint32]$Header.HeaderSize; MajorRuntimeVersion = [uint16]$Header.MajorRuntimeVersion; MinorRuntimeVersion = [uint16]$Header.MinorRuntimeVersion
        MetaDataRva = [uint32]$Header.MetaDataRva; MetaDataSize = [uint32]$Header.MetaDataSize; Flags = $Flags; EntryPointToken = [uint32]$Header.EntryPointToken
        ILOnly = ($Flags -band 1) -ne 0; Requires32Bit = ($Flags -band 2) -ne 0; StrongNameSigned = ($Flags -band 8) -ne 0; NativeEntryPoint = ($Flags -band 0x10) -ne 0; Prefers32Bit = ($Flags -band 0x20000) -ne 0
      }
    } finally { if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() } }
  }
}

function Get-PEManagedTargetFramework {
  <#
  .SYNOPSIS
    Read target-framework evidence from the CLR metadata range
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path')][string]$Path, [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream)
  process {
    Import-InstallerInfrastructure; $ReaderInput = Open-PEReaderInput -Path $Path -Stream $Stream
    try {
      $Layout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($ReaderInput.Stream, $true); if (-not $Layout) { return $null }
      $Framework = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadManagedTargetFramework($ReaderInput.Stream, $Layout, $true); if (-not $Framework) { return $null }
      [pscustomobject]@{ FrameworkName = $Framework.FrameworkName; Version = $Framework.Version; VersionObject = [version]$Framework.Version; RawValue = $Framework.RawValue }
    } finally { if ($ReaderInput.OwnsStream) { $ReaderInput.Stream.Dispose() } }
  }
}

function Get-InstallerPortableAuthenticodeMetadata {
  <#
  .SYNOPSIS
    Extract embedded Authenticode CMS signer metadata from a PE or AppX/MSIX file without OS WinVerifyTrust.
  .DESCRIPTION
    Performs bounded cross-platform decoding of either the PE IMAGE_DIRECTORY_ENTRY_SECURITY
    PKCS#7 blob or the AppX/MSIX AppxSignature.p7x PKCX-framed CMS blob. Never fabricates a
    Valid trust verdict and never reports Unsigned/NotSigned when parsing fails.
  .OUTPUTS
    Ordered dictionary with Status (SignedUnverified, NoEmbeddedSignature, ExtractionError),
    Format (PE, AppxPackage, AppxBundle, Unknown), and optional CertificateSha256, Subject, Issuer.
  #>
  [CmdletBinding()]
  [OutputType([Collections.IDictionary])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [ValidateRange(65536, 16777216)][int]$MaximumSignatureBytes = 4194304
  )

  $Result = [ordered]@{ Status = 'ExtractionError'; Format = 'Unknown' }
  $Stream = $null
  $View = $null
  $Archive = $null
  $EntryStream = $null
  $SignerCert = $null
  try {
    Import-InstallerInfrastructure
    $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($File -isnot [IO.FileInfo] -or $File.Length -lt 4) { return $Result }

    $Stream = [IO.File]::Open($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $Magic = [byte[]]::new(8)
    $MagicRead = $Stream.Read($Magic, 0, 8)
    if ($MagicRead -lt 4) { return $Result }
    $Stream.Position = 0

    $Pkcs7 = $null
    if ($Magic[0] -eq 0x4D -and $Magic[1] -eq 0x5A) {
      # PE image: inspect IMAGE_DIRECTORY_ENTRY_SECURITY via PEImageReader.
      if (-not ([Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.PEImageReader').Type) {
        return $Result
      }
      $Layout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($Stream, $false)
      if ($null -eq $Layout) { return $Result }
      $Result.Format = 'PE'
      $SecurityDir = $null
      if ($Layout.DataDirectories -and $Layout.DataDirectories.ContainsKey('Certificate')) {
        $SecurityDir = $Layout.DataDirectories['Certificate']
      }
      if ($null -eq $SecurityDir -or [uint32]$SecurityDir.Size -eq 0 -or [long]$SecurityDir.Offset -le 0) {
        $Result.Status = 'NoEmbeddedSignature'
        return $Result
      }
      $Pkcs7 = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadSecurityCertificateBytes($Stream, $Layout, $MaximumSignatureBytes, $false)
      if ($null -eq $Pkcs7 -or $Pkcs7.Length -eq 0) { return $Result }
    } elseif ($Magic[0] -eq 0x50 -and $Magic[1] -eq 0x4B -and $Magic[2] -eq 0x03 -and $Magic[3] -eq 0x04) {
      # AppX/MSIX package or bundle: use shared OPC structural inspection + PKCX-framed AppxSignature.p7x.
      $View = New-BoundedReadStream -Stream $Stream -Offset 0 -Length $Stream.Length -LeaveOpen -MaximumReadBytes 16777216
      $Archive = [IO.Compression.ZipArchive]::new($View, [IO.Compression.ZipArchiveMode]::Read, $true)
      $Structure = Get-InstallerZipPackageStructure -Archive $Archive
      if ($Structure.Kind -ceq 'PlainZip') {
        $Result.Format = 'Zip'
        $Result.Status = 'UnsupportedFormat'
        return $Result
      }
      $Result.Format = $Structure.Kind
      if ($Structure.HasDuplicateCorePart) { return $Result }
      if (-not $Structure.HasSignaturePart -or $null -eq $Structure.SignatureEntry) {
        $Result.Status = 'NoEmbeddedSignature'
        return $Result
      }
      $SignatureEntry = $Structure.SignatureEntry
      if ($SignatureEntry.Length -le 4 -or $SignatureEntry.Length -gt $MaximumSignatureBytes) {
        return $Result
      }
      $EntryStream = $SignatureEntry.Open()
      $Mem = [IO.MemoryStream]::new()
      try {
        $null = [Dumplings.InstallerInfrastructure.BinaryIO]::CopyBounded($EntryStream, $Mem, $MaximumSignatureBytes, $SignatureEntry.Length)
        if ($EntryStream.ReadByte() -ge 0) { return $Result }
        $RawP7x = $Mem.ToArray()
      } finally {
        $Mem.Dispose()
      }
      # AppxSignature.p7x must start with the 4-byte ASCII 'PKCX' header followed by DER CMS SignedData.
      if ($RawP7x.Length -le 4 -or $RawP7x[0] -ne 0x50 -or $RawP7x[1] -ne 0x4B -or $RawP7x[2] -ne 0x43 -or $RawP7x[3] -ne 0x58) {
        return $Result
      }
      $Pkcs7 = [byte[]]::new($RawP7x.Length - 4)
      [Array]::Copy($RawP7x, 4, $Pkcs7, 0, $Pkcs7.Length)
    } elseif ($MagicRead -ge 8 -and $Magic[0] -eq 0xD0 -and $Magic[1] -eq 0xCF -and $Magic[2] -eq 0x11 -and $Magic[3] -eq 0xE0 -and $Magic[4] -eq 0xA1 -and $Magic[5] -eq 0xB1 -and $Magic[6] -eq 0x1A -and $Magic[7] -eq 0xE1) {
      # OLE Compound File (MSI/MSP/MST): portable Authenticode extraction is not yet implemented.
      $Result.Format = 'CompoundFile'
      $Result.Status = 'UnsupportedFormat'
      return $Result
    } elseif ($Magic[0] -eq 0x4D -and $Magic[1] -eq 0x53 -and $Magic[2] -eq 0x43 -and $Magic[3] -eq 0x46) {
      # Cabinet (CAB)
      $Result.Format = 'Cabinet'
      $Result.Status = 'UnsupportedFormat'
      return $Result
    } elseif ($File.Extension.ToLowerInvariant() -cin @('.ps1', '.psm1', '.psd1', '.ps1xml', '.cat')) {
      $Result.Format = $File.Extension.TrimStart('.').ToUpperInvariant()
      $Result.Status = 'UnsupportedFormat'
      return $Result
    } else {
      return $Result
    }

    if (-not ([Management.Automation.PSTypeName]'System.Security.Cryptography.Pkcs.SignedCms').Type) {
      $PkcsDll = Join-Path $PSHOME 'System.Security.Cryptography.Pkcs.dll'
      if ([IO.File]::Exists($PkcsDll)) { $null = [Reflection.Assembly]::LoadFrom($PkcsDll) }
    }
    if (-not ([Management.Automation.PSTypeName]'System.Security.Cryptography.Pkcs.SignedCms').Type) {
      return $Result
    }
    $Cms = [System.Security.Cryptography.Pkcs.SignedCms]::new()
    $Cms.Decode($Pkcs7)
    if ($Cms.SignerInfos.Count -eq 0 -or $null -eq $Cms.SignerInfos[0].Certificate) {
      return $Result
    }
    $SignerCert = $Cms.SignerInfos[0].Certificate
    $Result.Status = 'SignedUnverified'
    $Result.CertificateSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($SignerCert.RawData))
    $Result.Subject = [string]$SignerCert.Subject
    $Result.Issuer = [string]$SignerCert.Issuer
    return $Result
  } catch {
    return [ordered]@{ Status = 'ExtractionError'; Format = $Result.Format }
  } finally {
    if ($SignerCert -is [IDisposable]) { $SignerCert.Dispose() }
    if ($EntryStream) { $EntryStream.Dispose() }
    if ($Archive) { $Archive.Dispose() }
    if ($View) { $View.Dispose() }
    if ($Stream) { $Stream.Dispose() }
  }
}

function New-InstallerProbeContext {
  <#
  .SYNOPSIS
    Create a disposable read-only PE probe context sharing one FileStream and lazy-cached PE metadata.
  .PARAMETER Path
    Path to the candidate PE file. Call Dispose() in a finally block when finished.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][string]$Path)

  $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  $Stream = [System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
  $State = @{
    LayoutLoaded    = $false
    Layout          = $null
    OverlayLoaded   = $false
    OverlayOffset   = 0L
    ResourcesLoaded = $false
    ResourcesMax    = 0
    Resources       = @()
    Disposed        = $false
  }
  $Context = [pscustomobject]@{
    Path   = $File.FullName
    File   = $File
    Length = [long]$File.Length
    Stream = $Stream
    _State = $State
  }
  $Context | Add-Member -MemberType ScriptMethod -Name GetLayout -Value {
    if (-not $this._State.LayoutLoaded) {
      $this._State.Layout = try { Get-PELayout -Stream $this.Stream } catch { $null }
      $this._State.LayoutLoaded = $true
    }
    return $this._State.Layout
  }
  $Context | Add-Member -MemberType ScriptMethod -Name GetOverlayOffset -Value {
    if (-not $this._State.OverlayLoaded) {
      $Layout = $this.GetLayout()
      [long]$End = 0L
      if ($Layout) {
        foreach ($Section in $Layout.Sections) {
          $End = [Math]::Max($End, [long]$Section.RawOffset + [long]$Section.RawSize)
        }
      }
      $this._State.OverlayOffset = $End
      $this._State.OverlayLoaded = $true
    }
    return $this._State.OverlayOffset
  }
  $Context | Add-Member -MemberType ScriptMethod -Name HasClrHeader -Value {
    $Layout = $this.GetLayout()
    if (-not $Layout -or -not $Layout.DataDirectories) { return $false }
    $Clr = $Layout.DataDirectories['ClrRuntimeHeader']
    return ($null -ne $Clr -and [uint32]$Clr.Size -gt 0 -and [uint32]$Clr.Rva -gt 0)
  }
  $Context | Add-Member -MemberType ScriptMethod -Name GetCertificateOffset -Value {
    $Layout = $this.GetLayout()
    if (-not $Layout -or -not $Layout.DataDirectories) { return 0L }
    $Cert = $Layout.DataDirectories['Certificate']
    if ($null -ne $Cert -and [long]$Cert.Offset -gt 0 -and [long]$Cert.Offset -lt $this.Length) {
      return [long]$Cert.Offset
    }
    return 0L
  }
  $Context | Add-Member -MemberType ScriptMethod -Name GetResources -Value {
    param ([int]$MaximumResources = 16384)
    if (-not $this._State.ResourcesLoaded -or $this._State.ResourcesMax -ne $MaximumResources) {
      $Layout = $this.GetLayout()
      $this._State.Resources = if ($Layout -and $Layout.ResourceOffset -ge 0) {
        try { @(Get-PEResourceInfo -Stream $this.Stream -Layout $Layout -MaximumResources $MaximumResources -ErrorAction SilentlyContinue) } catch { @() }
      } else {
        @()
      }
      $this._State.ResourcesMax = $MaximumResources
      $this._State.ResourcesLoaded = $true
    }
    return , $this._State.Resources
  }
  $Context | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
    if (-not $this._State.Disposed) {
      $this._State.Disposed = $true
      if ($this.Stream) { $this.Stream.Dispose() }
    }
  }
  return $Context
}

Export-ModuleMember -Function Read-PEFileBytes, Read-PEUInt16, Read-PEUInt32, Read-PEUInt64, Convert-PEVirtualAddressToFileOffset, Get-PEMachineName, Get-PESubsystemName, Get-PELayout, Get-PESubsystemInfo, Get-PERequestedExecutionLevel, Get-PEOverlayOffset, Get-PEResourceInfo, Get-PEManagedResourceInfo, Read-PEResourceData, Get-PEVersionStringTable, Export-PEResourceData, Get-PEDataDirectory, Get-PEImportedDll, Get-PEDelayImportedDll, Get-PEClrHeader, Get-PEManagedTargetFramework, Get-PEPartialInfo, Get-InstallerPortableAuthenticodeMetadata, New-InstallerProbeContext
