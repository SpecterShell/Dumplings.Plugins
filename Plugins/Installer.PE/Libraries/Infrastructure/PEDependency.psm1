# SPDX-License-Identifier: Apache-2.0
# Structure references: https://github.com/dotnet/dotnet

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
# Import-analysis reference: https://github.com/lucasg/Dependencies

$Script:DotNetRuntimeFrameworkPackageMap = @{
  'Microsoft.NETCore.App'        = 'Microsoft.DotNet.Runtime'
  'Microsoft.WindowsDesktop.App' = 'Microsoft.DotNet.DesktopRuntime'
  'Microsoft.AspNetCore.App'     = 'Microsoft.DotNet.AspNetCore'
}
$Script:DotNetSupportedDependencyMajors = 5..10
$Script:DotNetBundledRuntimeFileNames = @('hostfxr.dll', 'hostpolicy.dll', 'coreclr.dll', 'System.Private.CoreLib.dll')
$Script:DotNetAppHostPlaceholder = 'c3ab8ff13720e8ad9047dd39466b3c8974e592c2fa383d4a3960714caef0c4f2'
$Script:DotNetAppHostPlaceholderBytes = [Text.Encoding]::UTF8.GetBytes($Script:DotNetAppHostPlaceholder)
$Script:InstallerPEDefaultsFile = Join-Path $PSScriptRoot '../../Defaults.psd1'
$Script:InstallerPEPackageDefaults = if (Test-Path -LiteralPath $Script:InstallerPEDefaultsFile -PathType Leaf) {
  Import-PowerShellDataFile -LiteralPath $Script:InstallerPEDefaultsFile
} else {
  @{
    DotNetAppHostMaximumBindingLength       = 1024
    DotNetAppHostMaxFileBytes               = 536870912
    DotNetAppHostStringEvidenceMaxFileBytes = 268435456
    DotNetAppHostMaxDllMatches              = 4096
    DotNetBundleMaximumEntries              = 100000
    DotNetBundleMaximumRuntimeConfigBytes   = 10485760
  }
}
$Script:InstallerPEActiveDefaults = $Script:InstallerPEPackageDefaults.Clone()

function Get-InstallerPEDefaults {
  <#
  .SYNOPSIS
    Return the active configurable scanning and bundle limits for Installer.PE.
  #>
  [OutputType([hashtable])]
  param ()
  return $Script:InstallerPEActiveDefaults
}

function Set-InstallerPEDefaults {
  <#
  .SYNOPSIS
    Apply plugin configuration overrides to Installer.PE defaults and return the previous snapshot.
  .PARAMETER Configuration
    Optional key-value overrides matching Installer.PE Defaults.psd1 keys.
  #>
  [OutputType([hashtable])]
  param ([AllowNull()][Collections.IDictionary]$Configuration)
  $Previous = $Script:InstallerPEActiveDefaults.Clone()
  $Next = $Script:InstallerPEPackageDefaults.Clone()
  if ($null -ne $Configuration) {
    foreach ($Key in $Script:InstallerPEPackageDefaults.Keys) {
      if ($Configuration.Contains($Key) -and $null -ne $Configuration[$Key]) {
        $Next[$Key] = $Configuration[$Key]
      }
    }
  }
  $Script:InstallerPEActiveDefaults = $Next
  return $Previous
}

$Script:DotNetBundleHeaderSignature = [byte[]](
  0x8b, 0x12, 0x02, 0xb9, 0x6a, 0x61, 0x20, 0x38,
  0x72, 0x7b, 0x93, 0x02, 0x14, 0xd7, 0xa0, 0x32,
  0x13, 0xf5, 0xb9, 0xe6, 0xef, 0xae, 0x33, 0x18,
  0xee, 0x3b, 0x2d, 0xce, 0x24, 0xb3, 0x6a, 0xae
)
$Script:DotNetHostStringMarkers = [byte[][]]@(
  [Text.Encoding]::ASCII.GetBytes('hostfxr')
  [Text.Encoding]::Unicode.GetBytes('hostfxr')
  [Text.Encoding]::ASCII.GetBytes('.runtimeconfig.json')
  [Text.Encoding]::Unicode.GetBytes('.runtimeconfig.json')
)

function Import-PEDependencyReader {
  if (([System.Management.Automation.PSTypeName]'Dumplings.InstallerPE.DotNetAppHostReader').Type) { return }
  $Source = Join-Path $PSScriptRoot '../../Source/Managed/PEDependencyReader.cs'
  $null = Import-InstallerManagedSource -Path $Source -TypeName 'Dumplings.InstallerPE.DotNetAppHostReader'
}

function Resolve-PortableVCRedistRuntime {
  <#
  .SYNOPSIS
    Map an imported DLL to a Visual C++ runtime generation
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][string]$DllName)
  $Name = [IO.Path]::GetFileName($DllName).ToLowerInvariant()
  switch -Regex ($Name) {
    '^(msvcr80|msvcp80|atl80|mfc80.*|mfcm80.*)\.dll$' { '2005'; break }
    '^(msvcr90|msvcp90|atl90|mfc90.*|mfcm90.*)\.dll$' { '2008'; break }
    '^(msvcr100|msvcp100|mfc100.*|mfcm100.*|vcomp100)\.dll$' { '2010'; break }
    '^(msvcr110|msvcp110|mfc110.*|mfcm110.*|vcomp110)\.dll$' { '2012'; break }
    '^(msvcr120|msvcp120|mfc120.*|mfcm120.*|vcomp120)\.dll$' { '2013'; break }
    '^(vcruntime140.*|msvcp140.*|concrt140|mfc140.*|mfcm140.*|vcomp140|vccorlib140.*)\.dll$' { '2015+'; break }
    default { $null }
  }
}

function Test-PortableUcrtImport {
  <#
  .SYNOPSIS
    Test whether an imported DLL belongs to the Universal C Runtime
  #>
  [OutputType([bool])]
  param ([Parameter(Mandatory)][string]$DllName)
  $Name = [IO.Path]::GetFileName($DllName).ToLowerInvariant()
  return $Name -eq 'ucrtbase.dll' -or $Name -like 'api-ms-win-crt-*.dll'
}

