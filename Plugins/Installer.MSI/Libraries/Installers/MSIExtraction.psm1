#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'MSIPartial.psm1') -Scope Local -ErrorAction Stop

function Assert-MsiPathSegment ([string]$Value, [switch]$AllowDot) {
  if ($AllowDot -and $Value -ceq '.') { return }
  if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Length -gt 255 -or $Value -match '[\x00-\x1f\\/:*?"<>|]|[ .]$' -or
    $Value -match '^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9\u00B9\u00B2\u00B3]) *(?:\.|$)') {
    throw "Unsafe MSI path segment: '$Value'."
  }
}

function Get-MsiFileName ([string]$Value, [switch]$Short, [switch]$AllowDot) {
  $Parts = $Value.Split('|')
  if ($Parts.Count -gt 2) { throw "Invalid MSI filename pair: '$Value'." }
  foreach ($Part in $Parts) { Assert-MsiPathSegment $Part -AllowDot:($AllowDot -and $Parts.Count -eq 1) }
  return $Parts[($Short ? 0 : ($Parts.Count - 1))]
}

function Get-MsiDirectoryPath ([string]$Key, $Directories, $Resolved, [bool]$ShortSource) {
  $Pending = [Collections.Generic.Stack[string]]::new()
  $Visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  while (!$Resolved.ContainsKey($Key)) {
    if (!$Directories.ContainsKey($Key)) { throw "Missing MSI Directory row: '$Key'." }
    if (!$Visited.Add($Key) -or $Pending.Count -ge 128) { throw "Cyclic or excessively deep MSI Directory ancestry at '$Key'." }
    $Pending.Push($Key)
    $Key = $Directories[$Key].Parent
  }
  $Paths = $Resolved[$Key]
  while ($Pending.Count) {
    $Key = $Pending.Pop()
    $Parts = $Directories[$Key].Name.Split(':')
    if ($Parts.Count -gt 2) { throw "Invalid MSI DefaultDir for '$Key'." }
    $Target = Get-MsiFileName $Parts[0] -AllowDot
    $Source = Get-MsiFileName $Parts[-1] -AllowDot -Short:$ShortSource
    $Paths = @{
      Target = $Paths.Target + ($Target -ceq '.' ? '' : "$Target/")
      Source = $Paths.Source + ($Source -ceq '.' ? '' : "$Source/")
      Depth  = $Paths.Depth + 1
    }
    if ($Paths.Depth -gt 128 -or $Paths.Target.Length -gt 4096 -or $Paths.Source.Length -gt 4096) {
      throw "MSI Directory path is too deep or too long: '$Key'."
    }
    $Resolved.Add($Key, $Paths)
  }
  return $Paths
}

