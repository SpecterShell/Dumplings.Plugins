# SPDX-License-Identifier: Apache-2.0
# Single-cabinet catalogs and stored/MSZIP folders use the bounded managed reader.
# Linked sets and unsupported compression retain the Windows DTF backend. A
# malformed supported cabinet never falls back to another decoder.
Import-Module (Join-Path $PSScriptRoot 'Runtime.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Binary.psm1') -Scope Local -ErrorAction Stop

function Get-CabinetPartialInfo {
  <#
  .SYNOPSIS
    Read a detached cabinet catalog through bounded local or remote reads.
  .DESCRIPTION
    Reads directory evidence only, without decoding file payloads, invoking the
    Windows fallback or acquiring a complete file. FolderOffset is an offset
    in the decompressed folder, not an absolute source-file range. Linked sets
    return unsupported evidence. This cannot verify a whole-file hash or signature.
  .PARAMETER Path
    Filesystem cabinet path. This operation owns its file stream.
  .PARAMETER Stream
    Caller-owned readable, seekable source, including an HTTP range stream.
    Position is restored and ownership remains with the caller.
  .PARAMETER Offset
    Absolute byte offset of the cabinet in the source.
  .PARAMETER Length
    Cabinet member length in bytes. Omit to use the source remainder.
  .PARAMETER MaximumReadBytes
    Cumulative logical bytes, including rereads. Set transport limits separately.
  .PARAMETER MaximumEntries
    Maximum directory entries accepted before any catalog result is returned.
  .OUTPUTS
    A partial-evidence envelope with a detached catalog on success, or no
    metadata on failure. WholeFileVerified is always false.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = [long](Get-InstallerToolkitLimits).CabinetPartialMaximumReadBytes,
    [ValidateRange(1, [int]::MaxValue)][int]$MaximumEntries = [int](Get-InstallerToolkitLimits).CabinetMaximumEntries
  )
  $Source = $View = $null
  $OriginalPosition = $null
  $OwnsStream = $PSCmdlet.ParameterSetName -eq 'Path'
  $Status = 'Incomplete'
  $MemberLength = $null
  $Reason = $Diagnostic = $Metadata = $null
  try {
    Import-ManagedCabinetDependency
    $Source = $OwnsStream ? [IO.File]::OpenRead((Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName) : $Stream
    $OriginalPosition = $Source.Position
    $MemberLength = $PSBoundParameters.ContainsKey('Length') ? $Length : $Source.Length - $Offset
    $View = New-BoundedReadStream -Stream $Source -Offset $Offset -Length $MemberLength -LeaveOpen -MaximumReadBytes $MaximumReadBytes
    $Catalog = [Dumplings.InstallerInfrastructure.ManagedCabinet]::ReadCatalog($View, $MaximumEntries)
    $Entries = @($Catalog | ForEach-Object {
        [pscustomobject]@{
          FullName = $_.Name.Replace('/', '\').TrimStart('\')
          SourceName = $_.Name; Length = $_.Length
          FolderIndex = $_.FolderIndex; FolderOffset = $_.FolderOffset
        }
      })
    $Metadata = [pscustomobject]@{ Entries = $Entries }
    $Status = 'Complete'
  } catch {
    $Failure = $_.Exception.GetBaseException()
    $Reason = if ($Failure.GetType().FullName -cin @('Dumplings.InstallerInfrastructure.ReadBudgetExceededException', 'Dumplings.InstallerInfrastructure.CabinetLimitException')) { 'LimitExceeded' }
    elseif ($Failure -is [NotSupportedException]) { 'Unsupported' }
    elseif ($Failure -is [IO.InvalidDataException] -or $Failure -is [IO.EndOfStreamException]) { 'Malformed' }
    else { 'ReadError' }
    $Diagnostic = $Failure.Message
  } finally {
    if ($View) { $View.Dispose() }
    if ($Source) {
      if ($OwnsStream) { $Source.Dispose() }
      elseif ($null -ne $OriginalPosition) { $Source.Position = $OriginalPosition }
    }
  }
  [pscustomobject][ordered]@{
    Status = $Status; Reason = $Reason; Diagnostic = $Diagnostic
    EvidenceScope = 'CabinetCatalog'; EvidenceOnly = $true; WholeFileVerified = $false
    SourceRange       = [pscustomobject]@{ Offset = $Offset; Length = $MemberLength }
    RequestedFields   = [string[]]@('Entries')
    ObtainedFields    = [string[]]($Status -eq 'Complete' ? @('Entries') : @())
    UnavailableFields = [string[]]($Status -eq 'Complete' ? @() : @('Entries'))
    BytesRead         = $View ? $View.BytesRead : 0L
    Metadata          = $Metadata
  }
}

function Import-ManagedCabinetDependency {
  <#
  .SYNOPSIS
    Load the portable stored/MSZIP cabinet implementation once per process.
  #>
  $Source = Join-Path $PSScriptRoot '../../Source/Managed/InstallerInfrastructure/ManagedCabinet.cs'
  $null = Import-InstallerManagedSource -Path $Source -TypeName 'Dumplings.InstallerInfrastructure.ManagedCabinet'
}

function New-CabinetMemberSpoolPath {
  [IO.Path]::Combine([IO.Path]::GetTempPath(), [IO.Path]::GetRandomFileName())
}

function Open-CabinetMemberStream {
  <#
  .SYNOPSIS
    Open a seekable temporary stream for one exact stored or MSZIP cabinet member.
  .PARAMETER Stream
    Borrowed readable, seekable cabinet starting at offset zero. The caller owns
    it and any source-read budget. Its original position is restored.
  .PARAMETER Name
    Exact CAB source name, without wildcard or path normalization.
  .PARAMETER MaximumBytes
    Maximum expanded size of the selected member, in bytes.
  .PARAMETER MaximumDecodedBytes
    Maximum total folder bytes decoded, including any prefix and block padding.
  .PARAMETER MaximumEntries
    Maximum number of entries in the cabinet catalog.
  .OUTPUTS
    Read-only FileStream at position zero. Dispose it to remove the spool.
    Unsupported variants throw NotSupportedException without using a native fallback.
  #>
  [CmdletBinding()]
  [OutputType([IO.FileStream])]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Name,
    [Parameter(Mandatory)][ValidateRange(1, [long]::MaxValue)][long]$MaximumBytes,
    [Parameter(Mandatory)][ValidateRange(1, [long]::MaxValue)][long]$MaximumDecodedBytes,
    [ValidateRange(1, [int]::MaxValue)][int]$MaximumEntries = 65536
  )

  Import-ManagedCabinetDependency
  $Path = New-CabinetMemberSpoolPath
  $Selection = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
  $Selection.Add($Name, $Path)
  try {
    [Dumplings.InstallerInfrastructure.ManagedCabinet]::Extract($Stream, $Selection, $MaximumEntries, $MaximumBytes, $MaximumDecodedBytes)
  } catch [Management.Automation.MethodInvocationException] {
    throw $_.Exception.GetBaseException()
  }

  # Only successful extraction establishes ownership of the path.
  try {
    [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
  } catch {
    try { [IO.File]::Delete($Path) } catch [IO.IOException] {} catch [UnauthorizedAccessException] {}
    throw
  }
}

function Import-CabinetDependency {
  <#
  .SYNOPSIS
    Load the bundled Microsoft cabinet reader
  #>
  $AssetRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'Assets'
  $null = Import-InstallerManagedAssembly -Name 'Microsoft.Deployment.Compression.dll' -TypeName 'Microsoft.Deployment.Compression.ArchiveInfo' -AssetRoot $AssetRoot
  $null = Import-InstallerManagedAssembly -Name 'Microsoft.Deployment.Compression.Cab.dll' -TypeName 'Microsoft.Deployment.Compression.Cab.CabInfo' -AssetRoot $AssetRoot
}

function Get-CabinetEntry {
  <#
  .SYNOPSIS
    Enumerate files in a cabinet without extracting them
  .PARAMETER Path
    The path to the cabinet
  .PARAMETER MaximumEntries
    The maximum number of catalog entries accepted across the cabinet set
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][string[]]$Path,
    [ValidateRange(1, [int]::MaxValue)][int]$MaximumEntries = [int](Get-InstallerToolkitLimits).CabinetMaximumEntries
  )

  $ArchivePaths = [Collections.Generic.List[string]]::new()
  foreach ($ArchivePath in $Path) { $ArchivePaths.Add((Get-Item -LiteralPath $ArchivePath -Force).FullName) }
  if ($ArchivePaths.Count -eq 1) {
    Import-ManagedCabinetDependency
    $Stream = [IO.File]::OpenRead($ArchivePaths[0])
    try {
      try {
        $Catalog = [Dumplings.InstallerInfrastructure.ManagedCabinet]::ReadCatalog($Stream, $MaximumEntries)
        foreach ($Entry in $Catalog) {
          [pscustomobject]@{
            FullName   = $Entry.Name.Replace('/', '\').TrimStart('\')
            SourceName = $Entry.Name
            Length     = [long]$Entry.Length
          }
        }
        return
      } catch [NotSupportedException] {
        if (-not $IsWindows) { throw }
        # Only unsupported variants use the native backend. Corruption and byte
        # limits remain terminating failures rather than trying a more permissive decoder.
      }
    } finally { $Stream.Dispose() }
  }
  if (-not $IsWindows) { throw 'Linked cabinet sets require the Windows cabinet backend.' }
  Import-CabinetDependency
  if ($ArchivePaths.Count -eq 1) {
    $Cabinet = [Microsoft.Deployment.Compression.Cab.CabInfo]::new($ArchivePaths[0])
    $Entries = @($Cabinet.GetFiles())
  } else {
    $Context = [Microsoft.Deployment.Compression.ArchiveFileStreamContext]::new($ArchivePaths, $null, $null)
    $Engine = [Microsoft.Deployment.Compression.Cab.CabEngine]::new()
    try { $Entries = @($Engine.GetFileInfo($Context, $null)) } finally { $Engine.Dispose() }
  }
  if ($Entries.Count -gt $MaximumEntries) { throw 'The cabinet catalog exceeds the configured entry limit.' }
  foreach ($Entry in $Entries) {
    # Cabinet catalogs may store media-root paths beginning with a separator. Preserve the
    # raw source name for decoder lookup while exposing a safe extraction-relative name.
    # CabFileInfo.FullName may be a synthetic "cabinet-path\entry" filesystem
    # path. Rebuild the authored lookup identity from its catalog path and name;
    # PackageForTheWeb root entries retain a leading separator.
    $CatalogPath = [string]$Entry.Path
    $SourceName = if ([string]::IsNullOrEmpty($CatalogPath)) {
      [string]$Entry.Name
    } elseif ($CatalogPath.EndsWith('\') -or $CatalogPath.EndsWith('/')) {
      $CatalogPath + [string]$Entry.Name
    } else {
      $CatalogPath + '\' + [string]$Entry.Name
    }
    [pscustomobject]@{
      FullName   = $SourceName.Replace('/', '\').TrimStart('\')
      SourceName = $SourceName
      Length     = [long]$Entry.Length
    }
  }
}

function Export-CabinetSelection {
  <#
  .SYNOPSIS
    Export an already validated mapping of cabinet source entries to output files
  .DESCRIPTION
    This lower-level helper performs the mechanical cabinet decode for callers
    that have already selected entries and resolved collision-safe destinations.
    Repeated references to one cabinet source entry are decoded once and copied
    to each requested destination.
  .PARAMETER Path
    The resolved path to one cabinet file.
  .PARAMETER Selection
    Objects containing SourceName, DestinationPath, and expected Length values.
    DestinationPath must already have passed the caller's safe-path and collision
    policy; this helper does not reserve or rename outputs.
  .PARAMETER MaximumEntries
    Maximum number of logical output selections accepted.
  .PARAMETER MaximumCatalogEntries
    Independent limit on the complete cabinet directory before source selection.
  .PARAMETER MaximumExpandedBytes
    Maximum aggregate bytes copied to logical outputs. Repeated aliases are
    charged separately because they create separate files.
  .PARAMETER MaximumDecodedBytes
    Maximum folder bytes decoded by the managed backend, including preceding
    unselected data needed for MSZIP history. Independent of the output limit.
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Selection,
    [ValidateRange(1, [int]::MaxValue)][int]$MaximumEntries = [int](Get-InstallerToolkitLimits).CabinetMaximumEntries,
    [ValidateRange(1, [int]::MaxValue)][int]$MaximumCatalogEntries = [int](Get-InstallerToolkitLimits).CabinetMaximumEntries,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumExpandedBytes = [long](Get-InstallerToolkitLimits).CabinetMaximumExpandedBytes,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumDecodedBytes = [long](Get-InstallerToolkitLimits).CabinetMaximumDecodedBytes
  )

  $CabinetPath = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
  if ($Selection.Count -gt $MaximumEntries) { throw 'The selected cabinet entries exceed the configured entry limit.' }
  if ($Selection.Count -eq 0) { return @() }

  $NormalizedSelection = [Collections.Generic.List[object]]::new($Selection.Count)
  [long]$TotalLength = 0
  foreach ($Item in $Selection) {
    $SourceName = [string]$Item.SourceName
    $DestinationPath = [string]$Item.DestinationPath
    if ([string]::IsNullOrWhiteSpace($SourceName)) { throw 'A selected cabinet entry has no source name.' }
    if ([string]::IsNullOrWhiteSpace($DestinationPath)) { throw "The selected cabinet entry '$SourceName' has no destination path." }
    [long]$Length = $Item.Length
    if ($Length -lt 0) { throw "The selected cabinet entry '$SourceName' has an invalid length." }
    if ($Length -gt $MaximumExpandedBytes - $TotalLength) { throw 'The selected cabinet entries exceed the configured output limit.' }
    $TotalLength += $Length
    $NormalizedSelection.Add([pscustomobject]@{
        SourceName      = $SourceName
        DestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
        Length          = $Length
      })
  }

  $StagingPath = New-TempFolder
  try {
    # Both backends receive opaque staging names, so authored cabinet paths can
    # never escape the temporary extraction root. Decode repeated sources once.
    $FileMap = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Item in $NormalizedSelection) {
      if (-not $FileMap.ContainsKey($Item.SourceName)) {
        $FileMap.Add($Item.SourceName, ('entry-{0:D8}.bin' -f $FileMap.Count))
      }
    }
    $OutputMap = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Pair in $FileMap.GetEnumerator()) { $OutputMap.Add($Pair.Key, (Join-Path $StagingPath $Pair.Value)) }
    Import-ManagedCabinetDependency
    $Stream = [IO.File]::OpenRead($CabinetPath)
    $UseNative = $false
    try {
      try {
        [Dumplings.InstallerInfrastructure.ManagedCabinet]::Extract($Stream, $OutputMap, $MaximumCatalogEntries, $MaximumExpandedBytes, $MaximumDecodedBytes)
      } catch [NotSupportedException] {
        if (-not $IsWindows) { throw }
        $UseNative = $true
      }
    } finally { $Stream.Dispose() }
    if ($UseNative) {
      Import-CabinetDependency
      $Cabinet = [Microsoft.Deployment.Compression.Cab.CabInfo]::new($CabinetPath)
      $Cabinet.UnpackFileSet($FileMap, $StagingPath)
    }

    $RefCounts = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Item in $NormalizedSelection) {
      $Count = 0
      $null = $RefCounts.TryGetValue($Item.SourceName, [ref]$Count)
      $RefCounts[$Item.SourceName] = $Count + 1
    }
    $Results = [Collections.Generic.List[string]]::new($NormalizedSelection.Count)
    foreach ($Item in $NormalizedSelection) {
      $StagedPath = [IO.Path]::Combine($StagingPath, $FileMap[$Item.SourceName])
      if (-not [IO.File]::Exists($StagedPath)) { throw "The cabinet entry was not extracted: $($Item.SourceName)" }
      $StagedFile = [IO.FileInfo]::new($StagedPath)
      if ($StagedFile.Length -ne $Item.Length) { throw "The extracted cabinet entry length does not match its catalog: $($Item.SourceName)" }
      $Parent = [IO.Path]::GetDirectoryName($Item.DestinationPath)
      if ($Parent) { $null = [IO.Directory]::CreateDirectory($Parent) }
      if ($RefCounts[$Item.SourceName] -eq 1) {
        [IO.File]::Move($StagedPath, $Item.DestinationPath, $true)
      } else {
        [IO.File]::Copy($StagedPath, $Item.DestinationPath, $true)
      }
      $Results.Add($Item.DestinationPath)
    }
    return $Results.ToArray()
  } finally {
    Remove-Item -LiteralPath $StagingPath -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Export-CabinetEntry {
  <#
  .SYNOPSIS
    Export selected cabinet entries with path and output limits
  .PARAMETER Path
    The path to the cabinet
  .PARAMETER DestinationPath
    The extraction destination
  .PARAMETER Name
    The archive-path wildcard to export
  .PARAMETER CollisionAction
    Behavior when an output path already exists or is selected more than once.
  .PARAMETER MaximumEntries
    The maximum number of catalog entries accepted before selection
  .PARAMETER ReservedPath
    Optional case-insensitive target set shared with an outer extraction operation
  .PARAMETER MaximumExpandedBytes
    Maximum aggregate bytes written to selected output files.
  .PARAMETER MaximumDecodedBytes
    Maximum folder bytes decoded by the portable backend, including history.
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory)][string[]]$Path,
    [Parameter(Mandatory)][string]$DestinationPath,
    [string]$Name = '*',
    [ValidateScript({ $_ -in @('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename') }, ErrorMessage = "CollisionAction '{0}' must be one of: Prompt, Error, Skip, Overwrite, Rename.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Actions = [ordered]@{
          Prompt    = 'Ask interactively before overwriting an existing output file'
          Error     = 'Fail with an error if the destination path already exists'
          Skip      = 'Leave existing files untouched and skip colliding entries'
          Overwrite = 'Replace existing destination files in place'
          Rename    = 'Write colliding entries with a unique numeric suffix'
        }
        foreach ($Key in $Actions.Keys) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
            [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Actions[$Key])
          }
        }
      })]
    [string]$CollisionAction = 'Prompt',
    [ValidateRange(1, [int]::MaxValue)][int]$MaximumEntries = [int](Get-InstallerToolkitLimits).CabinetMaximumEntries,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumExpandedBytes = [long](Get-InstallerToolkitLimits).CabinetMaximumExpandedBytes,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumDecodedBytes = [long](Get-InstallerToolkitLimits).CabinetMaximumDecodedBytes,
    [Collections.Generic.ISet[string]]$ReservedPath
  )

  $ArchivePaths = [Collections.Generic.List[string]]::new()
  foreach ($ArchivePath in $Path) { $ArchivePaths.Add((Resolve-InstallerFileSystemPath -Path $ArchivePath -PathType Leaf)) }
  $DestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
  $Entries = @(Get-CabinetEntry -Path $ArchivePaths -MaximumEntries $MaximumEntries | Where-Object { Test-ExtractionPattern -Path $_.FullName -Pattern $Name })
  # Preserve an empty caller-owned set so outer extractors observe every path
  # reserved by this cabinet operation. Truthiness would replace an empty set.
  $ReservedPaths = $null -ne $ReservedPath ? $ReservedPath : [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $SelectedEntries = [Collections.Generic.List[object]]::new()
  $Results = [Collections.Generic.List[string]]::new()
  foreach ($Entry in $Entries) {
    $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $Entry.FullName `
      -CollisionAction $CollisionAction -ReservedPath $ReservedPaths
    if (-not $Target.ShouldWrite) { continue }
    $SelectedEntries.Add([pscustomobject]@{ Entry = $Entry; Target = $Target })
  }
  $TotalLength = [long](($SelectedEntries.Entry | Measure-Object -Property Length -Sum).Sum)
  if ($TotalLength -gt $MaximumExpandedBytes) { throw 'The selected cabinet entries exceed the configured output limit.' }

  foreach ($SelectedEntry in $SelectedEntries) {
    $Parent = [IO.Path]::GetDirectoryName($SelectedEntry.Target.Path)
    if ($Parent) { $null = [IO.Directory]::CreateDirectory($Parent) }
    $Results.Add($SelectedEntry.Target.Path)
  }
  if ($ArchivePaths.Count -eq 1 -and $SelectedEntries.Count -gt 0) {
    $MappedSelection = @($SelectedEntries | ForEach-Object {
        [pscustomobject]@{
          SourceName      = $_.Entry.SourceName
          DestinationPath = $_.Target.Path
          Length          = $_.Entry.Length
        }
      })
    $null = Export-CabinetSelection -Path $ArchivePaths[0] -Selection $MappedSelection `
      -MaximumEntries $MaximumEntries -MaximumCatalogEntries $MaximumEntries -MaximumExpandedBytes $MaximumExpandedBytes -MaximumDecodedBytes $MaximumDecodedBytes
  } elseif ($SelectedEntries.Count -gt 0) {
    if (-not $IsWindows) { throw 'Linked cabinet sets require the Windows cabinet backend.' }
    Import-CabinetDependency
    $SelectedNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($SelectedEntry in $SelectedEntries) { $null = $SelectedNames.Add($SelectedEntry.Entry.SourceName) }
    $Predicate = [Predicate[string]] { param($EntryName) $SelectedNames.Contains($EntryName) }
    $StagingPath = New-TempFolder
    try {
      $Context = [Microsoft.Deployment.Compression.ArchiveFileStreamContext]::new($ArchivePaths, $StagingPath, $null)
      $Engine = [Microsoft.Deployment.Compression.Cab.CabEngine]::new()
      try { $Engine.Unpack($Context, $Predicate) } finally { $Engine.Dispose() }
      foreach ($SelectedEntry in $SelectedEntries) {
        $StagedPath = Resolve-SafeExtractionPath -DestinationPath $StagingPath -RelativePath $SelectedEntry.Entry.FullName
        if (-not (Test-Path -LiteralPath $StagedPath -PathType Leaf)) { throw "The cabinet entry was not extracted: $($SelectedEntry.Entry.FullName)" }
        [IO.File]::Copy($StagedPath, $SelectedEntry.Target.Path, $true)
      }
    } finally { Remove-Item -LiteralPath $StagingPath -Recurse -Force -ErrorAction SilentlyContinue }
  }
  return @($Results)
}

Export-ModuleMember -Function Import-CabinetDependency, Get-CabinetEntry, Export-CabinetSelection, Export-CabinetEntry, Get-CabinetPartialInfo, Open-CabinetMemberStream