function Get-PortableVCRedistPackageIdentifier {
  <#
  .SYNOPSIS
    Build a concrete WinGet VCRedist package identifier
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][ValidateSet('2005', '2008', '2010', '2012', '2013', '2015+')][string]$RuntimeVersion,
    [Parameter(Mandatory)][ValidateSet('x86', 'x64', 'arm', 'arm64')][string]$Architecture
  )
  # winget-pkgs does not publish an ARM32 Visual C++ redistributable package.
  # Preserve the import as evidence and let the caller emit a focused warning
  # instead of fabricating a Microsoft.VCRedist.*.arm dependency identifier.
  if ($Architecture -eq 'arm') { return $null }
  if ($Architecture -eq 'arm64' -and $RuntimeVersion -ne '2015+') { return $null }
  return "Microsoft.VCRedist.$RuntimeVersion.$Architecture"
}

function Get-PEDotNetAppHostBindingCandidateFromStream {
  <#
  .SYNOPSIS
    Find bounded apphost DLL binding candidates without buffering the PE image
  #>
  [OutputType([string[]])]
  param ([Parameter(Mandatory)][System.IO.Stream]$Stream)
  Import-PEDependencyReader
  $Defaults = $Script:InstallerPEActiveDefaults
  $Scan = [Dumplings.InstallerPE.DotNetAppHostReader]::ScanHost(
    $Stream, [byte[]]::new(0), [byte[]]::new(0), [int]$Defaults.DotNetAppHostMaximumBindingLength, [int]$Defaults.DotNetAppHostMaxDllMatches, $false, 0, $true)
  return @($Scan.CandidateBoundAssemblyPaths)
}

function Read-PERuntimeConfig {
  <#
  .SYNOPSIS
    Read a .NET runtimeconfig JSON file
  .PARAMETER Path
    The runtimeconfig.json path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The runtimeconfig.json path')]
    [string]$Path
  )

  $File = Get-Item -LiteralPath $Path -Force
  $Content = Get-Content -LiteralPath $File.FullName -Raw -Encoding UTF8
  if ([string]::IsNullOrWhiteSpace($Content)) { return $null }
  $Json = $Content | ConvertFrom-Json
  [pscustomobject]@{
    Path = $File.FullName
    Json = $Json
  }
}

function Find-PEBytePattern {
  <#
  .SYNOPSIS
    Find all offsets of a byte pattern inside a byte array
  .PARAMETER Bytes
    The byte array to search
  .PARAMETER Pattern
    The byte pattern to find
  #>
  [OutputType([int[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The byte array to search')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The byte pattern to find')]
    [byte[]]$Pattern
  )

  @(Find-BinaryPattern -Bytes $Bytes -Pattern $Pattern) | ForEach-Object { [int]$_ }
}

function Read-PE7BitEncodedLength {
  <#
  .SYNOPSIS
    Read the 7-bit string length format used by .NET bundle manifests
  .PARAMETER Bytes
    The bundle byte array
  .PARAMETER Offset
    The offset to read from
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The bundle byte array')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The offset to read from')]
    [int]$Offset
  )

  if ($Offset -lt 0 -or $Offset -ge $Bytes.Count) { return $null }

  $FirstByte = [int]$Bytes[$Offset]
  if (($FirstByte -band 0x80) -eq 0) {
    return [pscustomobject]@{ Length = $FirstByte; BytesRead = 1 }
  }

  if ($Offset + 1 -ge $Bytes.Count) { return $null }
  $SecondByte = [int]$Bytes[$Offset + 1]
  if (($SecondByte -band 0x80) -ne 0) { return $null }

  [pscustomobject]@{
    Length    = (($SecondByte -shl 7) -bor ($FirstByte -band 0x7F))
    BytesRead = 2
  }
}

function Read-PEBundleString {
  <#
  .SYNOPSIS
    Read a length-prefixed UTF-8 bundle manifest string
  .PARAMETER Bytes
    The bundle byte array
  .PARAMETER Offset
    The offset to read from
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The bundle byte array')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The offset to read from')]
    [int]$Offset
  )

  $LengthInfo = Read-PE7BitEncodedLength -Bytes $Bytes -Offset $Offset
  if (-not $LengthInfo -or $LengthInfo.Length -le 0) { return $null }

  $StringOffset = $Offset + $LengthInfo.BytesRead
  if ($StringOffset + $LengthInfo.Length -gt $Bytes.Count) { return $null }

  [pscustomobject]@{
    Value     = [System.Text.Encoding]::UTF8.GetString($Bytes, $StringOffset, $LengthInfo.Length)
    BytesRead = $LengthInfo.BytesRead + $LengthInfo.Length
  }
}

function Read-PEDotNetBundleBinaryString {
  <#
  .SYNOPSIS
    Read one BinaryWriter-compatible UTF-8 string from a .NET bundle manifest.
  .PARAMETER Reader
    Binary reader positioned at the seven-bit encoded byte length.
  .PARAMETER MaximumBytes
    Maximum accepted UTF-8 byte length.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][System.IO.BinaryReader]$Reader,
    [ValidateRange(1, 1048576)][int]$MaximumBytes = 32768
  )

  $Length = 0
  $Shift = 0
  $Terminated = $false
  for ($Index = 0; $Index -lt 5; $Index++) {
    $Value = $Reader.ReadByte()
    $Length = $Length -bor (($Value -band 0x7F) -shl $Shift)
    if (($Value -band 0x80) -eq 0) { $Terminated = $true; break }
    $Shift += 7
  }
  if (-not $Terminated -or $Length -lt 0 -or $Length -gt $MaximumBytes) { throw 'The .NET bundle contains an invalid string length.' }
  $Bytes = $Reader.ReadBytes($Length)
  if ($Bytes.Count -ne $Length) { throw 'The .NET bundle string is truncated.' }
  return [Text.Encoding]::UTF8.GetString($Bytes)
}