function Get-MsiExtractionPlan ([IO.Stream]$Stream, [string]$Name) {
  $Defaults = Get-MsiReaderDefaults
  $CatalogLimit = [int]$Defaults.ExtractionCatalogMaximumReadBytes
  # Initialize the managed reader once if needed, then read extraction tables and catalog in a single CFB pass.
  if (!([Management.Automation.PSTypeName]'Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader').Type) {
    $Catalog = Get-MsiTableCatalog -Stream $Stream -MaximumReadBytes $CatalogLimit
    if ($Catalog.Status -cne 'Complete') { throw "Expected a base MSI, not an MST or MSP ($($Catalog.Reason)): $($Catalog.Diagnostic)" }
    if ($Catalog.Tables.Name -cnotcontains 'File') { return , ([Collections.Generic.List[object]]::new()) }
  }
  $Data = [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader]::ReadSnapshotData(
    $Stream, 0, $null, $CatalogLimit, [string[]]@('File', 'Directory', 'Component', 'Media'))
  if ($Data.Status -cne 'Complete') {
    if ($Data.Reason -ceq 'NotMsi') { throw "Expected a base MSI, not an MST or MSP ($($Data.Reason)): $($Data.Diagnostic)" }
    throw "Unable to read MSI extraction tables ($($Data.Reason)): $($Data.Diagnostic)"
  }
  $Files = [Collections.Generic.List[object]]::new()
  $Tables = @{}
  foreach ($Table in $Data.Tables) { $Tables.Add($Table.Name, $Table) }
  if (!$Tables.ContainsKey('File')) { return , $Files }
  $File = $Tables.File
  if (!$File.Rows.Length) { return , $Files }
  foreach ($Required in 'Directory', 'Component', 'Media') {
    if (!$Tables.ContainsKey($Required)) { throw "Missing MSI $Required table." }
  }
  if (($Data.SummaryInfo.WordCount -band 4) -ne 0) { throw 'MSI administrative images are not supported.' }
  $DefaultCompressed = ($Data.SummaryInfo.WordCount -band 2) -ne 0
  $ShortSource = ($Data.SummaryInfo.WordCount -band 1) -ne 0

  $FindCol = {
    param($Table, [string]$ColName)
    for ($i = 0; $i -lt $Table.Columns.Length; $i++) {
      if ($Table.Columns[$i].Name -ceq $ColName) { return $i }
    }
    throw "The requested column '$ColName' is not declared by table '$($Table.Name)'."
  }

  $Directories = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $Resolved = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $Directory = $Tables.Directory
  $cDir = & $FindCol $Directory 'Directory'
  $cDirParent = & $FindCol $Directory 'Directory_Parent'
  $cDefDir = & $FindCol $Directory 'DefaultDir'
  foreach ($Row in $Directory.Rows) {
    $Id = [string]$Row[$cDir]
    $Parent = [string]$Row[$cDirParent]
    $DefaultDir = [string]$Row[$cDefDir]
    if (!$Id -or !$DefaultDir) { throw 'Incomplete MSI Directory row.' }
    if ($Id -ceq 'TARGETDIR') {
      if (($Parent -and $Parent -cne $Id) -or $DefaultDir -ine 'SourceDir') { throw 'Invalid MSI TARGETDIR root.' }
      $Resolved.Add($Id, @{ Target = ''; Source = ''; Depth = 0 })
    } elseif (!$Parent -or $Parent -ceq $Id) { throw "Unexpected MSI Directory root: '$Id'." }
    $Directories.Add($Id, @{ Parent = $Parent; Name = $DefaultDir })
  }
  if (!$Resolved.ContainsKey('TARGETDIR')) { throw 'Missing MSI TARGETDIR root.' }

  $Components = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $Component = $Tables.Component
  $cComp = & $FindCol $Component 'Component'
  $cCompDir = & $FindCol $Component 'Directory_'
  foreach ($Row in $Component.Rows) {
    $Id = [string]$Row[$cComp]
    $DirectoryId = [string]$Row[$cCompDir]
    if (!$Id -or !$DirectoryId) { throw 'Incomplete MSI Component row.' }
    $Components.Add($Id, $DirectoryId)
  }

  $Media = $Tables.Media
  $cDiskId = & $FindCol $Media 'DiskId'
  $cLastSeq = & $FindCol $Media 'LastSequence'
  $cCabinet = & $FindCol $Media 'Cabinet'
  $cSource = & $FindCol $Media 'Source'
  $Disks = [Collections.Generic.SortedList[int, object]]::new()
  foreach ($Row in $Media.Rows) {
    $DiskId = $Row[$cDiskId]
    $LastSequence = $Row[$cLastSeq]
    if ($DiskId -isnot [int] -or $DiskId -lt 1 -or $LastSequence -isnot [int] -or $LastSequence -lt 0) {
      throw 'Invalid MSI Media disk or sequence number.'
    }
    $Disks.Add($DiskId, @{
        Id = $DiskId; Last = $LastSequence; Cabinet = [string]$Row[$cCabinet]
        Source = [string]$Row[$cSource]
      })
  }
  $Previous = 0
  foreach ($Disk in $Disks.Values) {
    if ($Disk.Last -lt $Previous) { throw 'MSI Media LastSequence decreases in DiskId order.' }
    $Previous = $Disk.Last
  }

  $FileIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $CompressedSequences = [Collections.Generic.HashSet[int]]::new()
  $cFile = & $FindCol $File 'File'
  $cFileComp = & $FindCol $File 'Component_'
  $cFileSize = & $FindCol $File 'FileSize'
  $cFileSeq = & $FindCol $File 'Sequence'
  $cFileAttr = & $FindCol $File 'Attributes'
  $cFileName = & $FindCol $File 'FileName'
  $MatchAll = $Name -ceq '*'
  foreach ($Row in $File.Rows) {
    $Id = [string]$Row[$cFile]
    $ComponentId = [string]$Row[$cFileComp]
    $Size = $Row[$cFileSize]
    $Sequence = $Row[$cFileSeq]
    $Attributes = $Row[$cFileAttr]
    if ([string]::IsNullOrWhiteSpace($Id) -or $Id.Length -gt 4096 -or $Id -match '[\x00-\x1f\\/]' -or
      !$FileIds.Add($Id) -or !$Components.ContainsKey($ComponentId) -or
      $Size -isnot [int] -or $Size -lt 0 -or $Sequence -isnot [int] -or $Sequence -lt 1 -or $Sequence -gt $Previous -or
      ($null -ne $Attributes -and ($Attributes -isnot [int] -or $Attributes -lt 0 -or ($Attributes -band 0x6000) -eq 0x6000))) {
      throw "Invalid MSI File row: '$Id' (key, component, size, sequence or compression attributes)."
    }
    $Compressed = ($Attributes -band 0x4000) -ne 0 -or ($DefaultCompressed -and ($Attributes -band 0x2000) -eq 0)
    if ($Compressed -and !$CompressedSequences.Add($Sequence)) { throw "Duplicate compressed MSI File sequence: $Sequence." }
    $Paths = Get-MsiDirectoryPath -Key $Components[$ComponentId] -Directories $Directories -Resolved $Resolved -ShortSource $ShortSource
    $AuthoredName = [string]$Row[$cFileName]
    $Relative = $Paths.Target + (Get-MsiFileName $AuthoredName)
    if (!$MatchAll -and !(Test-ExtractionPattern -Path $Relative -Pattern $Name)) { continue }
    $LoosePath = if (!$Compressed) {
      # Compressed source images keep even explicitly loose files at the source root.
      ($DefaultCompressed ? '' : $Paths.Source) + (Get-MsiFileName $AuthoredName -Short:$ShortSource)
    }
    $Files.Add(@{ Id = $Id; Relative = $Relative; Size = [long]$Size; Sequence = $Sequence; LoosePath = $LoosePath })
  }
  $Index = 0
  $Sorted = [Collections.Generic.List[object]]::new($Files.Count)
  foreach ($Item in ($Files | Sort-Object -Property Sequence -Stable)) {
    while ($Disks.Values[$Index].Last -lt $Item.Sequence) { $Index++ }
    $Item.Disk = $Disks.Values[$Index]
    $Sorted.Add($Item)
  }
  return , $Sorted
}