function Read-PEDotNetBundleEntryInfo {
  <#
  .SYNOPSIS
    Parse validated file entries from a .NET single-file bundle manifest.
  .PARAMETER Stream
    Caller-owned seekable stream containing the bundle.
  .PARAMETER HeaderOffset
    Absolute offset of the bundle header.
  .PARAMETER MaximumEntries
    Maximum accepted embedded-file count.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][System.IO.Stream]$Stream,
    [Parameter(Mandatory)][long]$HeaderOffset,
    [ValidateRange(1, 1000000)][int]$MaximumEntries = [int]$Script:InstallerPEActiveDefaults.DotNetBundleMaximumEntries
  )

  Import-PEDependencyReader
  $NativeEntries = [Dumplings.InstallerPE.DotNetAppHostReader]::ReadBundleEntries($Stream, $HeaderOffset, $MaximumEntries, $true)
  $Entries = [System.Collections.Generic.List[object]]::new($NativeEntries.Length)
  foreach ($Item in $NativeEntries) {
    $Entries.Add([pscustomobject]@{
        RelativePath   = $Item.RelativePath
        Offset         = $Item.Offset
        Size           = $Item.Size
        CompressedSize = $Item.CompressedSize
        Type           = $Item.Type
      })
  }
  return $Entries.ToArray()
}

function ConvertFrom-NativeDotNetBundleHeader {
  param ([AllowNull()]$Native)
  if ($null -eq $Native) { return $null }
  $Entries = [System.Collections.Generic.List[object]]::new($Native.Entries.Length)
  foreach ($Item in $Native.Entries) {
    $Entries.Add([pscustomobject]@{
        RelativePath   = $Item.RelativePath
        Offset         = $Item.Offset
        Size           = $Item.Size
        CompressedSize = $Item.CompressedSize
        Type           = $Item.Type
      })
  }
  [pscustomobject]@{
    HeaderOffset            = $Native.HeaderOffset
    SignatureOffset         = $Native.SignatureOffset
    MajorVersion            = $Native.MajorVersion
    MinorVersion            = $Native.MinorVersion
    EmbeddedFileCount       = $Native.EmbeddedFileCount
    BundleId                = $Native.BundleId
    DepsJsonOffset          = $Native.DepsJsonOffset
    DepsJsonSize            = $Native.DepsJsonSize
    RuntimeConfigJsonOffset = $Native.RuntimeConfigJsonOffset
    RuntimeConfigJsonSize   = $Native.RuntimeConfigJsonSize
    RuntimeConfigJson       = $Native.RuntimeConfigJson
    Flags                   = $Native.Flags
    IsNetCoreApp3CompatMode = $Native.IsNetCoreApp3CompatMode
    Entries                 = $Entries.ToArray()
  }
}

function Get-PEDotNetBundleInfo {
  <#
  .SYNOPSIS
    Read .NET single-file bundle header evidence from an apphost
  .PARAMETER Path
    The PE file path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Path', HelpMessage = 'The PE file path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream', HelpMessage = 'The caller-owned PE stream')][System.IO.Stream]$Stream
  )

  Import-PEDependencyReader
  $Defaults = $Script:InstallerPEActiveDefaults
  $OwnsStream = $PSCmdlet.ParameterSetName -eq 'Path'
  if ($OwnsStream) {
    $File = Get-Item -LiteralPath $Path -Force
    $Stream = [IO.File]::Open($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
  }
  if ($Stream.Length -gt [long]$Defaults.DotNetAppHostMaxFileBytes) { if ($OwnsStream) { $Stream.Dispose() }; return $null }

  try {
    $SigOffsets = @(Find-BinaryPattern -Stream $Stream -Pattern $Script:DotNetBundleHeaderSignature -Maximum 16)
    if ($SigOffsets.Count -eq 0) { return $null }
    $Native = [Dumplings.InstallerPE.DotNetAppHostReader]::ReadBundleFromSignatureOffsets(
      $Stream, [long[]]$SigOffsets, [int]$Defaults.DotNetBundleMaximumEntries, [long]$Defaults.DotNetBundleMaximumRuntimeConfigBytes, $true)
    return ConvertFrom-NativeDotNetBundleHeader -Native $Native
  } finally {
    if ($OwnsStream) { $Stream.Dispose() }
  }
}

function Get-PERuntimeConfigPath {
  <#
  .SYNOPSIS
    Find a runtimeconfig sidecar for a PE file
  .PARAMETER Path
    The PE file path
  .PARAMETER RelatedFile
    Related sidecar files
  .PARAMETER AppPath
    The managed app path resolved from apphost binding
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path,

    [Parameter(HelpMessage = 'Related sidecar files')]
    [string[]]$RelatedFile = @(),

    [Parameter(HelpMessage = 'The managed app path resolved from apphost binding')]
    [AllowNull()]
    [string]$AppPath
  )

  # A bound managed assembly determines the preferred sidecar basename. The
  # outer host basename remains a fallback for conventional apphost layouts.
  $CandidateBases = [System.Collections.Generic.List[psobject]]::new()
  if (-not [string]::IsNullOrWhiteSpace($AppPath)) {
    try {
      $AppFile = Get-Item -LiteralPath $AppPath -Force -ErrorAction SilentlyContinue
      if ($AppFile) {
        $CandidateBases.Add([pscustomobject]@{
            DirectoryName = $AppFile.DirectoryName
            BaseName      = [System.IO.Path]::GetFileNameWithoutExtension($AppFile.Name)
          })
      }
    } catch {
    }
  }

  $File = Get-Item -LiteralPath $Path -Force
  $CandidateBases.Add([pscustomobject]@{
      DirectoryName = $File.DirectoryName
      BaseName      = [System.IO.Path]::GetFileNameWithoutExtension($File.Name)
    })

  foreach ($CandidateBase in $CandidateBases) {
    $RuntimeConfigName = "$($CandidateBase.BaseName).runtimeconfig.json"
    $AdjacentPath = Join-Path -Path $CandidateBase.DirectoryName -ChildPath $RuntimeConfigName
    if (Test-Path -LiteralPath $AdjacentPath -PathType Leaf) {
      return (Get-Item -LiteralPath $AdjacentPath -Force).FullName
    }
  }

  foreach ($Related in @($RelatedFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
    try {
      $RelatedFileInfo = Get-Item -LiteralPath $Related -Force
      foreach ($CandidateBase in $CandidateBases) {
        $RuntimeConfigName = "$($CandidateBase.BaseName).runtimeconfig.json"
        if ($RelatedFileInfo.Name -ieq $RuntimeConfigName) { return $RelatedFileInfo.FullName }
      }
    } catch {
      continue
    }
  }

  return $null
}

function Resolve-PEDotNetAppHostBoundAssemblyPath {
  <#
  .SYNOPSIS
    Resolve an apphost-bound managed DLL path using host-relative rules
  .PARAMETER HostFile
    The apphost file
  .PARAMETER BoundAssemblyRelativePath
    The apphost-bound managed DLL relative path
  .PARAMETER RelatedFile
    Related PE and sidecar files
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The apphost file')]
    [System.IO.FileInfo]$HostFile,

    [Parameter(Mandatory, HelpMessage = 'The apphost-bound managed DLL relative path')]
    [string]$BoundAssemblyRelativePath,

    [Parameter(HelpMessage = 'Related PE and sidecar files')]
    [string[]]$RelatedFile = @()
  )

  # Apphost bindings are application-relative paths. Reject rooted values before
  # resolving adjacent or caller-supplied related files.
  if ([string]::IsNullOrWhiteSpace($BoundAssemblyRelativePath)) { return $null }
  if ([System.IO.Path]::IsPathRooted($BoundAssemblyRelativePath)) { return $null }

  $NormalizedRelativePath = $BoundAssemblyRelativePath -replace '/', [System.IO.Path]::DirectorySeparatorChar
  $CandidatePath = Join-Path -Path $HostFile.DirectoryName -ChildPath $NormalizedRelativePath
  if (Test-Path -LiteralPath $CandidatePath -PathType Leaf) {
    return (Get-Item -LiteralPath $CandidatePath -Force).FullName
  }

  $ComparableRelativePath = ($BoundAssemblyRelativePath -replace '\\', '/').TrimStart('/').ToLowerInvariant()
  foreach ($Related in @($RelatedFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
    try {
      $RelatedFileInfo = Get-Item -LiteralPath $Related -Force
      if ($RelatedFileInfo.Name -ieq ([System.IO.Path]::GetFileName($BoundAssemblyRelativePath))) {
        return $RelatedFileInfo.FullName
      }
      $RelatedComparable = ($RelatedFileInfo.FullName -replace '\\', '/').ToLowerInvariant()
      if ($RelatedComparable.EndsWith("/$ComparableRelativePath")) {
        return $RelatedFileInfo.FullName
      }
    } catch {
      continue
    }
  }

  return $null
}

function Get-PEDotNetAppHostBindingCandidate {
  <#
  .SYNOPSIS
    Find candidate apphost-bound DLL strings in a patched apphost image
  .PARAMETER Bytes
    The apphost byte array
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The apphost byte array')]
    [byte[]]$Bytes
  )

  Import-PEDependencyReader
  return @([Dumplings.InstallerPE.DotNetAppHostReader]::FindBindingCandidatesFromBuffer($Bytes, [int]$Script:InstallerPEActiveDefaults.DotNetAppHostMaximumBindingLength))
}

function Get-PEDotNetAppHostInfoInternal {
  param (
    [Parameter(Mandatory)][string]$Path,
    [string[]]$RelatedFile = @(),
    [Parameter(Mandatory)][psobject]$ArchitectureInfo,
    [switch]$IncludeStringEvidence
  )

  $Defaults = $Script:InstallerPEActiveDefaults
  $File = Get-Item -LiteralPath $Path -Force
  # Apphost is a native executable. Managed DLLs and oversized binaries use
  # their direct CLR/runtimeconfig evidence instead of a full host scan.
  if ($ArchitectureInfo.FileKind -ne 'Executable' -or $ArchitectureInfo.IsManaged -or $File.Length -gt [long]$Defaults.DotNetAppHostMaxFileBytes) {
    $Info = [pscustomobject]@{
      IsAppHost                   = $false
      IsBound                     = $false
      IsUnboundTemplate           = $false
      BoundAssemblyRelativePath   = $null
      BoundAssemblyPath           = $null
      BoundAssemblyIsManaged      = $false
      CandidateBoundAssemblyPaths = @()
      PlaceholderOffset           = $null
      BundleInfo                  = $null
    }
    return [pscustomobject]@{ Info = $Info; HasStringEvidence = $false }
  }

  Import-PEDependencyReader
  $HostStream = [IO.File]::Open($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
  try {
    # Single streaming pass inspects placeholder, bundle signatures, .dll candidates, and apphost string markers.
    $Scan = [Dumplings.InstallerPE.DotNetAppHostReader]::ScanHost(
      $HostStream, $Script:DotNetAppHostPlaceholderBytes, $Script:DotNetBundleHeaderSignature,
      [int]$Defaults.DotNetAppHostMaximumBindingLength, [int]$Defaults.DotNetAppHostMaxDllMatches,
      $IncludeStringEvidence.IsPresent, [long]$Defaults.DotNetAppHostStringEvidenceMaxFileBytes, $true)
    $PlaceholderOffset = $Scan.PlaceholderOffset
    $BundleInfo = if ($Scan.BundleSignatureOffsets.Length -gt 0) {
      $NativeBundle = [Dumplings.InstallerPE.DotNetAppHostReader]::ReadBundleFromSignatureOffsets(
        $HostStream, $Scan.BundleSignatureOffsets, [int]$Defaults.DotNetBundleMaximumEntries, [long]$Defaults.DotNetBundleMaximumRuntimeConfigBytes, $true)
      ConvertFrom-NativeDotNetBundleHeader -Native $NativeBundle
    } else { $null }
    $Candidates = @($Scan.CandidateBoundAssemblyPaths)
    $HasStringEvidence = [bool]$Scan.HasAppHostStringEvidence
  } finally { $HostStream.Dispose() }

  $ManagedCandidate = $null
  foreach ($Candidate in $Candidates) {
    $ResolvedPath = Resolve-PEDotNetAppHostBoundAssemblyPath -HostFile $File -BoundAssemblyRelativePath $Candidate -RelatedFile $RelatedFile
    if (-not $ResolvedPath) { continue }
    $ResolvedPEFile = Get-PEFileIfValid -Path $ResolvedPath
    if (-not $ResolvedPEFile) { continue }
    if ($null -ne (Get-PEClrHeader -Path $ResolvedPEFile.FullName)) {
      $ManagedCandidate = [pscustomobject]@{
        RelativePath = $Candidate
        Path         = $ResolvedPEFile.FullName
        IsManaged    = $true
      }
      break
    }
  }

  $Info = [pscustomobject]@{
    IsAppHost                   = $null -ne $ManagedCandidate -or $null -ne $BundleInfo -or $null -ne $PlaceholderOffset
    IsBound                     = $null -ne $ManagedCandidate
    IsUnboundTemplate           = $null -ne $PlaceholderOffset
    BoundAssemblyRelativePath   = if ($ManagedCandidate) { $ManagedCandidate.RelativePath } else { $null }
    BoundAssemblyPath           = if ($ManagedCandidate) { $ManagedCandidate.Path } else { $null }
    BoundAssemblyIsManaged      = if ($ManagedCandidate) { $ManagedCandidate.IsManaged } else { $false }
    CandidateBoundAssemblyPaths = @($Candidates)
    PlaceholderOffset           = $PlaceholderOffset
    BundleInfo                  = $BundleInfo
  }
  return [pscustomobject]@{ Info = $Info; HasStringEvidence = $HasStringEvidence }
}

function Get-PEDotNetAppHostInfo {
  <#
  .SYNOPSIS
    Read .NET apphost binding evidence without executing the host
  .PARAMETER Path
    The PE file path
  .PARAMETER RelatedFile
    Related PE and sidecar files
  .PARAMETER ArchitectureInfo
    Architecture information for the PE file
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path,

    [Parameter(HelpMessage = 'Related PE and sidecar files')]
    [string[]]$RelatedFile = @(),

    [Parameter(Mandatory, HelpMessage = 'Architecture information for the PE file')]
    [psobject]$ArchitectureInfo
  )

  (Get-PEDotNetAppHostInfoInternal -Path $Path -RelatedFile $RelatedFile -ArchitectureInfo $ArchitectureInfo).Info
}