function Assert-MsiFileSystemPath ([string]$Path, [switch]$Directory) {
  # Lexical containment is not enough when a pre-existing directory is a junction or symlink.
  for ($Current = $Path; $Current; $Current = [IO.Path]::GetDirectoryName($Current)) {
    try { $Attributes = [IO.File]::GetAttributes($Current) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { continue }
    if (($Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "MSI extraction does not follow links or reparse points: '$Current'." }
    $IsDirectory = ($Attributes -band [IO.FileAttributes]::Directory) -ne 0
    if ($IsDirectory -ne ($Directory -or $Current -cne $Path)) { throw "File/directory conflict at '$Current'." }
  }
}

function Copy-MsiPayload ([string]$Source, [string]$Destination, [long]$Size) {
  $InputStream = [IO.File]::OpenRead($Source)
  $Created = $false
  try {
    if ($InputStream.Length -ne $Size) { throw "MSI payload size does not match File.FileSize: '$Source'." }
    $Output = [IO.File]::Open($Destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $Created = $true
    try { $null = Copy-BoundedStream -Source $InputStream -Destination $Output -MaximumBytes $Size -ExpectedBytes $Size }
    finally { $Output.Dispose() }
  } catch {
    if ($Created) { [IO.File]::Delete($Destination) }
    throw
  } finally { $InputStream.Dispose() }
}

function Export-MsiCabinetSelection ([IO.Stream]$Cabinet, $Files, [long]$MaximumExpandedBytes, [long]$MaximumDecodedBytes) {
  $Defaults = Get-MsiReaderDefaults
  $CatalogLimit = [int]$Defaults.ExtractionCatalogMaximumReadBytes
  $MaxCabinetEntries = [int]$Defaults.ExtractionMaximumCabinetEntries
  if (!([Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.ManagedCabinet').Type) {
    $null = Get-CabinetPartialInfo -Stream $Cabinet -MaximumReadBytes $CatalogLimit
  }
  $View = New-BoundedReadStream -Stream $Cabinet -Offset 0 -Length $Cabinet.Length -LeaveOpen -MaximumReadBytes $CatalogLimit
  try {
    try {
      $Entries = [Dumplings.InstallerInfrastructure.ManagedCabinet]::ReadCatalog($View, $MaxCabinetEntries)
    } catch [Management.Automation.MethodInvocationException] {
      $Base = $_.Exception.GetBaseException()
      if ($Base -is [NotSupportedException]) { throw $Base }
      throw "Managed MSI cabinet catalog failed: $($Base.Message)"
    }
  } finally { $View.Dispose() }
  $Lengths = [Collections.Generic.Dictionary[string, long]]::new($Entries.Length, [StringComparer]::OrdinalIgnoreCase)
  foreach ($Entry in $Entries) { $Lengths.Add($Entry.Name, $Entry.Length) }
  $Selection = [Collections.Generic.Dictionary[string, string]]::new($Files.Count, [StringComparer]::OrdinalIgnoreCase)
  foreach ($Item in $Files) {
    $Length = 0L
    if (!$Lengths.TryGetValue($Item.Id, [ref]$Length)) { throw "MSI cabinet member '$($Item.Id)' was not found." }
    if ($Length -ne $Item.Size) { throw "MSI cabinet member '$($Item.Id)' does not match File.FileSize." }
    $Selection.Add($Item.Id, $Item.Stage)
  }
  try {
    [Dumplings.InstallerInfrastructure.ManagedCabinet]::Extract($Cabinet, $Selection, $MaxCabinetEntries, $MaximumExpandedBytes, $MaximumDecodedBytes)
  } catch [Management.Automation.MethodInvocationException] {
    throw $_.Exception.GetBaseException()
  }
}

function Expand-MsiManagedInstaller {
  <#
  .SYNOPSIS
    Extract files from a base MSI without Windows Installer.
  .PARAMETER Path
    Literal filesystem path to the base MSI. External media must be present beside it.
  .PARAMETER DestinationPath
    Filesystem root for the authored target directory tree. No installation actions run.
  .PARAMETER Name
    Wildcard matched against the long target filename or its relative path. Defaults to all files.
  .PARAMETER CollisionAction
    Prompt, Error, Skip, Overwrite or Rename for an existing or previously selected output.
  .PARAMETER MaximumExpandedBytes
    Aggregate size limit, in bytes, for all selected files.
  .PARAMETER MaximumDecodedBytes
    Per-cabinet decoded byte limit, including unselected bytes needed for decompression.
  .OUTPUTS
    Absolute paths of written files in File sequence order. Unsupported media and malformed input
    fail before payloads are published. A filesystem error while publishing can leave earlier files.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param(
    [Parameter(Mandatory, Position = 0)][string]$Path,
    [Parameter(Mandatory, Position = 1)][Alias('Destination')][string]$DestinationPath,
    [ValidateNotNullOrEmpty()][string]$Name = '*',
    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')][string]$CollisionAction = 'Prompt',
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumExpandedBytes = [long](Get-MsiReaderDefaults).ExtractionMaximumExpandedBytes,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumDecodedBytes = [long](Get-MsiReaderDefaults).ExtractionMaximumDecodedBytes
  )

  $Path = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
  $DestinationPath = [IO.Path]::TrimEndingDirectorySeparator((Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent))
  $SourceRoot = [IO.Path]::GetDirectoryName($Path)
  Assert-MsiFileSystemPath $Path
  Assert-MsiFileSystemPath $DestinationPath -Directory
  $Source = [IO.File]::OpenRead($Path)
  $Stage = $null
  try {
    $Files = Get-MsiExtractionPlan -Stream $Source -Name $Name
    $Selected = [Collections.Generic.List[object]]::new()
    $Reserved = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $Inputs = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $null = $Inputs.Add($Path)
    $Cabinets = [Collections.Generic.SortedList[int, object]]::new()
    $Total = 0L
    foreach ($Item in $Files) {
      $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $Item.Relative -CollisionAction $CollisionAction -ReservedPath $Reserved
      if (!$Target.ShouldWrite) { continue }
      $OriginalCase = ''
      if ($Target.Disposition -eq 'Overwrite' -and $Reserved.TryGetValue($Target.Path, [ref]$OriginalCase)) { $Target.Path = $OriginalCase }
      Assert-MsiFileSystemPath $Target.Path
      $null = $Reserved.Add($Target.Path)
      $Item.Target = $Target
      if ($Item.Size -gt $MaximumExpandedBytes - $Total) { throw 'The MSI extraction output limit was exceeded.' }
      $Total += $Item.Size
      $Disk = $Item.Disk
      if ($Disk.Source) { throw "MSI Media.Source redirects are unsupported (disk $($Disk.Id)); transforms and patches are not applied." }
      if ($Item.LoosePath) {
        $Item.InputPath = Resolve-SafeExtractionPath -DestinationPath $SourceRoot -RelativePath $Item.LoosePath
        $null = $Inputs.Add($Item.InputPath)
      } else {
        if (!$Cabinets.ContainsKey($Disk.Id)) {
          if (!$Disk.Cabinet) { throw "Compressed MSI file '$($Item.Id)' has no cabinet on disk $($Disk.Id)." }
          if ($Disk.Cabinet.StartsWith('#', [StringComparison]::Ordinal)) {
            $Disk.Stream = $Disk.Cabinet.Substring(1)
            Assert-MsiPathSegment $Disk.Stream
          } else {
            Assert-MsiPathSegment $Disk.Cabinet
            $Disk.Path = Resolve-SafeExtractionPath -DestinationPath $SourceRoot -RelativePath $Disk.Cabinet
            $null = $Inputs.Add($Disk.Path)
          }
          $Disk.Files = [Collections.Generic.List[object]]::new()
          $Cabinets.Add($Disk.Id, $Disk)
        }
        $Disk.Files.Add($Item)
      }
      $Selected.Add($Item)
    }
    if (!$Selected.Count) { return }
    foreach ($TargetPath in $Reserved) {
      if ($Inputs.Contains($TargetPath)) { throw "MSI extraction would overwrite source media: '$TargetPath'." }
      for ($Parent = [IO.Path]::GetDirectoryName($TargetPath); $Parent; $Parent = [IO.Path]::GetDirectoryName($Parent)) {
        if ($Reserved.Contains($Parent)) { throw "MSI outputs select a file as a directory: '$Parent'." }
      }
    }

    $Stage = New-TempFolder
    for ($Index = 0; $Index -lt $Selected.Count; $Index++) {
      $Item = $Selected[$Index]
      $Item.Stage = [IO.Path]::Combine($Stage, "file-$Index")
      if ($Item.InputPath) {
        Assert-MsiFileSystemPath $Item.InputPath
        Copy-MsiPayload -Source $Item.InputPath -Destination $Item.Stage -Size $Item.Size
      }
    }
    foreach ($Disk in $Cabinets.Values) {
      $CabinetPath = $Disk.Path
      if ($Disk.Stream) {
        $CabinetPath = [IO.Path]::Combine($Stage, "media-$($Disk.Id)")
        $StreamDefaults = Get-MsiReaderDefaults
        $null = Export-MsiStream -Stream $Source -Name $Disk.Stream -DestinationPath $CabinetPath `
          -MaximumBytes ([int]$StreamDefaults.StreamExportMaximumBytes) -MaximumReadBytes ([int]$StreamDefaults.StreamExportMaximumReadBytes)
      } else { Assert-MsiFileSystemPath $CabinetPath }
      $Cabinet = [IO.File]::OpenRead($CabinetPath)
      try {
        Export-MsiCabinetSelection -Cabinet $Cabinet -Files $Disk.Files -MaximumExpandedBytes $MaximumExpandedBytes -MaximumDecodedBytes $MaximumDecodedBytes
      } finally {
        $Cabinet.Dispose()
        if ($Disk.Stream) { [IO.File]::Delete($CabinetPath) }
      }
    }
    $Written = [Collections.Generic.List[string]]::new($Selected.Count)
    $StageRoot = [IO.Path]::GetPathRoot($Stage)
    $DestRoot = [IO.Path]::GetPathRoot($DestinationPath)
    $SameVolume = [string]::Equals($StageRoot, $DestRoot, [StringComparison]::OrdinalIgnoreCase)
    foreach ($Item in $Selected) {
      $TargetPath = $Item.Target.Path
      Assert-MsiFileSystemPath $TargetPath
      $Parent = [IO.Path]::GetDirectoryName($TargetPath)
      $null = [IO.Directory]::CreateDirectory($Parent)
      $StagedInfo = [IO.FileInfo]::new($Item.Stage)
      if ($StagedInfo.Length -ne $Item.Size) { throw "MSI payload size does not match File.FileSize: '$($Item.Stage)'." }
      if ($SameVolume) {
        [IO.File]::Move($Item.Stage, $TargetPath, $Item.Target.Disposition -eq 'Overwrite')
      } else {
        # Complete the copy beside its final path before replacing any existing file.
        $Temporary = [IO.Path]::Combine($Parent, [IO.Path]::GetRandomFileName())
        Copy-MsiPayload -Source $Item.Stage -Destination $Temporary -Size $Item.Size
        try { [IO.File]::Move($Temporary, $TargetPath, $Item.Target.Disposition -eq 'Overwrite') }
        finally { if ([IO.File]::Exists($Temporary)) { [IO.File]::Delete($Temporary) } }
      }
      $Written.Add($TargetPath)
    }
    return $Written.ToArray()
  } finally {
    $Source.Dispose()
    if ($Stage) { Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue }
  }
}

Export-ModuleMember -Function Expand-MsiManagedInstaller