function Get-PEDotNetBundledRuntimeFile {
  <#
  .SYNOPSIS
    Find .NET runtime marker files that indicate a bundled runtime
  .PARAMETER Path
    The PE file path
  .PARAMETER RelatedFile
    Related sidecar files
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path,

    [Parameter(HelpMessage = 'Related sidecar files')]
    [string[]]$RelatedFile = @()
  )

  $File = Get-Item -LiteralPath $Path -Force
  $MarkerPaths = [System.Collections.Generic.List[string]]::new()
  foreach ($MarkerName in $Script:DotNetBundledRuntimeFileNames) {
    $CandidatePath = Join-Path -Path $File.DirectoryName -ChildPath $MarkerName
    if (Test-Path -LiteralPath $CandidatePath -PathType Leaf) {
      $MarkerPaths.Add((Get-Item -LiteralPath $CandidatePath -Force).FullName)
    }
  }

  foreach ($Related in @($RelatedFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
    try {
      $RelatedFileInfo = Get-Item -LiteralPath $Related -Force
      if ($RelatedFileInfo.Name -iin $Script:DotNetBundledRuntimeFileNames) {
        $MarkerPaths.Add($RelatedFileInfo.FullName)
      }
    } catch {
      continue
    }
  }

  @($MarkerPaths | Sort-Object -Unique)
}

function Get-PERelatedSameNameManagedDll {
  <#
  .SYNOPSIS
    Find a same-name managed DLL sidecar for a PE apphost
  .PARAMETER Path
    The PE file path
  .PARAMETER RelatedFile
    Related sidecar files
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path,

    [Parameter(HelpMessage = 'Related sidecar files')]
    [string[]]$RelatedFile = @()
  )

  $File = Get-Item -LiteralPath $Path -Force
  $DllName = "$([System.IO.Path]::GetFileNameWithoutExtension($File.Name)).dll"
  $AdjacentPath = Join-Path -Path $File.DirectoryName -ChildPath $DllName
  if (Test-Path -LiteralPath $AdjacentPath -PathType Leaf) {
    $Dll = Get-PEFileIfValid -Path $AdjacentPath
    if ($Dll -and (Get-PEClrHeader -Path $Dll.FullName)) { return $Dll.FullName }
  }

  foreach ($Related in @($RelatedFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
    try {
      $RelatedFileInfo = Get-Item -LiteralPath $Related -Force
      if ($RelatedFileInfo.Name -ieq $DllName) {
        $Dll = Get-PEFileIfValid -Path $RelatedFileInfo.FullName
        if ($Dll -and (Get-PEClrHeader -Path $Dll.FullName)) { return $Dll.FullName }
      }
    } catch {
      continue
    }
  }

  return $null
}

function Test-PENativeAppHostStringEvidence {
  <#
  .SYNOPSIS
    Check bounded strings for .NET apphost-related markers
  .PARAMETER Path
    The PE file path
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path
  )

  $File = Get-Item -LiteralPath $Path -Force
  if ($File.Length -gt [long]$Script:InstallerPEActiveDefaults.DotNetAppHostStringEvidenceMaxFileBytes) { return $false }

  Import-InstallerInfrastructure
  $Stream = [IO.File]::Open($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
  try {
    return [Dumplings.InstallerInfrastructure.PatternSearch]::ContainsAnyStream($Stream, $Script:DotNetHostStringMarkers, 0, 0, $true)
  } finally { $Stream.Dispose() }
}

function ConvertFrom-PERuntimeConfigFramework {
  <#
  .SYNOPSIS
    Convert runtimeconfig framework entries to dependency evidence
  .PARAMETER Framework
    A runtimeconfig framework object
  .PARAMETER Included
    Indicates whether the framework was listed in includedFrameworks
  .PARAMETER Warnings
    A list that receives warnings
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'A runtimeconfig framework object')]
    [psobject]$Framework,

    [Parameter(HelpMessage = 'Indicates whether the framework was listed in includedFrameworks')]
    [switch]$Included,

    [Parameter(Mandatory, HelpMessage = 'A list that receives warnings')]
    [AllowEmptyCollection()]
    [System.Collections.Generic.List[string]]$Warnings
  )

  $Name = [string]$Framework.name
  $Version = [string]$Framework.version
  $Major = $null
  if ($Version -match '^(?<Major>\d+)') {
    $Major = [int]$Matches.Major
  }

  # Map only framework names and major versions represented by public WinGet
  # runtime packages; retain unsupported entries as explicit review warnings.
  $PackagePrefix = $Script:DotNetRuntimeFrameworkPackageMap[$Name]
  $PackageIdentifier = if ($PackagePrefix -and $Major -in $Script:DotNetSupportedDependencyMajors) { "$PackagePrefix.$Major" } else { $null }
  if (-not $PackagePrefix) {
    $Warnings.Add("Unknown .NET runtimeconfig framework '$Name' was found; dependency mapping requires manual review.")
  } elseif ($Major -notin $Script:DotNetSupportedDependencyMajors) {
    $Warnings.Add("Runtimeconfig framework '$Name' version '$Version' is outside the supported Microsoft.DotNet dependency majors 5-10.")
  }

  [pscustomobject]@{
    Name              = $Name
    Version           = $Version
    MajorVersion      = $Major
    IsIncluded        = $Included.IsPresent
    PackageIdentifier = $PackageIdentifier
    MinimumVersion    = if ($Version) { $Version } else { $null }
  }
}

function Get-PEDotNetRuntimeInfo {
  <#
  .SYNOPSIS
    Read static .NET runtime dependency evidence for a PE file
  .PARAMETER Path
    The PE file path
  .PARAMETER RelatedFile
    Related PE and sidecar files
  .PARAMETER ArchitectureInfo
    Architecture information for the PE file
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path,

    [Parameter(HelpMessage = 'Related PE and sidecar files')]
    [string[]]$RelatedFile = @(),

    [Parameter(Mandatory, HelpMessage = 'Architecture information for the PE file')]
    [psobject]$ArchitectureInfo
  )

  $Warnings = [System.Collections.Generic.List[string]]::new()
  $File = Get-Item -LiteralPath $Path -Force
  # Runtimeconfig is authoritative whether adjacent to a bound app DLL, beside
  # the host, or embedded in a validated single-file bundle.
  $AppHostScan = Get-PEDotNetAppHostInfoInternal -Path $File.FullName -RelatedFile $RelatedFile -ArchitectureInfo $ArchitectureInfo -IncludeStringEvidence
  $AppHostInfo = $AppHostScan.Info
  $RuntimeConfigPath = Get-PERuntimeConfigPath -Path $File.FullName -RelatedFile $RelatedFile -AppPath $AppHostInfo.BoundAssemblyPath
  $RuntimeConfig = if ($RuntimeConfigPath) {
    try {
      Read-PERuntimeConfig -Path $RuntimeConfigPath
    } catch {
      $Warnings.Add("Failed to parse .NET runtimeconfig '$RuntimeConfigPath': $($_.Exception.Message)")
      $null
    }
  } else {
    $null
  }
  if (-not $RuntimeConfig -and $AppHostInfo.BundleInfo -and -not [string]::IsNullOrWhiteSpace($AppHostInfo.BundleInfo.RuntimeConfigJson)) {
    try {
      $RuntimeConfig = [pscustomobject]@{
        Path = "bundle:$($File.FullName)"
        Json = $AppHostInfo.BundleInfo.RuntimeConfigJson | ConvertFrom-Json
      }
    } catch {
      $Warnings.Add("Failed to parse embedded .NET bundle runtimeconfig in '$($File.FullName)': $($_.Exception.Message)")
    }
  }
  $BundledRuntimeFiles = @(Get-PEDotNetBundledRuntimeFile -Path $File.FullName -RelatedFile $RelatedFile)
  $SameNameManagedDll = Get-PERelatedSameNameManagedDll -Path $File.FullName -RelatedFile $RelatedFile
  $HasAppHostStringEvidence = $AppHostScan.HasStringEvidence
  $IsDotNetAppHost = (-not $ArchitectureInfo.IsManaged -and $ArchitectureInfo.FileKind -eq 'Executable' -and ($AppHostInfo.IsBound -or $AppHostInfo.BundleInfo -or ($RuntimeConfig -and ($SameNameManagedDll -or $HasAppHostStringEvidence))))

  $Frameworks = [System.Collections.Generic.List[psobject]]::new()
  $IncludedFrameworks = [System.Collections.Generic.List[psobject]]::new()
  if ($RuntimeConfig -and $RuntimeConfig.Json.runtimeOptions) {
    foreach ($Framework in @($RuntimeConfig.Json.runtimeOptions.framework)) {
      if ($Framework) { $Frameworks.Add((ConvertFrom-PERuntimeConfigFramework -Framework $Framework -Warnings $Warnings)) }
    }
    foreach ($Framework in @($RuntimeConfig.Json.runtimeOptions.frameworks)) {
      if ($Framework) { $Frameworks.Add((ConvertFrom-PERuntimeConfigFramework -Framework $Framework -Warnings $Warnings)) }
    }
    foreach ($Framework in @($RuntimeConfig.Json.runtimeOptions.includedFrameworks)) {
      if ($Framework) { $IncludedFrameworks.Add((ConvertFrom-PERuntimeConfigFramework -Framework $Framework -Included -Warnings $Warnings)) }
    }
  }

  # includedFrameworks and core host/runtime files prove self-contained output;
  # recommending a shared runtime in that case would be redundant.
  $IsRuntimeBundled = $BundledRuntimeFiles.Count -gt 0 -or $IncludedFrameworks.Count -gt 0
  $DependencyCandidates = if ($IsRuntimeBundled) { @() } else { @($Frameworks | Where-Object { $_.PackageIdentifier }) }
  # Desktop and ASP.NET runtime packages include the base runtime of the same
  # major, so suppress the weaker Microsoft.NETCore.App recommendation.
  $SpecificMajorVersions = @($DependencyCandidates | Where-Object { $_.Name -in @('Microsoft.WindowsDesktop.App', 'Microsoft.AspNetCore.App') } | Select-Object -ExpandProperty MajorVersion -Unique)
  $DependencyCandidates = @($DependencyCandidates | Where-Object {
      -not ($_.Name -eq 'Microsoft.NETCore.App' -and $_.MajorVersion -in $SpecificMajorVersions)
    })

  $DependencyGroups = @($DependencyCandidates | Group-Object -Property PackageIdentifier)
  $RecommendedDependencies = foreach ($Group in $DependencyGroups) {
    $VersionRecords = @($Group.Group | Where-Object { $_.MinimumVersion } | ForEach-Object -Process {
        $RawVersion = [string]$_.MinimumVersion
        $ComparableVersion = $null
        try {
          $ComparableVersion = [version](($RawVersion -split '-', 2)[0])
        } catch {
          $ComparableVersion = $null
        }
        [pscustomobject]@{
          Raw        = $RawVersion
          Comparable = $ComparableVersion
        }
      })
    $ComparableVersions = @($VersionRecords | Where-Object { $_.Comparable })
    $MinimumVersion = if ($ComparableVersions.Count -gt 0) {
      @($ComparableVersions | Sort-Object -Property Comparable -Descending | Select-Object -First 1)[0].Raw
    } elseif ($VersionRecords.Count -gt 0) {
      @($VersionRecords | Sort-Object -Property Raw -Descending | Select-Object -First 1)[0].Raw
    } else {
      $null
    }
    if ($MinimumVersion) {
      [pscustomobject]@{ PackageIdentifier = $Group.Name; MinimumVersion = $MinimumVersion }
    } else {
      [pscustomobject]@{ PackageIdentifier = $Group.Name }
    }
  }

  if (-not $RuntimeConfig -and $ArchitectureInfo.IsManaged -and $ArchitectureInfo.FileKind -eq 'Dll' -and $ArchitectureInfo.TargetFramework -and $ArchitectureInfo.TargetFramework.FrameworkName -eq '.NETCoreApp' -and $ArchitectureInfo.TargetFramework.VersionObject.Major -ge 5) {
    $Warnings.Add("Managed .NET $($ArchitectureInfo.TargetFramework.Version) DLL has no runtimeconfig sidecar; inspect the application host/runtimeconfig before adding .NET runtime dependencies.")
  }

  [pscustomobject]@{
    Path                            = $File.FullName
    RuntimeConfigPath               = if ($RuntimeConfig) { $RuntimeConfig.Path } else { $null }
    HasRuntimeConfig                = $null -ne $RuntimeConfig
    IsDotNetAppHost                 = [bool]$IsDotNetAppHost
    AppHostInfo                     = $AppHostInfo
    BoundAssemblyPath               = $AppHostInfo.BoundAssemblyPath
    BoundAssemblyRelativePath       = $AppHostInfo.BoundAssemblyRelativePath
    SameNameManagedDll              = $SameNameManagedDll
    HasAppHostStringEvidence        = [bool]$HasAppHostStringEvidence
    IsRuntimeBundled                = [bool]$IsRuntimeBundled
    BundledRuntimeFiles             = $BundledRuntimeFiles
    Frameworks                      = @($Frameworks)
    IncludedFrameworks              = @($IncludedFrameworks)
    RecommendedPackageDependencies  = @($RecommendedDependencies | Sort-Object -Property PackageIdentifier)
    RecommendedPackageDependencyIds = @($RecommendedDependencies | Select-Object -ExpandProperty PackageIdentifier | Sort-Object -Unique)
    Diagnostics                     = @(ConvertTo-InstallerDiagnostic -InputObject @($Warnings) -Source 'PEDependency' -Kind Incomplete -Areas Metadata -AffectedFields Dependencies)
  }
}

function Get-PEDependencyInfo {
  <#
  .SYNOPSIS
    Statically detect PE runtime dependency evidence
  .DESCRIPTION
    The function reads direct and delay-import DLL names without executing the binary,
    maps known Visual C++ runtime imports to WinGet package dependency identifiers,
    reports Universal C Runtime imports separately, and reads .NET runtimeconfig sidecars.
  .PARAMETER Path
    The PE file path
  .PARAMETER RelatedFile
    Related PE files and sidecar files to inspect with the PE file
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path,

    [Parameter(HelpMessage = 'Related PE files and sidecar files to inspect with the PE file')]
    [string[]]$RelatedFile = @()
  )

  process {
    Import-InstallerInfrastructure
    $PrimaryFile = Get-Item -LiteralPath $Path -Force
    $InputFiles = @($Path) + @($RelatedFile)
    $Files = @($InputFiles | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object -Process { (Get-Item -LiteralPath $_ -Force).FullName } | Sort-Object -Unique)
    $RelatedFullSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Related in @($RelatedFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
      $null = $RelatedFullSet.Add((Get-Item -LiteralPath $Related -Force).FullName)
    }

    # Validate each candidate once and reuse parsed layouts/imports without re-opening PE files.
    $PEFileList = [Collections.Generic.List[string]]::new()
    $RelatedPEList = [Collections.Generic.List[string]]::new()
    $ImportsByPath = [Collections.Generic.Dictionary[string, object[]]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($CandidatePath in $Files) {
      $Stream = $null
      try {
        $Stream = [IO.File]::Open($CandidatePath, 'Open', 'Read', 'ReadWrite')
        $NativeLayout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($Stream, $true)
        if ($NativeLayout) {
          $PEFileList.Add($CandidatePath)
          if ($RelatedFullSet.Contains($CandidatePath)) { $RelatedPEList.Add($CandidatePath) }
          $DirectImports = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadImports($Stream, $NativeLayout, $false, $true)
          $DelayImports = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadImports($Stream, $NativeLayout, $true, $true)
          $FileImportList = [Collections.Generic.List[object]]::new($DirectImports.Length + $DelayImports.Length)
          foreach ($Imp in $DirectImports) { $FileImportList.Add([pscustomobject]@{ Directory = 'Import'; DllName = $Imp.Name }) }
          foreach ($Imp in $DelayImports) { $FileImportList.Add([pscustomobject]@{ Directory = 'DelayImport'; DllName = $Imp.Name }) }
          $ImportsByPath[$CandidatePath] = $FileImportList.ToArray()
        }
      } catch {
        continue
      } finally { if ($Stream) { $Stream.Dispose() } }
    }
    $PEFiles = $PEFileList.ToArray()
    $RelatedPEFiles = $RelatedPEList.ToArray()
    $Warnings = [System.Collections.Generic.List[string]]::new()
    $AllImports = [System.Collections.Generic.List[psobject]]::new()
    $VCRedistImports = [System.Collections.Generic.List[psobject]]::new()
    $UcrtImports = [System.Collections.Generic.List[psobject]]::new()
    $PrimaryArchitectureInfo = Get-PEArchitectureInfo -Path $PrimaryFile.FullName -RelatedFile $RelatedPEFiles
    $ArchByPath = [Collections.Generic.Dictionary[string, psobject]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($RelatedPEFiles.Length -eq 0) { $ArchByPath[$PrimaryFile.FullName] = $PrimaryArchitectureInfo }
    foreach ($RelArch in @($PrimaryArchitectureInfo.RelatedArchitectureInfo)) {
      if ($RelArch -and $RelArch.Path -and -not $ArchByPath.ContainsKey($RelArch.Path)) { $ArchByPath[$RelArch.Path] = $RelArch }
    }
    $DotNetInfo = Get-PEDotNetRuntimeInfo -Path $PrimaryFile.FullName -RelatedFile $RelatedFile -ArchitectureInfo $PrimaryArchitectureInfo

    foreach ($FilePath in $PEFiles) {
      $ArchitectureInfo = $null
      if (-not $ArchByPath.TryGetValue($FilePath, [ref]$ArchitectureInfo)) {
        $ArchitectureInfo = Get-PEArchitectureInfo -Path $FilePath
        $ArchByPath[$FilePath] = $ArchitectureInfo
      }
      $FileArchitectures = @($ArchitectureInfo.RecommendedWinGetArchitectures)
      if ($FileArchitectures.Count -eq 0) {
        $Warnings.Add("Could not determine concrete architecture for $FilePath; VCRedist package mapping may be incomplete.")
      }

      # Direct and delay imports are equivalent dependency evidence, but retain
      # their source directory so authors can inspect why a mapping was made.
      $Imports = $ImportsByPath[$FilePath]

      foreach ($Import in $Imports) {
        $ImportRecord = [pscustomobject]@{
          Path      = $FilePath
          Directory = $Import.Directory
          DllName   = $Import.DllName
        }
        $AllImports.Add($ImportRecord)

        # Runtime DLL names map to a VC generation; concrete PE architecture then
        # selects the corresponding WinGet redistributable package identifier.
        $RuntimeVersion = Resolve-PortableVCRedistRuntime -DllName $Import.DllName
        if ($RuntimeVersion) {
          foreach ($Architecture in $FileArchitectures) {
            $PackageIdentifier = Get-PortableVCRedistPackageIdentifier -RuntimeVersion $RuntimeVersion -Architecture $Architecture
            # Preserve dependency evidence even when winget-pkgs has no package
            # for the architecture/runtime pair. Package recommendations are a
            # separate projection and therefore exclude null identifiers.
            $VCRedistImports.Add([pscustomobject]@{
                Path              = $FilePath
                Directory         = $Import.Directory
                DllName           = $Import.DllName
                RuntimeVersion    = $RuntimeVersion
                Architecture      = $Architecture
                PackageIdentifier = $PackageIdentifier
              })
            if (-not $PackageIdentifier) {
              $Warnings.Add("Import '$($Import.DllName)' maps to VC++ $RuntimeVersion, but no Microsoft.VCRedist.$RuntimeVersion.$Architecture package is available.")
            }
          }
          continue
        }

        if (Test-PortableUcrtImport -DllName $Import.DllName) {
          $UcrtImports.Add([pscustomobject]@{
              Path      = $FilePath
              Directory = $Import.Directory
              DllName   = $Import.DllName
            })
        }
      }
    }

    $VCRedistPackageIds = @($VCRedistImports | Where-Object PackageIdentifier | Select-Object -ExpandProperty PackageIdentifier -Unique | Sort-Object)
    $DotNetPackageIds = @($DotNetInfo.RecommendedPackageDependencyIds)
    $PackageIds = @($VCRedistPackageIds + $DotNetPackageIds | Sort-Object -Unique)
    $RecommendedDependencies = [System.Collections.Generic.List[psobject]]::new()
    foreach ($PackageId in $VCRedistPackageIds) {
      $RecommendedDependencies.Add([pscustomobject]@{ PackageIdentifier = $PackageId })
    }
    foreach ($Dependency in @($DotNetInfo.RecommendedPackageDependencies)) {
      $RecommendedDependencies.Add($Dependency)
    }

    [pscustomobject]@{
      Path                            = $PrimaryFile.FullName
      CheckedFiles                    = $Files
      CheckedPEFiles                  = $PEFiles
      ImportedDlls                    = @($AllImports)
      DependsOnVCRedist               = $VCRedistImports.Count -gt 0
      DependsOnUcrt                   = $UcrtImports.Count -gt 0
      DependsOnVisualCRuntime         = $VCRedistImports.Count -gt 0 -or $UcrtImports.Count -gt 0
      DependsOnDotNetRuntime          = $DotNetInfo.RecommendedPackageDependencyIds.Count -gt 0
      VCRedistImports                 = @($VCRedistImports)
      UcrtImports                     = @($UcrtImports)
      DotNetInfo                      = $DotNetInfo
      RecommendedPackageDependencyIds = $PackageIds
      RecommendedPackageDependencies  = @($RecommendedDependencies | Sort-Object -Property PackageIdentifier)
      Diagnostics                     = @(
        Merge-InstallerDiagnostics -Diagnostic @(
          @(ConvertTo-InstallerDiagnostic -InputObject @($Warnings) -Source 'PEDependency' -Kind Incomplete -Areas Metadata -AffectedFields Dependencies)
          $DotNetInfo.Diagnostics
          $PrimaryArchitectureInfo.Diagnostics
        )
      )
    }
  }
}

function Test-PEVCRedistDependency {
  <#
  .SYNOPSIS
    Test whether a PE file imports Visual C++ runtime DLLs
  .PARAMETER Path
    The PE file path
  .PARAMETER RelatedFile
    Related PE files to inspect with the PE file
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path,

    [Parameter(HelpMessage = 'Related PE files to inspect with the PE file')]
    [string[]]$RelatedFile = @()
  )

  process {
    (Get-PEDependencyInfo -Path $Path -RelatedFile $RelatedFile).DependsOnVCRedist
  }
}

Export-ModuleMember -Function Get-InstallerPEDefaults, Set-InstallerPEDefaults, Resolve-PortableVCRedistRuntime, Test-PortableUcrtImport, Get-PortableVCRedistPackageIdentifier, Get-PEDotNetAppHostBindingCandidateFromStream, Get-PEDotNetBundleInfo, Get-PEDependencyInfo, Test-PEVCRedistDependency
