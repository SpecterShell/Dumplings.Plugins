# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

$Script:InstallerVerificationMaxChecksumBytes = 4 * 1024 * 1024
$Script:InstallerVerificationMaxSignatureBytes = 1 * 1024 * 1024
$Script:InstallerVerificationMaxKeyBytes = 4 * 1024 * 1024
$Script:InstallerVerificationBouncyCastleSha256 = 'EF92FC661E8D7BA8EC4D39A7CDFCDBA41F14CB327F0D24FE79D0B5BB428899B5'
$Script:InstallerVerificationBclLoaded = $false
$Script:InstallerVerificationMinisignLoaded = $false

function New-InstallerOrdinalDictionary {
  <#
  .SYNOPSIS
    Create an ordered dictionary with ordinal (case-sensitive) string keys.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param ()
  return [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
}

function Copy-InstallerOrdinalDictionary {
  <#
  .SYNOPSIS
    Deep-copy a dictionary while preserving ordinal (case-sensitive) string key comparison.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param ([AllowNull()][Collections.IDictionary]$InputObject)
  $Copy = New-InstallerOrdinalDictionary
  if ($null -eq $InputObject) { return $Copy }
  foreach ($Entry in $InputObject.GetEnumerator()) {
    $Copy[[string]$Entry.Key] = Copy-Object -Value $Entry.Value
  }
  return $Copy
}

function Get-InstallerVerificationUrlKey {
  <#
  .SYNOPSIS
    Canonicalize an installer or sidecar HTTP(S) URL for ordinal lookup without collapsing path/query case.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][AllowEmptyString()][string]$Uri)

  if ([string]::IsNullOrWhiteSpace($Uri)) {
    throw 'Verification requires a non-empty absolute HTTP(S) URL.'
  }
  $Trimmed = $Uri.Trim()
  if ($Trimmed -cmatch '[\x00-\x1F\x7F]') {
    throw "URL contains illegal control characters: '$Trimmed'."
  }
  $EncodedSpaces = $Trimmed.Replace(' ', '%20')
  $Parsed = $null
  if (-not [uri]::TryCreate($EncodedSpaces, [UriKind]::Absolute, [ref]$Parsed)) {
    throw "Invalid absolute URL: '$Trimmed'."
  }
  if ($Parsed.Scheme -notin 'https', 'http') {
    throw "Only HTTP(S) URLs are supported: '$Trimmed'."
  }
  if ([string]::IsNullOrEmpty($Parsed.Host)) {
    throw "URL must include a host: '$Trimmed'."
  }
  if (-not [string]::IsNullOrEmpty($Parsed.UserInfo)) {
    throw "URL must not contain embedded credentials: '$Trimmed'."
  }
  $Scheme = $Parsed.Scheme.ToLowerInvariant()
  $HostName = $Parsed.IdnHost.ToLowerInvariant()
  if ($HostName.Contains(':') -and -not $HostName.StartsWith('[')) {
    $HostName = "[$HostName]"
  }
  $PortPart = if ($Parsed.IsDefaultPort) { '' } else { ":$($Parsed.Port)" }
  $PathAndQuery = $Parsed.GetComponents([UriComponents]::PathAndQuery, [UriFormat]::UriEscaped)
  if ([string]::IsNullOrEmpty($PathAndQuery)) { $PathAndQuery = '/' }
  return "${Scheme}://${HostName}${PortPart}${PathAndQuery}"
}

function Import-InstallerVerificationBcl {
  if ($Script:InstallerVerificationBclLoaded -and ([Management.Automation.PSTypeName]'Dumplings.Verification.InstallerHashUtility').Type) {
    return
  }
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/Verification/InstallerVerificationBcl.cs') -ErrorAction Stop).FullName
  if (Get-Command -Name 'Import-InstallerManagedSource' -CommandType Function, Alias -ErrorAction Ignore) {
    $null = Import-InstallerManagedSource -Path @($SourcePath) -TypeName 'Dumplings.Verification.InstallerHashUtility'
  } elseif (Get-Command -Name 'Import-DumplingsManagedAssembly' -CommandType Function, Alias -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name 'Dumplings.InstallerVerificationBcl' -Path @($SourcePath) -RequiredType @('Dumplings.Verification.InstallerHashUtility', 'Dumplings.Verification.PublicKeyVerifier', 'Dumplings.Verification.OpenPgpPacketInspector')
  } else {
    Add-Type -LiteralPath $SourcePath -ErrorAction Stop
  }
  $Script:InstallerVerificationBclLoaded = $true
}

function Resolve-InstallerAcquisitionPolicy {
  <#
  .SYNOPSIS
    Normalize and validate WinGetInstallerAcquisitionPolicy case-insensitively.
  #>
  [OutputType([string])]
  param ([AllowNull()][object]$Policy)
  if ($null -eq $Policy) { return 'Full' }
  if ($Policy -isnot [string]) {
    throw "Unsupported WinGetInstallerAcquisitionPolicy value of type '$($Policy.GetType().Name)'. Allowed: Full, CachedOnly."
  }
  if ([string]::IsNullOrWhiteSpace($Policy)) { return 'Full' }
  switch ($Policy.Trim().ToLowerInvariant()) {
    'full' { return 'Full' }
    'cachedonly' { return 'CachedOnly' }
    default { throw "Unsupported WinGetInstallerAcquisitionPolicy '$Policy'. Allowed: Full, CachedOnly." }
  }
}

function New-InstallerPathDictionary {
  $Comparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
  return [Collections.Specialized.OrderedDictionary]::new($Comparer)
}

function Import-InstallerVerificationMinisign {
  if ($Script:InstallerVerificationMinisignLoaded -and ([Management.Automation.PSTypeName]'Dumplings.Verification.MinisignVerifier').Type) {
    return
  }
  $BcAssemblyPath = Resolve-DumplingsNuGetAssembly -Name 'BouncyCastle.Cryptography.dll'
  if (-not (Test-Path -LiteralPath $BcAssemblyPath -PathType Leaf)) {
    throw "Pinned BouncyCastle.Cryptography.dll could not be resolved for Minisign verification."
  }
  $ResolvedSha = (Get-FileHash -LiteralPath $BcAssemblyPath -Algorithm SHA256 -ErrorAction Stop).Hash
  if ($ResolvedSha -ine $Script:InstallerVerificationBouncyCastleSha256) {
    throw "Resolved BouncyCastle.Cryptography.dll SHA-256 '$ResolvedSha' does not match pinned digest '$($Script:InstallerVerificationBouncyCastleSha256)'."
  }

  $BoundAssembly = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -ceq 'BouncyCastle.Cryptography' } | Select-Object -First 1
  if ($null -eq $BoundAssembly) {
    $BoundAssembly = [Reflection.Assembly]::LoadFrom($BcAssemblyPath)
  }
  $BoundLocation = $BoundAssembly.Location
  if ([string]::IsNullOrWhiteSpace($BoundLocation) -or -not (Test-Path -LiteralPath $BoundLocation -PathType Leaf)) {
    throw 'Loaded BouncyCastle.Cryptography assembly has no verifiable filesystem location.'
  }
  $BoundSha = (Get-FileHash -LiteralPath $BoundLocation -Algorithm SHA256 -ErrorAction Stop).Hash
  if ($BoundSha -ine $Script:InstallerVerificationBouncyCastleSha256) {
    throw "Already-loaded BouncyCastle.Cryptography assembly at '$BoundLocation' (SHA-256 '$BoundSha') does not match pinned digest '$($Script:InstallerVerificationBouncyCastleSha256)'."
  }

  $Refs = [string[]]@($BoundLocation, 'System.Runtime', 'System.Security.Cryptography', 'System.Text.Encoding', 'System.IO.FileSystem')
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/Verification/MinisignVerifier.cs') -ErrorAction Stop).FullName
  if (Get-Command -Name 'Import-InstallerManagedSource' -CommandType Function, Alias -ErrorAction Ignore) {
    $null = Import-InstallerManagedSource -Path @($SourcePath) -TypeName 'Dumplings.Verification.MinisignVerifier' -CompilerOptions @('/nowarn:1701') -ReferencedAssemblies $Refs
  } elseif (Get-Command -Name 'Import-DumplingsManagedAssembly' -CommandType Function, Alias -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name 'Dumplings.InstallerVerificationMinisign' -Path @($SourcePath) -RequiredType @('Dumplings.Verification.MinisignVerifier') -CompilerOptions @('/nowarn:1701') -ReferencedAssemblies $Refs
  } else {
    Add-Type -LiteralPath $SourcePath -CompilerOptions @('/nowarn:1701') -ReferencedAssemblies $Refs -ErrorAction Stop
  }

  # Verify the exact Ed25519 assembly actually bound inside the compiled MinisignVerifier type!
  $ActualBcLocation = [Dumplings.Verification.MinisignVerifier]::GetBouncyCastleAssemblyLocation()
  if ([string]::IsNullOrWhiteSpace($ActualBcLocation) -or -not (Test-Path -LiteralPath $ActualBcLocation -PathType Leaf)) {
    throw 'Compiled MinisignVerifier bound an Ed25519 assembly without a verifiable filesystem location.'
  }
  $ActualBcSha = (Get-FileHash -LiteralPath $ActualBcLocation -Algorithm SHA256 -ErrorAction Stop).Hash
  if ($ActualBcSha -ine $Script:InstallerVerificationBouncyCastleSha256) {
    throw "Compiled MinisignVerifier bound BouncyCastle.Cryptography at '$ActualBcLocation' (SHA-256 '$ActualBcSha'), which does not match pinned digest '$($Script:InstallerVerificationBouncyCastleSha256)'."
  }
  $Script:InstallerVerificationMinisignLoaded = $true
}

function Get-InstallerVerificationBytesSha256 {
  param ([Parameter(Mandatory)][byte[]]$Bytes)
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Get-InstallerVerificationStringSha256 {
  param ([AllowNull()][string]$Text)
  if ($null -eq $Text) { return '' }
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text)))
}

function Get-InstallerVerificationFileNameFromUrl {
  param ([Parameter(Mandatory)][string]$InstallerUrl)
  $Canonical = Get-InstallerVerificationUrlKey -Uri $InstallerUrl
  $UriObj = [uri]$Canonical
  $PathPart = $UriObj.AbsolutePath
  $Trimmed = $PathPart.TrimEnd('/')
  if ([string]::IsNullOrEmpty($Trimmed)) {
    throw "Cannot infer target filename from installer URL '$InstallerUrl'."
  }
  $LastSlash = $Trimmed.LastIndexOf('/')
  $RawSegment = if ($LastSlash -ge 0) { $Trimmed.Substring($LastSlash + 1) } else { $Trimmed }
  if ([string]::IsNullOrWhiteSpace($RawSegment)) {
    throw "Cannot infer target filename from installer URL '$InstallerUrl'."
  }
  $Decoded = [uri]::UnescapeDataString($RawSegment)
  if ([string]::IsNullOrWhiteSpace($Decoded) -or $Decoded -cin '.', '..' -or $Decoded.Contains('/') -or $Decoded.Contains('\') -or $Decoded -cmatch '[\x00-\x1F\x7F]') {
    throw "Inferred filename '$Decoded' from installer URL '$InstallerUrl' is invalid."
  }
  return $Decoded
}

function Resolve-InstallerVerificationKeyFile {
  <#
  .SYNOPSIS
    Resolve and read a committed task-local key or keyring file with full path-component containment.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$RelativePath,
    [AllowNull()][string]$TaskRootPath,
    [int]$MaxBytes = $Script:InstallerVerificationMaxKeyBytes
  )

  if ([string]::IsNullOrWhiteSpace($TaskRootPath)) {
    throw "Key file '$RelativePath' requires a filesystem task directory."
  }
  if ([string]::IsNullOrWhiteSpace($RelativePath)) {
    throw 'Key file path must be non-empty.'
  }
  if ($RelativePath -cmatch '[\x00-\x1F\x7F]') {
    throw "Key file path contains illegal control characters: '$RelativePath'."
  }
  if ([IO.Path]::IsPathRooted($RelativePath) -or $RelativePath.StartsWith('\') -or $RelativePath.StartsWith('/') -or $RelativePath.Contains(':')) {
    throw "Key file path '$RelativePath' must be a relative path inside the task directory (no drive letters, roots, or alternate data streams)."
  }

  $RootItem = Get-Item -LiteralPath $TaskRootPath -Force -ErrorAction Stop
  if ($RootItem -isnot [IO.DirectoryInfo]) {
    throw "Task root '$TaskRootPath' is not a directory."
  }
  if (($RootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or -not [string]::IsNullOrEmpty($RootItem.LinkTarget)) {
    throw "Task root '$TaskRootPath' must not be a symlink or reparse point."
  }
  $CanonicalRoot = [IO.Path]::GetFullPath($RootItem.FullName).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
  $RootPrefix = $CanonicalRoot + [IO.Path]::DirectorySeparatorChar

  $Normalized = $RelativePath.Replace('\', '/')
  $Segments = $Normalized.Split('/')
  if ($Segments.Count -eq 0) {
    throw "Key file path '$RelativePath' is empty."
  }

  $CurrentPath = $CanonicalRoot
  for ($i = 0; $i -lt $Segments.Count; $i++) {
    $Segment = $Segments[$i]
    if ([string]::IsNullOrWhiteSpace($Segment) -or $Segment -cin '.', '..' -or $Segment.Contains(':')) {
      throw "Key file path '$RelativePath' contains an invalid segment '$Segment'."
    }
    $CurrentPath = [IO.Path]::Combine($CurrentPath, $Segment)
    $FullCurrent = [IO.Path]::GetFullPath($CurrentPath)
    $PathComparison = $IsWindows ? [StringComparison]::OrdinalIgnoreCase : [StringComparison]::Ordinal
    if (-not $FullCurrent.StartsWith($RootPrefix, $PathComparison)) {
      throw "Key file path '$RelativePath' escapes the task directory."
    }
    if (-not (Test-Path -LiteralPath $FullCurrent)) {
      throw "Key file component not found: '$RelativePath'."
    }
    $Item = Get-Item -LiteralPath $FullCurrent -Force -ErrorAction Stop
    if (($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or -not [string]::IsNullOrEmpty($Item.LinkTarget)) {
      throw "Key file path '$RelativePath' traverses a symlink or reparse point at '$Segment'."
    }
    if ($i -lt ($Segments.Count - 1)) {
      if ($Item -isnot [IO.DirectoryInfo]) {
        throw "Key file path component '$Segment' is not a directory."
      }
    } else {
      if ($Item -isnot [IO.FileInfo]) {
        throw "Key file path '$RelativePath' is not a regular file."
      }
      if ($Item.Length -le 0) {
        throw "Key file '$RelativePath' is empty."
      }
      if ($Item.Length -gt $MaxBytes) {
        throw "Key file '$RelativePath' exceeds the $MaxBytes-byte limit."
      }
      $Bytes = [IO.File]::ReadAllBytes($Item.FullName)
      if ($Bytes.Length -eq 0 -or $Bytes.Length -gt $MaxBytes) {
        throw "Key file '$RelativePath' size is out of bounds."
      }
      return [pscustomobject]@{
        Path   = $Item.FullName
        Bytes  = $Bytes
        Sha256 = Get-InstallerVerificationBytesSha256 -Bytes $Bytes
      }
    }
  }
  throw "Failed to resolve key file '$RelativePath'."
}

function ConvertTo-NormalizedChecksumRelativePath {
  param ([Parameter(Mandatory)][string]$Path)
  $Clean = $Path.Trim().Replace('\', '/')
  while ($Clean.StartsWith('./', [StringComparison]::Ordinal)) {
    $Clean = $Clean.Substring(2)
  }
  $Clean = $Clean.TrimStart('/')
  if ([string]::IsNullOrWhiteSpace($Clean) -or $Clean -cmatch '[\x00-\x1F\x7F]') {
    throw "Invalid checksum entry path '$Path'."
  }
  return $Clean
}

function ConvertFrom-ChecksumText {
  <#
  .SYNOPSIS
    Parse checksum text (GNU, BSD, prefixed, SRI, explicit Base64, or bare single digest) and optionally resolve one target filename.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
    [ValidateSet('', 'SHA256', 'SHA384', 'SHA512')][string]$Algorithm = '',
    [ValidateSet('Auto', 'Base64', 'Bare')][string]$ChecksumFormat = 'Auto',
    [string]$FileName,
    [switch]$RequireFilenameMatch
  )

  if ([string]::IsNullOrWhiteSpace($Text)) {
    throw 'Checksum text is empty.'
  }
  $CleanText = $Text
  if ($CleanText.Length -gt 0 -and [int][char]$CleanText[0] -eq 0xFEFF) {
    $CleanText = $CleanText.Substring(1)
  }
  if ($CleanText -cmatch '(?m)^\s*-----BEGIN PGP SIGNED MESSAGE-----') {
    throw 'Refusing to parse unverified OpenPGP clearsigned checksum text. Verify it with ChecksumClearsigned or Test-InstallerDetachedSignature first.'
  }

  $ExpectedHexLengthByAlgo = @{
    SHA256 = 64
    SHA384 = 96
    SHA512 = 128
  }
  $AlgoByHexLength = @{
    64  = 'SHA256'
    96  = 'SHA384'
    128 = 'SHA512'
  }
  $ExpectedByteLengthByAlgo = @{
    SHA256 = 32
    SHA384 = 48
    SHA512 = 64
  }

  $TrimmedAll = $CleanText.Trim()

  # Explicit bare Base64 format (e.g. Electron-Builder latest.yml sha512)
  if ($ChecksumFormat -ceq 'Base64') {
    if ([string]::IsNullOrWhiteSpace($Algorithm)) {
      throw "ChecksumFormat 'Base64' requires an explicit -Algorithm (SHA256, SHA384, or SHA512)."
    }
    if ($RequireFilenameMatch) {
      throw "ChecksumFormat 'Base64' carries no filename and cannot satisfy -RequireFilenameMatch."
    }
    if ($TrimmedAll -match '\s') {
      throw 'Base64 checksum value must be a single token without internal whitespace.'
    }
    $RawBytes = try { [Convert]::FromBase64String($TrimmedAll) } catch { throw "Invalid Base64 checksum value: $($_.Exception.Message)" }
    if ($RawBytes.Length -ne $ExpectedByteLengthByAlgo[$Algorithm]) {
      throw "Decoded Base64 checksum length ($($RawBytes.Length) bytes) does not match $Algorithm ($($ExpectedByteLengthByAlgo[$Algorithm]) bytes)."
    }
    return [pscustomobject]@{
      Algorithm = $Algorithm
      Hash      = [Convert]::ToHexString($RawBytes)
      FileName  = $null
      Entries   = @([pscustomobject]@{ Algorithm = $Algorithm; Hash = [Convert]::ToHexString($RawBytes); FileName = $null })
    }
  }

  # Single-token SRI (sha256-<base64>, sha384-<base64>, sha512-<base64>) or prefixed (sha256:<hex>)
  if ($TrimmedAll -notmatch '[\r\n]') {
    $SriMatch = [regex]::Match($TrimmedAll, '\A(?<algo>sha256|sha384|sha512)-(?<b64>[A-Za-z0-9+/]+=*)\z', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($SriMatch.Success) {
      if ($RequireFilenameMatch) {
        throw 'SRI checksum value carries no filename and cannot satisfy -RequireFilenameMatch.'
      }
      $ParsedAlgo = $SriMatch.Groups['algo'].Value.ToUpperInvariant()
      if ($Algorithm -and $Algorithm -cne $ParsedAlgo) {
        throw "SRI checksum algorithm '$ParsedAlgo' does not match required algorithm '$Algorithm'."
      }
      $RawBytes = try { [Convert]::FromBase64String($SriMatch.Groups['b64'].Value) } catch { throw "Invalid SRI Base64 checksum: $($_.Exception.Message)" }
      if ($RawBytes.Length -ne $ExpectedByteLengthByAlgo[$ParsedAlgo]) {
        throw "SRI checksum decoded length ($($RawBytes.Length) bytes) does not match $ParsedAlgo."
      }
      $Hex = [Convert]::ToHexString($RawBytes)
      return [pscustomobject]@{
        Algorithm = $ParsedAlgo
        Hash      = $Hex
        FileName  = $null
        Entries   = @([pscustomobject]@{ Algorithm = $ParsedAlgo; Hash = $Hex; FileName = $null })
      }
    }

    $PrefixedMatch = [regex]::Match($TrimmedAll, '\A(?<algo>sha256|sha384|sha512):(?<hex>[0-9a-fA-F]+)\z', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($PrefixedMatch.Success) {
      if ($RequireFilenameMatch) {
        throw 'Prefixed checksum value carries no filename and cannot satisfy -RequireFilenameMatch.'
      }
      $ParsedAlgo = $PrefixedMatch.Groups['algo'].Value.ToUpperInvariant()
      if ($Algorithm -and $Algorithm -cne $ParsedAlgo) {
        throw "Prefixed checksum algorithm '$ParsedAlgo' does not match required algorithm '$Algorithm'."
      }
      $HexVal = $PrefixedMatch.Groups['hex'].Value.ToUpperInvariant()
      if ($HexVal.Length -ne $ExpectedHexLengthByAlgo[$ParsedAlgo]) {
        throw "Prefixed $ParsedAlgo checksum has invalid hex length ($($HexVal.Length))."
      }
      return [pscustomobject]@{
        Algorithm = $ParsedAlgo
        Hash      = $HexVal
        FileName  = $null
        Entries   = @([pscustomobject]@{ Algorithm = $ParsedAlgo; Hash = $HexVal; FileName = $null })
      }
    }

    $BareMatch = [regex]::Match($TrimmedAll, '\A(?<hex>[0-9a-fA-F]{64}|[0-9a-fA-F]{96}|[0-9a-fA-F]{128})\z')
    if ($BareMatch.Success) {
      if ($RequireFilenameMatch) {
        throw 'Bare checksum file contains no filename entry and cannot satisfy -RequireFilenameMatch.'
      }
      $HexVal = $BareMatch.Groups['hex'].Value.ToUpperInvariant()
      $ParsedAlgo = $AlgoByHexLength[$HexVal.Length]
      if ($Algorithm -and $Algorithm -cne $ParsedAlgo) {
        throw "Bare checksum algorithm '$ParsedAlgo' does not match required algorithm '$Algorithm'."
      }
      return [pscustomobject]@{
        Algorithm = $ParsedAlgo
        Hash      = $HexVal
        FileName  = $null
        Entries   = @([pscustomobject]@{ Algorithm = $ParsedAlgo; Hash = $HexVal; FileName = $null })
      }
    }
  }

  if ($ChecksumFormat -ceq 'Bare') {
    throw "ChecksumFormat 'Bare' requires a single bare SHA256/SHA384/SHA512 hex digest."
  }

  $Entries = [Collections.Generic.List[pscustomobject]]::new()
  $Lines = $CleanText -split '\r\n|\r|\n'
  foreach ($RawLine in $Lines) {
    $Line = $RawLine.Trim()
    if ([string]::IsNullOrEmpty($Line)) { continue }
    if ($Line.StartsWith('#', [StringComparison]::Ordinal)) { continue }

    # BSD format: SHA256 (path/file.exe) = <hex>
    $BsdMatch = [regex]::Match($Line, '\A(?<algo>SHA256|SHA384|SHA512)\s*\((?<file>.+)\)\s*=\s*(?<hex>[0-9a-fA-F]+)\z', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($BsdMatch.Success) {
      $ParsedAlgo = $BsdMatch.Groups['algo'].Value.ToUpperInvariant()
      $HexVal = $BsdMatch.Groups['hex'].Value.ToUpperInvariant()
      if ($HexVal.Length -ne $ExpectedHexLengthByAlgo[$ParsedAlgo]) {
        throw "Malformed BSD $ParsedAlgo checksum line: invalid hex length."
      }
      $NormPath = ConvertTo-NormalizedChecksumRelativePath -Path $BsdMatch.Groups['file'].Value
      $Entries.Add([pscustomobject]@{ Algorithm = $ParsedAlgo; Hash = $HexVal; FileName = $NormPath })
      continue
    }

    # GNU format: <hex>  <path> or <hex> *<path> or <hex> <path>
    $GnuMatch = [regex]::Match($Line, '\A(?<hex>[0-9a-fA-F]{64}|[0-9a-fA-F]{96}|[0-9a-fA-F]{128})(?:[ \t]+\*|[ \t]+)(?<file>.+)\z')
    if ($GnuMatch.Success) {
      $HexVal = $GnuMatch.Groups['hex'].Value.ToUpperInvariant()
      $ParsedAlgo = $AlgoByHexLength[$HexVal.Length]
      $NormPath = ConvertTo-NormalizedChecksumRelativePath -Path $GnuMatch.Groups['file'].Value
      $Entries.Add([pscustomobject]@{ Algorithm = $ParsedAlgo; Hash = $HexVal; FileName = $NormPath })
      continue
    }

    throw "Unrecognized checksum manifest line: '$Line'."
  }

  if ($Entries.Count -eq 0) {
    throw 'Checksum text contained no valid checksum entries.'
  }

  $Filtered = if ($Algorithm) {
    @($Entries | Where-Object { $_.Algorithm -ceq $Algorithm })
  } else {
    @($Entries)
  }
  if ($Filtered.Count -eq 0) {
    throw "Checksum manifest contained no entries matching required algorithm '$Algorithm'."
  }

  if ([string]::IsNullOrWhiteSpace($FileName)) {
    if ($Filtered.Count -eq 1 -and -not $RequireFilenameMatch) {
      return [pscustomobject]@{
        Algorithm = $Filtered[0].Algorithm
        Hash      = $Filtered[0].Hash
        FileName  = $Filtered[0].FileName
        Entries   = $Filtered
      }
    }
    return [pscustomobject]@{
      Algorithm = $null
      Hash      = $null
      FileName  = $null
      Entries   = $Filtered
    }
  }

  $HasExplicitPath = $FileName.Contains('/') -or $FileName.Contains('\')
  $TargetNormalized = ConvertTo-NormalizedChecksumRelativePath -Path $FileName

  $ExactMatches = @($Filtered | Where-Object { [StringComparer]::Ordinal.Equals($_.FileName, $TargetNormalized) })
  if ($ExactMatches.Count -eq 0 -and -not $HasExplicitPath) {
    $ExactMatches = @($Filtered | Where-Object { [StringComparer]::OrdinalIgnoreCase.Equals($_.FileName, $TargetNormalized) })
  }

  $Matched = $ExactMatches
  if ($Matched.Count -eq 0 -and -not $HasExplicitPath) {
    # Basename fallback is allowed ONLY when the caller provided a bare filename (no directory component).
    $BasenameExact = @($Filtered | Where-Object {
        $SlashIdx = $_.FileName.LastIndexOf('/')
        $Base = if ($SlashIdx -ge 0) { $_.FileName.Substring($SlashIdx + 1) } else { $_.FileName }
        $Base -ceq $TargetNormalized
      })
    if ($BasenameExact.Count -gt 0) {
      $Matched = $BasenameExact
    } else {
      $Matched = @($Filtered | Where-Object {
          $SlashIdx = $_.FileName.LastIndexOf('/')
          $Base = if ($SlashIdx -ge 0) { $_.FileName.Substring($SlashIdx + 1) } else { $_.FileName }
          $Base -ieq $TargetNormalized
        })
    }
  }

  if ($Matched.Count -eq 0) {
    throw "No checksum entry matched target filename '$FileName'."
  }

  $DistinctPairs = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Item in $Matched) {
    $null = $DistinctPairs.Add("$($Item.Algorithm):$($Item.Hash)")
  }
  if ($DistinctPairs.Count -gt 1) {
    throw "Ambiguous checksum entries matched target filename '$FileName' with conflicting digests."
  }
  if (-not $HasExplicitPath -and $Matched.Count -gt 1) {
    $DistinctPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Item in $Matched) { $null = $DistinctPaths.Add($Item.FileName) }
    if ($DistinctPaths.Count -gt 1) {
      throw "Ambiguous basename match for '$FileName' across multiple paths ($($DistinctPaths -join ', ')); specify an explicit ChecksumFileName relative path."
    }
  }

  return [pscustomobject]@{
    Algorithm = $Matched[0].Algorithm
    Hash      = $Matched[0].Hash
    FileName  = $Matched[0].FileName
    Entries   = $Filtered
  }
}

function Test-InstallerChecksum {
  <#
  .SYNOPSIS
    Verify a local file's streaming cryptographic hash against an expected hex digest in constant time.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][ValidateSet('SHA256', 'SHA384', 'SHA512')][string]$Algorithm,
    [Parameter(Mandatory)][string]$ExpectedHash
  )

  Import-InstallerVerificationBcl
  $NormalizedExpected = $ExpectedHash.Trim().ToUpperInvariant()
  $RequiredLen = switch ($Algorithm) { 'SHA256' { 64 } 'SHA384' { 96 } 'SHA512' { 128 } }
  if ($NormalizedExpected.Length -ne $RequiredLen -or $NormalizedExpected -cnotmatch '^[0-9A-F]+$') {
    throw "Invalid expected $Algorithm digest '$ExpectedHash'."
  }

  $IdentityBefore = Get-InstallerTrackingFileIdentity -Path $Path
  $Observed = [Dumplings.Verification.InstallerHashUtility]::ComputeFileHashHex($Path, $Algorithm)
  $IdentityAfter = Get-InstallerTrackingFileIdentity -Path $Path
  if ($IdentityBefore -cne $IdentityAfter) {
    throw "Installer file changed while computing $Algorithm checksum."
  }

  if (-not [Dumplings.Verification.InstallerHashUtility]::FixedTimeEqualsHex($Observed, $NormalizedExpected)) {
    throw "Installer $Algorithm checksum mismatch: expected '$NormalizedExpected', observed '$Observed'."
  }

  return [pscustomobject]@{
    Verified     = $true
    Algorithm    = $Algorithm
    ExpectedHash = $NormalizedExpected
    ObservedHash = $Observed
  }
}

function Assert-OpenPgpSingleClearsignedEnvelope {
  param ([Parameter(Mandatory)][byte[]]$Bytes)
  $Utf8 = [Text.UTF8Encoding]::new($false, $true)
  $Text = try { $Utf8.GetString($Bytes) } catch { throw 'Clearsigned OpenPGP document is not valid UTF-8.' }
  if ($Text.Length -gt 0 -and [int][char]$Text[0] -eq 0xFEFF) {
    throw 'Clearsigned OpenPGP document contains a leading UTF-8 BOM outside the signed envelope.'
  }
  $Lines = $Text -split '\r\n|\n'
  $StartIdx = 0
  while ($StartIdx -lt $Lines.Count -and [string]::IsNullOrWhiteSpace($Lines[$StartIdx])) { $StartIdx++ }
  $EndIdx = $Lines.Count - 1
  while ($EndIdx -ge $StartIdx -and [string]::IsNullOrWhiteSpace($Lines[$EndIdx])) { $EndIdx-- }
  if ($StartIdx -gt $EndIdx) {
    throw 'Clearsigned OpenPGP document is empty.'
  }
  if ($Lines[$StartIdx] -cne '-----BEGIN PGP SIGNED MESSAGE-----') {
    throw 'Clearsigned OpenPGP document has unexpected leading content before -----BEGIN PGP SIGNED MESSAGE-----.'
  }
  if ($Lines[$EndIdx] -cne '-----END PGP SIGNATURE-----') {
    throw 'Clearsigned OpenPGP document has unexpected trailing content after -----END PGP SIGNATURE-----.'
  }
  $BeginSignedCount = 0
  $BeginSigCount = 0
  $EndSigCount = 0
  for ($i = $StartIdx; $i -le $EndIdx; $i++) {
    $L = $Lines[$i]
    if ($L -ceq '-----BEGIN PGP SIGNED MESSAGE-----') { $BeginSignedCount++ }
    elseif ($L -ceq '-----BEGIN PGP SIGNATURE-----') { $BeginSigCount++ }
    elseif ($L -ceq '-----END PGP SIGNATURE-----') { $EndSigCount++ }
    elseif ($L -cmatch '\A-----BEGIN PGP ') {
      throw "Clearsigned OpenPGP document contains an unexpected nested or secondary armor block: '$L'."
    }
  }
  if ($BeginSignedCount -ne 1 -or $BeginSigCount -ne 1 -or $EndSigCount -ne 1) {
    throw 'Clearsigned OpenPGP document must contain exactly one signed message and one signature block.'
  }
}

function Assert-OpenPgpSingleDetachedSignature {
  param ([Parameter(Mandatory)][byte[]]$Bytes)
  if ($Bytes.Length -eq 0) {
    throw 'OpenPGP detached signature is empty.'
  }
  $IsArmored = $false
  try {
    $AsciiProbe = [Text.Encoding]::ASCII.GetString($Bytes, 0, [Math]::Min($Bytes.Length, 256))
    if ($AsciiProbe -cmatch '-----BEGIN PGP ') { $IsArmored = $true }
  } catch { $IsArmored = $false }

  if ($IsArmored) {
    $Text = try { [Text.UTF8Encoding]::new($false, $true).GetString($Bytes) } catch { throw 'Armored OpenPGP signature is not valid UTF-8.' }
    $Lines = $Text -split '\r\n|\n'
    $StartIdx = 0
    while ($StartIdx -lt $Lines.Count -and [string]::IsNullOrWhiteSpace($Lines[$StartIdx])) { $StartIdx++ }
    $EndIdx = $Lines.Count - 1
    while ($EndIdx -ge $StartIdx -and [string]::IsNullOrWhiteSpace($Lines[$EndIdx])) { $EndIdx-- }
    if ($StartIdx -gt $EndIdx -or $Lines[$StartIdx] -cne '-----BEGIN PGP SIGNATURE-----' -or $Lines[$EndIdx] -cne '-----END PGP SIGNATURE-----') {
      throw 'Armored OpenPGP detached signature must contain only a single -----BEGIN PGP SIGNATURE----- envelope without leading or trailing content.'
    }
    $BeginCount = 0
    $EndCount = 0
    for ($i = $StartIdx; $i -le $EndIdx; $i++) {
      $L = $Lines[$i]
      if ($L -ceq '-----BEGIN PGP SIGNATURE-----') { $BeginCount++ }
      elseif ($L -ceq '-----END PGP SIGNATURE-----') { $EndCount++ }
      elseif ($L -cmatch '\A-----(?:BEGIN|END) PGP ') {
        throw "Armored OpenPGP detached signature contains unexpected armor marker '$L'."
      }
    }
    if ($BeginCount -ne 1 -or $EndCount -ne 1) {
      throw 'Armored OpenPGP detached signature must contain exactly one signature block.'
    }
  } else {
    Import-InstallerVerificationBcl
    [Dumplings.Verification.OpenPgpPacketInspector]::AssertSingleBinarySignaturePacket($Bytes)
  }
}

function Invoke-IsolatedGpgProcess {
  param (
    [Parameter(Mandatory)][string]$GpgExecutable,
    [Parameter(Mandatory)][string[]]$Arguments,
    [int]$TimeoutSeconds = 30
  )

  $StartInfo = [Diagnostics.ProcessStartInfo]::new()
  $StartInfo.FileName = $GpgExecutable
  $StartInfo.UseShellExecute = $false
  $StartInfo.RedirectStandardOutput = $true
  $StartInfo.RedirectStandardError = $true
  $StartInfo.RedirectStandardInput = $true
  $StartInfo.CreateNoWindow = $true
  foreach ($Arg in $Arguments) {
    $null = $StartInfo.ArgumentList.Add($Arg)
  }

  $Process = [Diagnostics.Process]::new()
  $Process.StartInfo = $StartInfo
  try {
    if (-not $Process.Start()) {
      throw 'Failed to start gpg process.'
    }
    $Process.StandardInput.Close()
    $StdoutTask = $Process.StandardOutput.ReadToEndAsync()
    $StderrTask = $Process.StandardError.ReadToEndAsync()
    $Exited = $Process.WaitForExit($TimeoutSeconds * 1000)
    if (-not $Exited) {
      try { $Process.Kill($true) } catch { $null = $_ }
      throw "OpenPGP gpg process timed out after ${TimeoutSeconds}s."
    }
    $Stdout = $StdoutTask.GetAwaiter().GetResult()
    $Stderr = $StderrTask.GetAwaiter().GetResult()
    return [pscustomobject]@{
      ExitCode = $Process.ExitCode
      Stdout   = $Stdout
      Stderr   = $Stderr
    }
  } finally {
    $Process.Dispose()
  }
}

function Get-OpenPgpKeyExpirationInfo {
  param (
    [Parameter(Mandatory)][string]$GpgExecutable,
    [Parameter(Mandatory)][string]$HomeDir,
    [Parameter(Mandatory)][string]$KeyringPath,
    [Parameter(Mandatory)][string]$PrimaryFingerprint,
    [Parameter(Mandatory)][string]$SignerFingerprint
  )

  $Args = @(
    '--homedir', $HomeDir, '--batch', '--no-tty', '--no-options', '--no-autostart',
    '--no-default-keyring', '--keyring', $KeyringPath,
    '--no-auto-key-locate', '--auto-key-locate', 'clear,local',
    '--no-auto-key-retrieve', '--no-auto-check-trustdb', '--disable-dirmngr',
    '--with-colons', '--with-fingerprint', '--list-keys', $PrimaryFingerprint
  )
  $Res = Invoke-IsolatedGpgProcess -GpgExecutable $GpgExecutable -Arguments $Args
  if ($Res.ExitCode -ne 0) {
    throw "OpenPGP key listing failed for pinned key '$PrimaryFingerprint'."
  }

  $CurrentKind = $null
  $CurrentValidity = $null
  $CurrentExpiryText = $null
  $PrimaryFound = $false
  $PrimaryValidity = $null
  $PrimaryExpiry = $null
  $SignerFound = $false
  $SignerValidity = $null
  $SignerExpiry = $null

  foreach ($Line in ($Res.Stdout -split '\r\n|\n')) {
    if ([string]::IsNullOrEmpty($Line)) { continue }
    $Fields = $Line.Split(':')
    $Tag = $Fields[0]
    if ($Tag -cin 'pub', 'sub') {
      $CurrentKind = $Tag
      $CurrentValidity = if ($Fields.Length -gt 1) { $Fields[1] } else { '' }
      $CurrentExpiryText = if ($Fields.Length -gt 6) { $Fields[6] } else { '' }
    } elseif ($Tag -ceq 'fpr' -and $Fields.Length -gt 9 -and $null -ne $CurrentKind) {
      $Fpr = $Fields[9].Trim().ToUpperInvariant()
      $ParsedExpiry = $null
      if (-not [string]::IsNullOrWhiteSpace($CurrentExpiryText)) {
        $UnixSec = 0L
        if ([long]::TryParse($CurrentExpiryText, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$UnixSec) -and $UnixSec -gt 0) {
          $ParsedExpiry = [DateTimeOffset]::FromUnixTimeSeconds($UnixSec)
        }
      }
      if ($CurrentKind -ceq 'pub' -and $Fpr -ceq $PrimaryFingerprint) {
        $PrimaryFound = $true
        $PrimaryValidity = $CurrentValidity
        $PrimaryExpiry = $ParsedExpiry
      }
      if ($Fpr -ceq $SignerFingerprint) {
        $SignerFound = $true
        $SignerValidity = $CurrentValidity
        $SignerExpiry = $ParsedExpiry
      }
    }
  }

  if (-not $PrimaryFound -or -not $SignerFound) {
    throw "OpenPGP keyring listing did not confirm primary key '$PrimaryFingerprint' and signing key '$SignerFingerprint'."
  }
  return [pscustomobject]@{
    PrimaryValidity = $PrimaryValidity
    PrimaryExpiry   = $PrimaryExpiry
    SignerValidity  = $SignerValidity
    SignerExpiry    = $SignerExpiry
  }
}

function Test-InstallerOpenPgpSignature {
  param (
    [Parameter(Mandatory)][string]$TargetPath,
    [Parameter(Mandatory)][byte[]]$KeyringBytes,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$PrimaryFingerprints,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$SigningKeyFingerprints,
    [byte[]]$SignatureBytes,
    [switch]$Clearsigned,
    [string]$VerifiedOutputPath,
    [ValidateSet('Binary', 'CanonicalText', 'BinaryOrCanonicalText')][string]$AllowedSignatureClass = 'Binary',
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )

  if ($PrimaryFingerprints.Count -eq 0 -and $SigningKeyFingerprints.Count -eq 0) {
    throw 'OpenPGP verification requires at least one pinned PrimaryFingerprints or SigningKeyFingerprints entry.'
  }

  $GpgCmd = Get-Command -Name 'gpg' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($null -eq $GpgCmd) {
    throw 'OpenPGP signature verification requires the gpg executable, which was not found on PATH.'
  }
  $GpgExe = $GpgCmd.Source
  $GpgConfCmd = Get-Command -Name 'gpgconf' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1

  if ($Clearsigned) {
    $ClearBytes = [IO.File]::ReadAllBytes($TargetPath)
    if ($ClearBytes.Length -eq 0 -or $ClearBytes.Length -gt $Script:InstallerVerificationMaxChecksumBytes) {
      throw 'Clearsigned OpenPGP input size is out of bounds.'
    }
    Assert-OpenPgpSingleClearsignedEnvelope -Bytes $ClearBytes
    if ([string]::IsNullOrWhiteSpace($VerifiedOutputPath)) {
      throw 'Clearsigned OpenPGP verification requires a fresh -VerifiedOutputPath.'
    }
    if (Test-Path -LiteralPath $VerifiedOutputPath) {
      throw "Clearsigned OpenPGP VerifiedOutputPath '$VerifiedOutputPath' must not already exist."
    }
  } else {
    if ($null -eq $SignatureBytes -or $SignatureBytes.Length -eq 0) {
      throw 'OpenPGP detached signature bytes are required.'
    }
    Assert-OpenPgpSingleDetachedSignature -Bytes $SignatureBytes
  }

  $TempHome = New-TempFolder
  try {
    $KeyInputPath = Join-Path $TempHome 'pinned-keys.input'
    $KeyringPath = Join-Path $TempHome 'trusted.kbx'
    [IO.File]::WriteAllBytes($KeyInputPath, $KeyringBytes)

    $CommonArgs = @(
      '--homedir', $TempHome, '--batch', '--no-tty', '--no-options', '--no-autostart',
      '--no-default-keyring', '--keyring', $KeyringPath,
      '--no-auto-key-locate', '--auto-key-locate', 'clear,local',
      '--no-auto-key-retrieve', '--no-auto-check-trustdb', '--disable-dirmngr',
      '--trust-model', 'always'
    )

    $ImportRes = Invoke-IsolatedGpgProcess -GpgExecutable $GpgExe -Arguments ($CommonArgs + @('--import', $KeyInputPath))
    if ($ImportRes.ExitCode -ne 0) {
      throw "Failed to import pinned OpenPGP public key material (exit $($ImportRes.ExitCode))."
    }

    $VerifyArgs = [Collections.Generic.List[string]]::new()
    foreach ($a in $CommonArgs) { $VerifyArgs.Add($a) }
    $VerifyArgs.Add('--status-fd')
    $VerifyArgs.Add('1')
    if ($Clearsigned) {
      $VerifyArgs.Add('--output')
      $VerifyArgs.Add($VerifiedOutputPath)
      $VerifyArgs.Add('--decrypt')
      $VerifyArgs.Add('--')
      $VerifyArgs.Add($TargetPath)
    } else {
      $SigPath = Join-Path $TempHome 'detached.sig'
      [IO.File]::WriteAllBytes($SigPath, $SignatureBytes)
      $VerifyArgs.Add('--verify')
      $VerifyArgs.Add('--')
      $VerifyArgs.Add($SigPath)
      $VerifyArgs.Add($TargetPath)
    }

    $VerifyRes = Invoke-IsolatedGpgProcess -GpgExecutable $GpgExe -Arguments $VerifyArgs.ToArray()
    if ($VerifyRes.ExitCode -ne 0) {
      throw "OpenPGP signature verification failed (gpg exit code $($VerifyRes.ExitCode))."
    }

    # Strictly parse machine status lines on stdout only, grouped by NEWSIG.
    $Groups = [Collections.Generic.List[object]]::new()
    $CurrentGroup = $null
    $GlobalFatal = [Collections.Generic.List[string]]::new()
    foreach ($Line in ($VerifyRes.Stdout -split '\r\n|\n')) {
      if (-not $Line.StartsWith('[GNUPG:] ', [StringComparison]::Ordinal)) { continue }
      $Body = $Line.Substring(9).Trim()
      if ([string]::IsNullOrEmpty($Body)) { continue }
      $Parts = $Body -split ' '
      $Keyword = $Parts[0]
      if ($Keyword -ceq 'NEWSIG') {
        $CurrentGroup = [ordered]@{
          GoodSig  = $false
          ValidSig = $null
          Fatal    = [Collections.Generic.List[string]]::new()
        }
        $Groups.Add($CurrentGroup)
        continue
      }
      if ($Keyword -cin 'BADSIG', 'ERRSIG', 'EXPSIG', 'EXPKEYSIG', 'REVKEYSIG', 'NO_PUBKEY', 'NODATA', 'UNEXPECTED', 'SIGEXPIRED', 'KEYREVOKED') {
        if ($null -ne $CurrentGroup) { $CurrentGroup.Fatal.Add($Keyword) } else { $GlobalFatal.Add($Keyword) }
        continue
      }
      if ($null -eq $CurrentGroup) { continue }
      if ($Keyword -ceq 'GOODSIG') {
        $CurrentGroup.GoodSig = $true
      } elseif ($Keyword -ceq 'VALIDSIG') {
        $CurrentGroup.ValidSig = $Parts
      }
    }

    if ($GlobalFatal.Count -gt 0) {
      throw "OpenPGP verification reported fatal status: $($GlobalFatal -join ', ')."
    }
    if ($Groups.Count -ne 1) {
      throw "OpenPGP verification expected exactly 1 signature (NEWSIG group), observed $($Groups.Count)."
    }
    $Group = $Groups[0]
    if ($Group.Fatal.Count -gt 0) {
      throw "OpenPGP signature rejected with status: $($Group.Fatal -join ', ')."
    }
    if (-not $Group.GoodSig -or $null -eq $Group.ValidSig) {
      throw 'OpenPGP verification did not produce both GOODSIG and VALIDSIG status records.'
    }

    # VALIDSIG <fpr> <sig_date> <sig_ts> <expire_ts> <sig_ver> <reserved> <pk_algo> <hash_algo> <sig_class> [primary_fpr]
    $Vs = $Group.ValidSig
    if ($Vs.Count -lt 10) {
      throw 'Malformed OpenPGP VALIDSIG status line.'
    }
    $SignerFpr = $Vs[1].Trim().ToUpperInvariant()
    $ExpireTsText = $Vs[4].Trim()
    $HashAlgoCode = $Vs[8].Trim()
    $SigClass = $Vs[9].Trim().ToUpperInvariant()
    $PrimaryFpr = if ($Vs.Count -ge 11 -and -not [string]::IsNullOrWhiteSpace($Vs[10])) {
      $Vs[10].Trim().ToUpperInvariant()
    } else {
      $SignerFpr
    }

    if ($SignerFpr -cnotmatch '^[0-9A-F]{40}$' -or $PrimaryFpr -cnotmatch '^[0-9A-F]{40}$') {
      throw "OpenPGP verification only accepts v4 40-hex fingerprints (got signer='$SignerFpr', primary='$PrimaryFpr')."
    }

    $AllowedHashAlgos = @{ '8' = 'SHA256'; '9' = 'SHA384'; '10' = 'SHA512' }
    if (-not $AllowedHashAlgos.ContainsKey($HashAlgoCode)) {
      throw "OpenPGP signature uses disallowed digest algorithm code '$HashAlgoCode' (allowed: SHA256=8, SHA384=9, SHA512=10)."
    }
    $HashAlgoName = $AllowedHashAlgos[$HashAlgoCode]

    $ClassAllowed = switch ($AllowedSignatureClass) {
      'Binary' { $SigClass -ceq '00' }
      'CanonicalText' { $SigClass -ceq '01' }
      'BinaryOrCanonicalText' { $SigClass -cin '00', '01' }
    }
    if (-not $ClassAllowed) {
      throw "OpenPGP signature class '$SigClass' is not permitted for mode '$AllowedSignatureClass'."
    }

    if ($PrimaryFingerprints.Count -gt 0 -and $PrimaryFpr -cnotin $PrimaryFingerprints) {
      throw "OpenPGP primary key fingerprint '$PrimaryFpr' is not in pinned PrimaryFingerprints."
    }
    if ($SigningKeyFingerprints.Count -gt 0 -and $SignerFpr -cnotin $SigningKeyFingerprints) {
      throw "OpenPGP signing key fingerprint '$SignerFpr' is not in pinned SigningKeyFingerprints."
    }

    $SigExpiry = $null
    $SigExpireSec = 0L
    if ([long]::TryParse($ExpireTsText, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$SigExpireSec) -and $SigExpireSec -gt 0) {
      $SigExpiry = [DateTimeOffset]::FromUnixTimeSeconds($SigExpireSec)
      if ($SigExpiry -le $NowUtc) {
        throw "OpenPGP signature expired at $($SigExpiry.ToString('o'))."
      }
    }

    # Check primary key and actual signing subkey validity & expiration directly (ignoring unused expired sibling subkeys).
    $KeyInfo = Get-OpenPgpKeyExpirationInfo -GpgExecutable $GpgExe -HomeDir $TempHome -KeyringPath $KeyringPath `
      -PrimaryFingerprint $PrimaryFpr -SignerFingerprint $SignerFpr
    if ($KeyInfo.PrimaryValidity -cin 'e', 'r') {
      throw "OpenPGP primary key '$PrimaryFpr' is expired or revoked (validity '$($KeyInfo.PrimaryValidity)')."
    }
    if ($KeyInfo.SignerValidity -cin 'e', 'r') {
      throw "OpenPGP signing key '$SignerFpr' is expired or revoked (validity '$($KeyInfo.SignerValidity)')."
    }
    if ($null -ne $KeyInfo.PrimaryExpiry -and $KeyInfo.PrimaryExpiry -le $NowUtc) {
      throw "OpenPGP primary key '$PrimaryFpr' expired at $($KeyInfo.PrimaryExpiry.ToString('o'))."
    }
    if ($null -ne $KeyInfo.SignerExpiry -and $KeyInfo.SignerExpiry -le $NowUtc) {
      throw "OpenPGP signing key '$SignerFpr' expired at $($KeyInfo.SignerExpiry.ToString('o'))."
    }

    $EarliestExpiry = $null
    foreach ($CandidateExpiry in @($SigExpiry, $KeyInfo.PrimaryExpiry, $KeyInfo.SignerExpiry)) {
      if ($null -ne $CandidateExpiry) {
        if ($null -eq $EarliestExpiry -or $CandidateExpiry -lt $EarliestExpiry) {
          $EarliestExpiry = $CandidateExpiry
        }
      }
    }

    if ($Clearsigned) {
      if (-not (Test-Path -LiteralPath $VerifiedOutputPath -PathType Leaf)) {
        throw 'OpenPGP clearsigned verification succeeded without producing the expected verified output file.'
      }
      $OutItem = Get-Item -LiteralPath $VerifiedOutputPath -Force -ErrorAction Stop
      if (($OutItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or -not [string]::IsNullOrEmpty($OutItem.LinkTarget)) {
        throw 'OpenPGP clearsigned verified output path must not be a reparse point.'
      }
      if ($OutItem.Length -le 0 -or $OutItem.Length -gt $Script:InstallerVerificationMaxChecksumBytes) {
        throw "OpenPGP clearsigned verified output size ($($OutItem.Length) bytes) is out of bounds."
      }
    }

    return [pscustomobject]@{
      Verified           = $true
      Scheme             = 'OpenPGP'
      PrimaryFingerprint = $PrimaryFpr
      SignerFingerprint  = $SignerFpr
      HashAlgorithm      = $HashAlgoName
      SignatureClass     = $SigClass
      ExpiresAtUtc       = $EarliestExpiry
    }
  } finally {
    if ($GpgConfCmd) {
      try {
        $null = Invoke-IsolatedGpgProcess -GpgExecutable $GpgConfCmd.Source -Arguments @('--homedir', $TempHome, '--kill', 'all') -TimeoutSeconds 5
      } catch { $null = $_ }
    }
    Remove-Item -LiteralPath $TempHome -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Resolve-InstallerVerificationTrustRoot {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$RawRoot,
    [AllowNull()][string]$TaskRootPath,
    [string]$RootName = 'default'
  )

  $Scheme = [string]$RawRoot['Scheme']
  if ($Scheme -cnotin 'OpenPGP', 'Minisign', 'PublicKey') {
    throw "Trust root '$RootName' has unsupported Scheme '$Scheme'. Allowed: OpenPGP, Minisign, PublicKey."
  }

  $KeyBytes = $null
  $KeySha256 = $null
  $KeySource = $null
  $HasInline = $RawRoot.Contains('PublicKey') -and -not [string]::IsNullOrWhiteSpace([string]$RawRoot['PublicKey'])
  $HasKeyFile = ($RawRoot.Contains('KeyringFile') -and -not [string]::IsNullOrWhiteSpace([string]$RawRoot['KeyringFile'])) -or
                ($RawRoot.Contains('PublicKeyFile') -and -not [string]::IsNullOrWhiteSpace([string]$RawRoot['PublicKeyFile']))
  if ($RawRoot.Contains('PublicKeyUrl') -or $RawRoot.Contains('KeyringUrl')) {
    throw "Trust root '$RootName' must be statically pinned; remote key URLs are forbidden."
  }
  if ($HasInline -and $HasKeyFile) {
    throw "Trust root '$RootName' cannot specify both inline PublicKey and a key file."
  }
  if (-not $HasInline -and -not $HasKeyFile) {
    throw "Trust root '$RootName' requires either inline PublicKey or a task-local KeyringFile/PublicKeyFile."
  }

  if ($HasInline) {
    $InlineText = [string]$RawRoot['PublicKey']
    $KeyBytes = [Text.Encoding]::UTF8.GetBytes($InlineText)
    if ($KeyBytes.Length -eq 0 -or $KeyBytes.Length -gt $Script:InstallerVerificationMaxKeyBytes) {
      throw "Trust root '$RootName' inline PublicKey size is out of bounds."
    }
    $KeySha256 = Get-InstallerVerificationBytesSha256 -Bytes $KeyBytes
    $KeySource = 'Inline'
  } else {
    $RelFile = if ($RawRoot.Contains('KeyringFile') -and -not [string]::IsNullOrWhiteSpace([string]$RawRoot['KeyringFile'])) {
      [string]$RawRoot['KeyringFile']
    } else {
      [string]$RawRoot['PublicKeyFile']
    }
    $MaxKeyLimit = if ($Scheme -ceq 'OpenPGP') { $Script:InstallerVerificationMaxKeyBytes } else { $Script:InstallerVerificationMaxSignatureBytes }
    $LoadedKey = Resolve-InstallerVerificationKeyFile -RelativePath $RelFile -TaskRootPath $TaskRootPath -MaxBytes $MaxKeyLimit
    $KeyBytes = $LoadedKey.Bytes
    $KeySha256 = $LoadedKey.Sha256
    $KeySource = "File:$RelFile"
  }

  $Resolved = [ordered]@{
    Name      = $RootName
    Scheme    = $Scheme
    KeyBytes  = $KeyBytes
    KeySha256 = $KeySha256
    KeySource = $KeySource
  }

  switch ($Scheme) {
    'OpenPGP' {
      $AllowedKeys = @('Scheme', 'PublicKey', 'KeyringFile', 'PublicKeyFile', 'PrimaryFingerprints', 'SigningKeyFingerprints', 'AllowCanonicalTextChecksumSignature')
      foreach ($k in $RawRoot.Keys) {
        if ($k -cnotin $AllowedKeys) { throw "Unknown OpenPGP trust root option '$k' on '$RootName'." }
      }
      $PrimaryList = [Collections.Generic.List[string]]::new()
      foreach ($f in @($RawRoot['PrimaryFingerprints'])) {
        if ($null -eq $f) { continue }
        $Norm = ([string]$f -replace '\s+', '').ToUpperInvariant()
        if ($Norm -cnotmatch '^[0-9A-F]{40}$') { throw "Trust root '$RootName' has invalid v4 PrimaryFingerprint '$f'." }
        $PrimaryList.Add($Norm)
      }
      $SigningList = [Collections.Generic.List[string]]::new()
      foreach ($f in @($RawRoot['SigningKeyFingerprints'])) {
        if ($null -eq $f) { continue }
        $Norm = ([string]$f -replace '\s+', '').ToUpperInvariant()
        if ($Norm -cnotmatch '^[0-9A-F]{40}$') { throw "Trust root '$RootName' has invalid v4 SigningKeyFingerprint '$f'." }
        $SigningList.Add($Norm)
      }
      if ($PrimaryList.Count -eq 0 -and $SigningList.Count -eq 0) {
        throw "OpenPGP trust root '$RootName' requires at least one PrimaryFingerprints or SigningKeyFingerprints entry."
      }
      $Resolved['PrimaryFingerprints'] = [string[]]@($PrimaryList | Sort-Object -Unique)
      $Resolved['SigningKeyFingerprints'] = [string[]]@($SigningList | Sort-Object -Unique)
      $Resolved['AllowCanonicalTextChecksumSignature'] = [bool]$RawRoot['AllowCanonicalTextChecksumSignature']
    }
    'Minisign' {
      $AllowedKeys = @('Scheme', 'PublicKey', 'PublicKeyFile', 'AllowLegacyEd', 'TrustedCommentPattern', 'TrustedCommentVersionPattern')
      foreach ($k in $RawRoot.Keys) {
        if ($k -cnotin $AllowedKeys) { throw "Unknown Minisign trust root option '$k' on '$RootName'." }
      }
      $Resolved['AllowLegacyEd'] = [bool]$RawRoot['AllowLegacyEd']
      $Resolved['TrustedCommentPattern'] = if ($RawRoot.Contains('TrustedCommentPattern') -and -not [string]::IsNullOrWhiteSpace([string]$RawRoot['TrustedCommentPattern'])) {
        $Pat = [string]$RawRoot['TrustedCommentPattern']
        $null = [regex]::new($Pat)
        $Pat
      } else { '' }
      $Resolved['TrustedCommentVersionPattern'] = if ($RawRoot.Contains('TrustedCommentVersionPattern') -and -not [string]::IsNullOrWhiteSpace([string]$RawRoot['TrustedCommentVersionPattern'])) {
        $VPat = [string]$RawRoot['TrustedCommentVersionPattern']
        $null = [regex]::new($VPat)
        $VPat
      } else { '' }
    }
    'PublicKey' {
      $AllowedKeys = @('Scheme', 'PublicKey', 'PublicKeyFile', 'Profile')
      foreach ($k in $RawRoot.Keys) {
        if ($k -cnotin $AllowedKeys) { throw "Unknown PublicKey trust root option '$k' on '$RootName'." }
      }
      $Profile = [string]$RawRoot['Profile']
      $AllowedProfiles = @(
        'EcdsaP256Sha256DerBase64', 'EcdsaP384Sha384DerBase64', 'EcdsaP521Sha512DerBase64', 'EcdsaP256Sha256DerRaw',
        'RsaPssSha256Base64', 'RsaPssSha512Base64', 'RsaPkcs1Sha256Base64', 'RsaPkcs1Sha512Base64'
      )
      if ($Profile -cnotin $AllowedProfiles) {
        throw "PublicKey trust root '$RootName' requires an explicit Profile ($($AllowedProfiles -join ', '))."
      }
      $Resolved['Profile'] = $Profile
    }
  }
  return $Resolved
}

function Test-InstallerDetachedSignature {
  <#
  .SYNOPSIS
    Verify a local file against a detached cryptographic signature (or clearsigned OpenPGP document) using a pinned trust root.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][Collections.IDictionary]$TrustRoot,
    [byte[]]$SignatureBytes,
    [string]$SignatureText,
    [string]$SignaturePath,
    [switch]$Clearsigned,
    [string]$VerifiedOutputPath,
    [ValidateSet('Binary', 'CanonicalText', 'BinaryOrCanonicalText')][string]$OpenPgpSignatureClass = 'Binary',
    [string]$ExpectedVersion,
    [string]$TaskRootPath,
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )

  $ResolvedRoot = if ($TrustRoot.Contains('KeyBytes') -and $TrustRoot['KeyBytes'] -is [byte[]]) {
    $TrustRoot
  } else {
    Resolve-InstallerVerificationTrustRoot -RawRoot $TrustRoot -TaskRootPath $TaskRootPath -RootName ($TrustRoot['Name'] ?? 'inline')
  }

  $TargetItem = Get-Item -LiteralPath $Path -ErrorAction Stop
  if ($TargetItem -isnot [IO.FileInfo]) { throw "Verification target '$Path' is not a filesystem file." }

  $RawSigBytes = $null
  if (-not $Clearsigned) {
    $SourceCount = 0
    if ($PSBoundParameters.ContainsKey('SignatureBytes') -and $null -ne $SignatureBytes) { $SourceCount++ }
    if ($PSBoundParameters.ContainsKey('SignatureText') -and -not [string]::IsNullOrWhiteSpace($SignatureText)) { $SourceCount++ }
    if ($PSBoundParameters.ContainsKey('SignaturePath') -and -not [string]::IsNullOrWhiteSpace($SignaturePath)) { $SourceCount++ }
    if ($SourceCount -ne 1) {
      throw 'Test-InstallerDetachedSignature requires exactly one of -SignatureBytes, -SignatureText, or -SignaturePath.'
    }
    if ($PSBoundParameters.ContainsKey('SignatureBytes')) {
      $RawSigBytes = $SignatureBytes
    } elseif ($PSBoundParameters.ContainsKey('SignatureText')) {
      $RawSigBytes = [Text.Encoding]::UTF8.GetBytes($SignatureText)
    } else {
      $SigFile = Get-Item -LiteralPath $SignaturePath -ErrorAction Stop
      if ($SigFile -isnot [IO.FileInfo] -or $SigFile.Length -le 0 -or $SigFile.Length -gt $Script:InstallerVerificationMaxSignatureBytes) {
        throw "Detached signature file '$SignaturePath' is missing, empty, or exceeds $($Script:InstallerVerificationMaxSignatureBytes) bytes."
      }
      $RawSigBytes = [IO.File]::ReadAllBytes($SigFile.FullName)
    }
    if ($RawSigBytes.Length -eq 0 -or $RawSigBytes.Length -gt $Script:InstallerVerificationMaxSignatureBytes) {
      throw "Detached signature size ($($RawSigBytes.Length) bytes) is out of bounds (max $($Script:InstallerVerificationMaxSignatureBytes) bytes)."
    }
  } else {
    if ($ResolvedRoot.Scheme -cne 'OpenPGP') {
      throw "Clearsigned verification is only supported for OpenPGP trust roots (got '$($ResolvedRoot.Scheme)')."
    }
  }

  $IdentityBefore = Get-InstallerTrackingFileIdentity -Path $TargetItem.FullName
  $Result = switch ($ResolvedRoot.Scheme) {
    'OpenPGP' {
      Test-InstallerOpenPgpSignature -TargetPath $TargetItem.FullName -KeyringBytes $ResolvedRoot.KeyBytes `
        -PrimaryFingerprints $ResolvedRoot.PrimaryFingerprints -SigningKeyFingerprints $ResolvedRoot.SigningKeyFingerprints `
        -SignatureBytes $RawSigBytes -Clearsigned:$Clearsigned -VerifiedOutputPath $VerifiedOutputPath `
        -AllowedSignatureClass $OpenPgpSignatureClass -NowUtc $NowUtc
    }
    'Minisign' {
      Import-InstallerVerificationMinisign
      $Mini = [Dumplings.Verification.MinisignVerifier]::VerifyFile($TargetItem.FullName, $ResolvedRoot.KeyBytes, $RawSigBytes, [bool]$ResolvedRoot.AllowLegacyEd)
      if (-not [string]::IsNullOrEmpty($ResolvedRoot.TrustedCommentPattern)) {
        if ($Mini.TrustedComment -cnotmatch $ResolvedRoot.TrustedCommentPattern) {
          throw "Minisign trusted comment '$($Mini.TrustedComment)' did not match pinned TrustedCommentPattern."
        }
      }
      if (-not [string]::IsNullOrWhiteSpace($ExpectedVersion)) {
        $BoundVersionMatched = $false
        if (-not [string]::IsNullOrEmpty($ResolvedRoot.TrustedCommentVersionPattern)) {
          $VMatch = [regex]::Match($Mini.TrustedComment, $ResolvedRoot.TrustedCommentVersionPattern)
          if ($VMatch.Success) {
            $Extracted = if ($VMatch.Groups['version'].Success) { $VMatch.Groups['version'].Value } elseif ($VMatch.Groups.Count -gt 1) { $VMatch.Groups[1].Value } else { $VMatch.Value }
            if ([StringComparer]::Ordinal.Equals($Extracted, $ExpectedVersion)) { $BoundVersionMatched = $true }
          }
        } else {
          # Inspect whitespace-delimited fields: check structured version:<v>/version=<v> first,
          # otherwise strip known installer extensions and extract the full version token (including
          # arbitrary prerelease or +build suffixes, stopping only before well-known arch/packaging tokens).
          $ExtRegex = '\.(?:exe|msi|msix|msixbundle|appx|appxbundle|zip|tar\.gz|tgz|tar\.xz|tar\.zst|7z|cab|dmg|AppImage|deb|rpm|nupkg)$'
          $ArchSuffixRegex = '(?:-(?:x64|x86|arm64|amd64|ia32|win32|win64|windows|setup|installer|portable|unsigned|signed))+$'
          $Fields = @($Mini.TrustedComment -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
          $ExplicitVersions = [Collections.Generic.List[string]]::new()
          foreach ($RawField in $Fields) {
            $StructMatch = [regex]::Match($RawField, '\Aversion[:=]v?(?<ver>[^\s]+)\z', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($StructMatch.Success) {
              $ExplicitVersions.Add($StructMatch.Groups['ver'].Value)
            }
          }
          if ($ExplicitVersions.Count -gt 0) {
            $AllMatch = $true
            foreach ($Ev in $ExplicitVersions) {
              if (-not [StringComparer]::Ordinal.Equals($Ev, $ExpectedVersion)) {
                $AllMatch = $false
                break
              }
            }
            $BoundVersionMatched = $AllMatch
          } else {
            foreach ($RawField in $Fields) {
              $CleanField = [regex]::Replace($RawField, '\A(?:file|filename|artifact)[:=]', '', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
              $CleanField = [regex]::Replace($CleanField, $ExtRegex, '', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
              $CleanField = [regex]::Replace($CleanField, $ArchSuffixRegex, '', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
              $VerMatch = [regex]::Match($CleanField, '(?<![0-9A-Za-z.])(?:(?<![0-9A-Za-z])v)?(?<ver>\d+(?:\.\d+)+(?:-[0-9A-Za-z.\-_]+)?(?:\+[0-9A-Za-z.\-]+)?)\z')
              if ($VerMatch.Success -and [StringComparer]::Ordinal.Equals($VerMatch.Groups['ver'].Value, $ExpectedVersion)) {
                $BoundVersionMatched = $true
                break
              }
            }
          }
        }
        if (-not $BoundVersionMatched) {
          throw "Minisign trusted comment '$($Mini.TrustedComment)' does not bind expected version '$ExpectedVersion'."
        }
      }
      [pscustomobject]@{
        Verified         = $true
        Scheme           = 'Minisign'
        KeyIdHex         = $Mini.KeyIdHex
        Algorithm        = $Mini.Algorithm
        TrustedComment   = $Mini.TrustedComment
        UntrustedComment = $Mini.UntrustedComment
        ExpiresAtUtc     = $null
      }
    }
    'PublicKey' {
      Import-InstallerVerificationBcl
      $Pub = [Dumplings.Verification.PublicKeyVerifier]::VerifyFile($TargetItem.FullName, $ResolvedRoot.KeyBytes, $RawSigBytes, $ResolvedRoot.Profile)
      [pscustomobject]@{
        Verified        = $true
        Scheme          = 'PublicKey'
        Profile         = $Pub.Profile
        KeyType         = $Pub.KeyType
        Algorithm       = $Pub.Algorithm
        PublicKeySha256 = $Pub.PublicKeySha256
        ExpiresAtUtc    = $null
      }
    }
  }
  $IdentityAfter = Get-InstallerTrackingFileIdentity -Path $TargetItem.FullName
  if ($IdentityBefore -cne $IdentityAfter) {
    throw 'Target file changed during cryptographic signature verification.'
  }
  return $Result
}

function Resolve-InstallerVerificationConfig {
  <#
  .SYNOPSIS
    Parse and validate static task-level Config.InstallerVerification, resolving all pinned trust roots once.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param (
    [AllowNull()][Collections.IDictionary]$Config,
    [AllowNull()][string]$TaskRootPath
  )

  if ($null -eq $Config) { return $null }
  $AllowedTop = @(
    'Required', 'Mode', 'RequireChecksum', 'RequireSignature', 'RequireDirectSignature',
    'ChecksumTrustRoot', 'SignatureTrustRoot', 'AllowedChecksumTrustRoots', 'AllowedSignatureTrustRoots',
    'Signature', 'TrustRoots'
  )
  foreach ($Key in $Config.Keys) {
    if ($Key -cnotin $AllowedTop) {
      throw "Unknown InstallerVerification configuration key '$Key'."
    }
  }

  $Required = if ($Config.Contains('Required')) { [bool]$Config['Required'] } else { $true }
  $Mode = if ($Config.Contains('Mode') -and -not [string]::IsNullOrWhiteSpace([string]$Config['Mode'])) { [string]$Config['Mode'] } else { 'Enforce' }
  if ($Mode -cnotin 'Enforce', 'Warn') {
    throw "InstallerVerification.Mode must be 'Enforce' or 'Warn' (got '$Mode')."
  }

  $TrustRoots = New-InstallerOrdinalDictionary
  if ($Config.Contains('Signature') -and $null -ne $Config['Signature']) {
    if ($Config['Signature'] -isnot [Collections.IDictionary]) {
      throw 'InstallerVerification.Signature must be a dictionary.'
    }
    $TrustRoots['default'] = Resolve-InstallerVerificationTrustRoot -RawRoot $Config['Signature'] -TaskRootPath $TaskRootPath -RootName 'default'
  }
  if ($Config.Contains('TrustRoots') -and $null -ne $Config['TrustRoots']) {
    if ($Config['TrustRoots'] -isnot [Collections.IDictionary]) {
      throw 'InstallerVerification.TrustRoots must be a dictionary.'
    }
    foreach ($Entry in $Config['TrustRoots'].GetEnumerator()) {
      $Name = [string]$Entry.Key
      if ([string]::IsNullOrWhiteSpace($Name) -or $Entry.Value -isnot [Collections.IDictionary]) {
        throw "InstallerVerification.TrustRoots entry '$Name' must be a non-empty name mapped to a dictionary."
      }
      if ($TrustRoots.Contains($Name)) {
        throw "Duplicate InstallerVerification trust root name '$Name'."
      }
      $TrustRoots[$Name] = Resolve-InstallerVerificationTrustRoot -RawRoot $Entry.Value -TaskRootPath $TaskRootPath -RootName $Name
    }
  }

  $ChecksumTrustRoot = if ($Config.Contains('ChecksumTrustRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Config['ChecksumTrustRoot'])) { [string]$Config['ChecksumTrustRoot'] } else { '' }
  $SignatureTrustRoot = if ($Config.Contains('SignatureTrustRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Config['SignatureTrustRoot'])) { [string]$Config['SignatureTrustRoot'] } else { '' }
  if ($ChecksumTrustRoot -and -not $TrustRoots.Contains($ChecksumTrustRoot)) {
    throw "InstallerVerification.ChecksumTrustRoot '$ChecksumTrustRoot' is not defined in TrustRoots."
  }
  if ($SignatureTrustRoot -and -not $TrustRoots.Contains($SignatureTrustRoot)) {
    throw "InstallerVerification.SignatureTrustRoot '$SignatureTrustRoot' is not defined in TrustRoots."
  }

  $AllowedChecksumRoots = [Collections.Generic.List[string]]::new()
  foreach ($r in @($Config['AllowedChecksumTrustRoots'])) {
    if ($null -eq $r) { continue }
    $rn = [string]$r
    if (-not $TrustRoots.Contains($rn)) { throw "AllowedChecksumTrustRoots references undefined trust root '$rn'." }
    $AllowedChecksumRoots.Add($rn)
  }
  $AllowedSignatureRoots = [Collections.Generic.List[string]]::new()
  foreach ($r in @($Config['AllowedSignatureTrustRoots'])) {
    if ($null -eq $r) { continue }
    $rn = [string]$r
    if (-not $TrustRoots.Contains($rn)) { throw "AllowedSignatureTrustRoots references undefined trust root '$rn'." }
    $AllowedSignatureRoots.Add($rn)
  }

  return [ordered]@{
    Required                   = $Required
    Mode                       = $Mode
    RequireChecksum            = [bool]$Config['RequireChecksum']
    RequireSignature           = [bool]$Config['RequireSignature']
    RequireDirectSignature     = [bool]$Config['RequireDirectSignature']
    ChecksumTrustRoot          = $ChecksumTrustRoot
    SignatureTrustRoot         = $SignatureTrustRoot
    AllowedChecksumTrustRoots  = [string[]]$AllowedChecksumRoots.ToArray()
    AllowedSignatureTrustRoots = [string[]]$AllowedSignatureRoots.ToArray()
    TrustRoots                 = $TrustRoots
  }
}

function ConvertTo-CanonicalHeadersDigest {
  param ([AllowNull()][Collections.IDictionary]$Headers)
  if ($null -eq $Headers -or $Headers.Count -eq 0) { return '' }
  $Normalized = [ordered]@{}
  foreach ($Name in @($Headers.Keys | Sort-Object -CaseSensitive)) {
    $Normalized[[string]$Name.ToLowerInvariant()] = [string[]]@($Headers[$Name])
  }
  return Get-InstallerVerificationStringSha256 -Text ($Normalized | ConvertTo-Json -Depth 6 -Compress)
}

function Resolve-StageTrustRoot {
  param (
    [Parameter(Mandatory)][ValidateSet('Checksum', 'Signature')][string]$Stage,
    [string]$RequestedName,
    [AllowNull()][Collections.IDictionary]$ResolvedConfig
  )

  if ($null -eq $ResolvedConfig -or $ResolvedConfig.TrustRoots.Count -eq 0) {
    throw "Cryptographic $Stage verification requires a committed trust root in Config.InstallerVerification."
  }
  $PinnedDefault = if ($Stage -ceq 'Checksum') { $ResolvedConfig.ChecksumTrustRoot } else { $ResolvedConfig.SignatureTrustRoot }
  $Allowlist = if ($Stage -ceq 'Checksum') { $ResolvedConfig.AllowedChecksumTrustRoots } else { $ResolvedConfig.AllowedSignatureTrustRoots }

  $SelectedName = if (-not [string]::IsNullOrWhiteSpace($RequestedName)) {
    $RequestedName
  } elseif (-not [string]::IsNullOrWhiteSpace($PinnedDefault)) {
    $PinnedDefault
  } elseif ($ResolvedConfig.TrustRoots.Contains('default')) {
    'default'
  } elseif ($ResolvedConfig.TrustRoots.Count -eq 1) {
    @($ResolvedConfig.TrustRoots.Keys)[0]
  } else {
    throw "Multiple trust roots exist in Config.InstallerVerification; specify -$($Stage)TrustRoot explicitly."
  }

  if (-not $ResolvedConfig.TrustRoots.Contains($SelectedName)) {
    throw "$Stage verification references unknown committed trust root '$SelectedName'."
  }
  if (-not [string]::IsNullOrWhiteSpace($PinnedDefault) -and $SelectedName -cne $PinnedDefault) {
    throw "$Stage verification cannot override static Config.InstallerVerification.$($Stage)TrustRoot '$PinnedDefault' with '$SelectedName'."
  }
  if ($Allowlist.Count -gt 0 -and $SelectedName -cnotin $Allowlist) {
    throw "$Stage trust root '$SelectedName' is not permitted by Config.InstallerVerification.Allowed$($Stage)TrustRoots."
  }
  return $ResolvedConfig.TrustRoots[$SelectedName]
}

function Get-InstallerVerificationTrustRootPolicyObject {
  param ([AllowNull()][Collections.IDictionary]$Root)
  if ($null -eq $Root) { return $null }
  $Obj = [ordered]@{
    Name      = $Root.Name
    Scheme    = $Root.Scheme
    KeySha256 = $Root.KeySha256
  }
  switch ($Root.Scheme) {
    'OpenPGP' {
      $Obj['PrimaryFingerprints'] = @($Root.PrimaryFingerprints)
      $Obj['SigningKeyFingerprints'] = @($Root.SigningKeyFingerprints)
      $Obj['AllowCanonicalTextChecksumSignature'] = [bool]$Root.AllowCanonicalTextChecksumSignature
    }
    'Minisign' {
      $Obj['AllowLegacyEd'] = [bool]$Root.AllowLegacyEd
      $Obj['TrustedCommentPattern'] = [string]$Root.TrustedCommentPattern
      $Obj['TrustedCommentVersionPattern'] = [string]$Root.TrustedCommentVersionPattern
    }
    'PublicKey' {
      $Obj['Profile'] = [string]$Root.Profile
    }
  }
  return $Obj
}

function New-InstallerVerificationSpec {
  <#
  .SYNOPSIS
    Validate and normalize a per-installer verification specification against static Config.InstallerVerification.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param (
    [Parameter(Mandatory)][string]$InstallerUrl,
    [Parameter(Mandatory)][Collections.IDictionary]$RawSpec,
    [AllowNull()][Collections.IDictionary]$ResolvedConfig
  )

  $AllowedKeys = @(
    'ExpectedHash', 'ChecksumAlgorithm', 'ChecksumFormat', 'ChecksumUrl', 'ChecksumText',
    'ChecksumFileName', 'RequireFilenameMatch', 'ChecksumSignatureUrl', 'ChecksumSignatureText',
    'ChecksumClearsigned', 'ChecksumTrustRoot',
    'SignatureUrl', 'SignatureText', 'SignaturePath', 'SignatureTrustRoot', 'ExpectedVersion',
    'Headers', 'Mode', 'AllowHttpSignedSidecar'
  )
  foreach ($Key in $RawSpec.Keys) {
    if ($Key -cnotin $AllowedKeys) {
      if ($Key -cin 'TrustRoot', 'PublicKey', 'KeyringFile', 'PublicKeyFile') {
        throw "Inline trust root option '$Key' is forbidden in runtime verification specs; pin trust roots in Config.InstallerVerification."
      }
      throw "Unknown installer verification option '$Key'."
    }
  }

  $CanonicalUrl = Get-InstallerVerificationUrlKey -Uri $InstallerUrl

  # Effective Mode with static Enforce floor precedence.
  $RequestedMode = if ($RawSpec.Contains('Mode') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['Mode'])) { [string]$RawSpec['Mode'] } else { '' }
  if ($RequestedMode -and $RequestedMode -cnotin 'Enforce', 'Warn') {
    throw "Verification Mode must be 'Enforce' or 'Warn' (got '$RequestedMode')."
  }
  $StaticMode = if ($null -ne $ResolvedConfig) { $ResolvedConfig.Mode } else { '' }
  if ($StaticMode -ceq 'Enforce' -and $RequestedMode -ceq 'Warn') {
    throw "Cannot downgrade static Config.InstallerVerification Mode 'Enforce' to 'Warn'."
  }
  $EffectiveMode = if ($StaticMode -ceq 'Enforce') { 'Enforce' } elseif ($RequestedMode) { $RequestedMode } elseif ($StaticMode) { $StaticMode } else { 'Enforce' }

  $Headers = if ($RawSpec.Contains('Headers') -and $null -ne $RawSpec['Headers']) {
    if ($RawSpec['Headers'] -isnot [Collections.IDictionary]) { throw 'Verification Headers must be a dictionary.' }
    $RawSpec['Headers']
  } else { @{} }
  $HeadersDigest = ConvertTo-CanonicalHeadersDigest -Headers $Headers
  $AllowHttpSigned = [bool]$RawSpec['AllowHttpSignedSidecar']

  # Stage 1: Checksum sources (strict XOR)
  $HasExpectedHash = $RawSpec.Contains('ExpectedHash') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ExpectedHash'])
  $HasChecksumText = $RawSpec.Contains('ChecksumText') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ChecksumText'])
  $HasChecksumUrl = $RawSpec.Contains('ChecksumUrl') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ChecksumUrl'])
  $ChecksumSourceCount = [int]$HasExpectedHash + [int]$HasChecksumText + [int]$HasChecksumUrl
  if ($ChecksumSourceCount -gt 1) {
    throw 'Specify at most one checksum source: ExpectedHash, ChecksumText, or ChecksumUrl.'
  }
  $HasChecksum = $ChecksumSourceCount -eq 1

  $ChecksumAlgorithm = if ($RawSpec.Contains('ChecksumAlgorithm') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ChecksumAlgorithm'])) {
    $Algo = ([string]$RawSpec['ChecksumAlgorithm']).ToUpperInvariant()
    if ($Algo -cnotin 'SHA256', 'SHA384', 'SHA512') { throw "Unsupported ChecksumAlgorithm '$Algo'." }
    $Algo
  } else { '' }
  $ChecksumFormat = if ($RawSpec.Contains('ChecksumFormat') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ChecksumFormat'])) {
    $Fmt = [string]$RawSpec['ChecksumFormat']
    if ($Fmt -cnotin 'Auto', 'Base64', 'Bare') { throw "Unsupported ChecksumFormat '$Fmt'." }
    $Fmt
  } else { 'Auto' }

  # Checksum signature sub-stage (strict XOR)
  $HasChecksumSigUrl = $RawSpec.Contains('ChecksumSignatureUrl') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ChecksumSignatureUrl'])
  $HasChecksumSigText = $RawSpec.Contains('ChecksumSignatureText') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ChecksumSignatureText'])
  $HasChecksumClearsigned = [bool]$RawSpec['ChecksumClearsigned']
  $ChecksumSigCount = [int]$HasChecksumSigUrl + [int]$HasChecksumSigText + [int]$HasChecksumClearsigned
  if ($ChecksumSigCount -gt 1) {
    throw 'Specify at most one checksum signature source: ChecksumSignatureUrl, ChecksumSignatureText, or ChecksumClearsigned.'
  }
  $HasChecksumSig = $ChecksumSigCount -eq 1
  if ($HasChecksumSig -and -not $HasChecksum) {
    throw 'Checksum signature options require a ChecksumUrl or ChecksumText source.'
  }
  if ($HasChecksumSig -and $HasExpectedHash) {
    throw 'Checksum signature options cannot be combined with ExpectedHash; use ChecksumUrl or ChecksumText.'
  }
  if (-not $HasChecksumSig -and $RawSpec.Contains('ChecksumTrustRoot') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ChecksumTrustRoot'])) {
    throw 'ChecksumTrustRoot requires ChecksumSignatureUrl, ChecksumSignatureText, or ChecksumClearsigned.'
  }

  $ChecksumUrlCanonical = ''
  if ($HasChecksumUrl) {
    $ChecksumUrlCanonical = Get-InstallerVerificationUrlKey -Uri ([string]$RawSpec['ChecksumUrl'])
    if ($ChecksumUrlCanonical.StartsWith('http://', [StringComparison]::OrdinalIgnoreCase)) {
      if (-not ($AllowHttpSigned -and $HasChecksumSig -and $Headers.Count -eq 0)) {
        throw "ChecksumUrl '$ChecksumUrlCanonical' must use HTTPS (HTTP is permitted only for cryptographically signed sidecars with AllowHttpSignedSidecar and no custom headers)."
      }
    }
  }
  $ChecksumSigUrlCanonical = ''
  if ($HasChecksumSigUrl) {
    $ChecksumSigUrlCanonical = Get-InstallerVerificationUrlKey -Uri ([string]$RawSpec['ChecksumSignatureUrl'])
    if ($ChecksumSigUrlCanonical.StartsWith('http://', [StringComparison]::OrdinalIgnoreCase)) {
      if (-not ($AllowHttpSigned -and $Headers.Count -eq 0)) {
        throw "ChecksumSignatureUrl '$ChecksumSigUrlCanonical' must use HTTPS unless AllowHttpSignedSidecar is enabled with no custom headers."
      }
    }
  }

  $ResolvedChecksumRoot = $null
  if ($HasChecksumSig) {
    $ResolvedChecksumRoot = Resolve-StageTrustRoot -Stage 'Checksum' -RequestedName ([string]$RawSpec['ChecksumTrustRoot']) -ResolvedConfig $ResolvedConfig
    if ($HasChecksumClearsigned -and $ResolvedChecksumRoot.Scheme -cne 'OpenPGP') {
      throw "ChecksumClearsigned requires an OpenPGP trust root (got '$($ResolvedChecksumRoot.Scheme)')."
    }
  }

  $EffectiveTargetFileName = ''
  if ($HasChecksum) {
    if ($RawSpec.Contains('ChecksumFileName') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ChecksumFileName'])) {
      $EffectiveTargetFileName = [string]$RawSpec['ChecksumFileName']
    } elseif (-not $HasExpectedHash -and $ChecksumFormat -ceq 'Auto') {
      $EffectiveTargetFileName = Get-InstallerVerificationFileNameFromUrl -InstallerUrl $CanonicalUrl
    }
  }

  # Stage 2: Direct installer detached signature sources (strict XOR)
  $HasSigUrl = $RawSpec.Contains('SignatureUrl') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['SignatureUrl'])
  $HasSigText = $RawSpec.Contains('SignatureText') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['SignatureText'])
  $HasSigPath = $RawSpec.Contains('SignaturePath') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['SignaturePath'])
  $SigSourceCount = [int]$HasSigUrl + [int]$HasSigText + [int]$HasSigPath
  if ($SigSourceCount -gt 1) {
    throw 'Specify at most one direct signature source: SignatureUrl, SignatureText, or SignaturePath.'
  }
  $HasDirectSig = $SigSourceCount -eq 1
  if (-not $HasDirectSig -and $RawSpec.Contains('SignatureTrustRoot') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['SignatureTrustRoot'])) {
    throw 'SignatureTrustRoot requires SignatureUrl, SignatureText, or SignaturePath.'
  }

  $SigUrlCanonical = ''
  if ($HasSigUrl) {
    $SigUrlCanonical = Get-InstallerVerificationUrlKey -Uri ([string]$RawSpec['SignatureUrl'])
    if ($SigUrlCanonical.StartsWith('http://', [StringComparison]::OrdinalIgnoreCase)) {
      if (-not ($AllowHttpSigned -and $Headers.Count -eq 0)) {
        throw "SignatureUrl '$SigUrlCanonical' must use HTTPS unless AllowHttpSignedSidecar is enabled with no custom headers."
      }
    }
  }
  $SigPathSha256 = ''
  $SigPathBytes = $null
  if ($HasSigPath) {
    $SigFile = Get-Item -LiteralPath ([string]$RawSpec['SignaturePath']) -ErrorAction Stop
    if ($SigFile -isnot [IO.FileInfo] -or $SigFile.Length -le 0 -or $SigFile.Length -gt $Script:InstallerVerificationMaxSignatureBytes) {
      throw "SignaturePath '$($RawSpec['SignaturePath'])' is missing, empty, or exceeds $($Script:InstallerVerificationMaxSignatureBytes) bytes."
    }
    $SigPathBytes = [IO.File]::ReadAllBytes($SigFile.FullName)
    if ($SigPathBytes.Length -eq 0 -or $SigPathBytes.Length -gt $Script:InstallerVerificationMaxSignatureBytes) {
      throw "SignaturePath '$($RawSpec['SignaturePath'])' size is out of bounds."
    }
    $SigPathSha256 = Get-InstallerVerificationBytesSha256 -Bytes $SigPathBytes
  }

  $ResolvedSigRoot = $null
  if ($HasDirectSig) {
    $ResolvedSigRoot = Resolve-StageTrustRoot -Stage 'Signature' -RequestedName ([string]$RawSpec['SignatureTrustRoot']) -ResolvedConfig $ResolvedConfig
  }

  if (-not $HasChecksum -and -not $HasDirectSig) {
    throw 'Installer verification spec must specify at least one checksum or detached signature check.'
  }

  # Validate inline static checksums eagerly (no network calls).
  if ($HasExpectedHash) {
    if ([bool]$RawSpec['RequireFilenameMatch']) {
      throw 'ExpectedHash carries no filename and cannot be combined with RequireFilenameMatch.'
    }
    $null = ConvertFrom-ChecksumText -Text ([string]$RawSpec['ExpectedHash']) -Algorithm $ChecksumAlgorithm -ChecksumFormat $ChecksumFormat
  } elseif ($HasChecksumText -and -not $HasChecksumClearsigned) {
    $TextBytesLen = [Text.Encoding]::UTF8.GetByteCount([string]$RawSpec['ChecksumText'])
    if ($TextBytesLen -gt $Script:InstallerVerificationMaxChecksumBytes) {
      throw "Inline ChecksumText exceeds $($Script:InstallerVerificationMaxChecksumBytes) bytes."
    }
  }
  if ($HasChecksumSigText) {
    if ([Text.Encoding]::UTF8.GetByteCount([string]$RawSpec['ChecksumSignatureText']) -gt $Script:InstallerVerificationMaxSignatureBytes) {
      throw "Inline ChecksumSignatureText exceeds $($Script:InstallerVerificationMaxSignatureBytes) bytes."
    }
  }
  if ($HasSigText) {
    if ([Text.Encoding]::UTF8.GetByteCount([string]$RawSpec['SignatureText']) -gt $Script:InstallerVerificationMaxSignatureBytes) {
      throw "Inline SignatureText exceeds $($Script:InstallerVerificationMaxSignatureBytes) bytes."
    }
  }

  # Enforce static config policy floor requirements.
  if ($null -ne $ResolvedConfig) {
    if ($ResolvedConfig.RequireChecksum -and -not $HasChecksum) {
      throw "Installer '$CanonicalUrl' violates Config.InstallerVerification.RequireChecksum."
    }
    if ($ResolvedConfig.RequireDirectSignature -and -not $HasDirectSig) {
      throw "Installer '$CanonicalUrl' violates Config.InstallerVerification.RequireDirectSignature."
    }
    if ($ResolvedConfig.RequireSignature -and -not ($HasDirectSig -or $HasChecksumSig)) {
      throw "Installer '$CanonicalUrl' violates Config.InstallerVerification.RequireSignature (requires direct signature or signed checksum manifest)."
    }
  }

  $ExpectedVersion = if ($RawSpec.Contains('ExpectedVersion') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpec['ExpectedVersion'])) {
    [string]$RawSpec['ExpectedVersion']
  } else { '' }

  $DigestInput = [ordered]@{
    SchemaVersion = 'v1'
    Mode          = $EffectiveMode
    Checksum      = if ($HasChecksum) {
      [ordered]@{
        ExpectedHash             = if ($HasExpectedHash) { ([string]$RawSpec['ExpectedHash']).Trim() } else { '' }
        ChecksumTextSha256       = if ($HasChecksumText) { Get-InstallerVerificationStringSha256 -Text ([string]$RawSpec['ChecksumText']) } else { '' }
        ChecksumUrl              = $ChecksumUrlCanonical
        HeadersDigest            = if ($HasChecksumUrl) { $HeadersDigest } else { '' }
        Algorithm                = $ChecksumAlgorithm
        Format                   = $ChecksumFormat
        EffectiveTargetFileName  = $EffectiveTargetFileName
        RequireFilenameMatch     = [bool]$RawSpec['RequireFilenameMatch']
        AllowHttpSignedSidecar   = $AllowHttpSigned
        ChecksumClearsigned      = $HasChecksumClearsigned
        ChecksumSigTextSha256    = if ($HasChecksumSigText) { Get-InstallerVerificationStringSha256 -Text ([string]$RawSpec['ChecksumSignatureText']) } else { '' }
        ChecksumSigUrl           = $ChecksumSigUrlCanonical
        ChecksumSigHeadersDigest = if ($HasChecksumSigUrl) { $HeadersDigest } else { '' }
        ChecksumTrustRoot        = Get-InstallerVerificationTrustRootPolicyObject -Root $ResolvedChecksumRoot
      }
    } else { $null }
    DirectSignature = if ($HasDirectSig) {
      [ordered]@{
        SignatureTextSha256   = if ($HasSigText) { Get-InstallerVerificationStringSha256 -Text ([string]$RawSpec['SignatureText']) } else { '' }
        SignaturePathSha256   = $SigPathSha256
        SignatureUrl          = $SigUrlCanonical
        HeadersDigest         = if ($HasSigUrl) { $HeadersDigest } else { '' }
        AllowHttpSignedSidecar = $AllowHttpSigned
        SignatureTrustRoot    = Get-InstallerVerificationTrustRootPolicyObject -Root $ResolvedSigRoot
        ExpectedVersion       = $ExpectedVersion
      }
    } else { $null }
  }
  $PolicyDigest = Get-InstallerVerificationStringSha256 -Text ($DigestInput | ConvertTo-Json -Depth 12 -Compress)

  return [ordered]@{
    InstallerUrl             = $CanonicalUrl
    Mode                     = $EffectiveMode
    PolicyDigest             = $PolicyDigest
    Headers                  = Copy-Object -Value $Headers
    HeadersDigest            = $HeadersDigest
    AllowHttpSignedSidecar   = $AllowHttpSigned
    HasChecksum              = $HasChecksum
    ExpectedHash             = if ($HasExpectedHash) { [string]$RawSpec['ExpectedHash'] } else { '' }
    ChecksumText             = if ($HasChecksumText) { [string]$RawSpec['ChecksumText'] } else { '' }
    ChecksumUrl              = $ChecksumUrlCanonical
    ChecksumAlgorithm        = $ChecksumAlgorithm
    ChecksumFormat           = $ChecksumFormat
    EffectiveTargetFileName  = $EffectiveTargetFileName
    RequireFilenameMatch     = [bool]$RawSpec['RequireFilenameMatch']
    HasChecksumSignature     = $HasChecksumSig
    ChecksumClearsigned      = $HasChecksumClearsigned
    ChecksumSignatureText    = if ($HasChecksumSigText) { [string]$RawSpec['ChecksumSignatureText'] } else { '' }
    ChecksumSignatureUrl     = $ChecksumSigUrlCanonical
    ChecksumTrustRoot        = $ResolvedChecksumRoot
    HasDirectSignature       = $HasDirectSig
    SignatureText            = if ($HasSigText) { [string]$RawSpec['SignatureText'] } else { '' }
    SignaturePath            = if ($HasSigPath) { [string]$RawSpec['SignaturePath'] } else { '' }
    SignatureBytes           = $SigPathBytes
    SignatureUrl             = $SigUrlCanonical
    SignatureTrustRoot       = $ResolvedSigRoot
    ExpectedVersion          = $ExpectedVersion
    RawSpec                  = Copy-Object -Value $RawSpec
  }
}

function Get-InstallerSidecarOrigin {
  param ([Parameter(Mandatory)][uri]$Uri)
  return "$($Uri.Scheme.ToLowerInvariant())://$($Uri.IdnHost.ToLowerInvariant()):$($Uri.Port)"
}

function Invoke-InstallerSidecarFetch {
  <#
  .SYNOPSIS
    Fetch a remote sidecar artifact with bounded manual redirects, origin-scoped headers, no cookies, total deadline, and role byte caps.
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory)][string]$Uri,
    [Parameter(Mandatory)][int]$MaxBytes,
    [Collections.IDictionary]$Headers,
    [bool]$AllowHttp = $false,
    $SidecarFetcher,
    [Collections.IDictionary]$RawCache,
    [int]$TimeoutSeconds = 60,
    [Net.Http.HttpMessageHandler]$MessageHandler
  )

  $CanonicalUrl = Get-InstallerVerificationUrlKey -Uri $Uri
  $HeadersDigest = ConvertTo-CanonicalHeadersDigest -Headers $Headers
  $CacheKey = "${CanonicalUrl}|${HeadersDigest}"

  if ($null -ne $RawCache -and $RawCache.Contains($CacheKey)) {
    $CachedBytes = [byte[]]$RawCache[$CacheKey]
    if ($CachedBytes.Length -eq 0 -or $CachedBytes.Length -gt $MaxBytes) {
      throw "Cached sidecar '$CanonicalUrl' size ($($CachedBytes.Length) bytes) exceeds role limit ($MaxBytes bytes)."
    }
    return $CachedBytes
  }

  $InitialUri = [uri]$CanonicalUrl
  if ($InitialUri.Scheme -ieq 'http' -and -not $AllowHttp) {
    throw "Sidecar URL '$CanonicalUrl' must use HTTPS."
  }
  if ($InitialUri.Scheme -ieq 'http' -and $null -ne $Headers -and $Headers.Count -gt 0) {
    throw "Custom headers are not permitted on non-HTTPS sidecar URL '$CanonicalUrl'."
  }

  if ($null -ne $SidecarFetcher) {
    $Fetched = & $SidecarFetcher $CanonicalUrl $Headers $MaxBytes
    $Bytes = if ($Fetched -is [byte[]]) {
      $Fetched
    } elseif ($Fetched -is [string]) {
      [Text.Encoding]::UTF8.GetBytes($Fetched)
    } elseif ($Fetched -is [object[]] -and $Fetched.Length -gt 0 -and $Fetched[0] -is [byte]) {
      [byte[]]$Fetched
    } else {
      throw "SidecarFetcher for '$CanonicalUrl' must return byte[] or string."
    }
    if ($Bytes.Length -eq 0 -or $Bytes.Length -gt $MaxBytes) {
      throw "Fetched sidecar '$CanonicalUrl' size ($($Bytes.Length) bytes) is empty or exceeds the $MaxBytes-byte limit."
    }
    if ($null -ne $RawCache) { $RawCache[$CacheKey] = $Bytes }
    return $Bytes
  }

  $InitialOrigin = Get-InstallerSidecarOrigin -Uri $InitialUri
  $OwnHandler = $null -eq $MessageHandler
  $Handler = if ($OwnHandler) {
    $h = [Net.Http.SocketsHttpHandler]::new()
    $h.AllowAutoRedirect = $false
    $h.UseCookies = $false
    $h.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
    $h
  } else {
    $MessageHandler
  }
  $Client = [Net.Http.HttpClient]::new($Handler, $false)
  $Client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
  $Cts = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
  try {
    $CurrentUri = $InitialUri
    $SawHttps = $InitialUri.Scheme -ieq 'https'
    $MaxRedirects = 5
    for ($Hop = 0; $Hop -le $MaxRedirects; $Hop++) {
      if ($CurrentUri.Scheme -notin 'https', 'http') {
        throw "Sidecar redirect to unsupported scheme '$($CurrentUri.Scheme)' rejected."
      }
      if (-not [string]::IsNullOrEmpty($CurrentUri.UserInfo)) {
        throw 'Sidecar URL or redirect target must not contain embedded credentials.'
      }
      if ($CurrentUri.Scheme -ieq 'https') {
        $SawHttps = $true
      } elseif ($SawHttps) {
        throw "Refusing HTTPS-to-HTTP downgrade when fetching sidecar '$CanonicalUrl'."
      } elseif (-not $AllowHttp) {
        throw "Sidecar URL '$($CurrentUri.AbsoluteUri)' must use HTTPS."
      }

      $CurrentOrigin = Get-InstallerSidecarOrigin -Uri $CurrentUri
      $Request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $CurrentUri)
      $Response = $null
      try {
        if ($null -ne $Headers -and $Headers.Count -gt 0 -and $CurrentOrigin -ceq $InitialOrigin) {
          foreach ($Entry in $Headers.GetEnumerator()) {
            $null = $Request.Headers.TryAddWithoutValidation([string]$Entry.Key, [string[]]$Entry.Value)
          }
        }
        $Response = $Client.SendAsync($Request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $Cts.Token).GetAwaiter().GetResult()
        $StatusCode = [int]$Response.StatusCode
        if ($StatusCode -in 301, 302, 303, 307, 308) {
          if ($Hop -eq $MaxRedirects) {
            throw "Sidecar fetch for '$CanonicalUrl' exceeded $MaxRedirects redirects."
          }
          $Location = $Response.Headers.Location
          if ($null -eq $Location) {
            throw "Sidecar redirect response ($StatusCode) omitted Location header."
          }
          $NextUri = if ($Location.IsAbsoluteUri) { $Location } else { [uri]::new($CurrentUri, $Location) }
          $CurrentUri = $NextUri
          continue
        }
        if ($StatusCode -ne 200) {
          throw "Sidecar fetch for '$CanonicalUrl' failed with HTTP $StatusCode (only HTTP 200 complete responses are accepted)."
        }
        $DeclaredLength = $Response.Content.Headers.ContentLength
        if ($null -ne $DeclaredLength -and $DeclaredLength -gt $MaxBytes) {
          throw "Sidecar '$CanonicalUrl' Content-Length ($DeclaredLength bytes) exceeds the $MaxBytes-byte limit."
        }

        $Stream = $Response.Content.ReadAsStreamAsync($Cts.Token).GetAwaiter().GetResult()
        $Memory = [IO.MemoryStream]::new()
        try {
          $Buffer = [byte[]]::new(32768)
          $Total = 0L
          while (($Read = $Stream.ReadAsync($Buffer, 0, $Buffer.Length, $Cts.Token).GetAwaiter().GetResult()) -gt 0) {
            $Total += $Read
            if ($Total -gt $MaxBytes) {
              throw "Sidecar '$CanonicalUrl' exceeded the $MaxBytes-byte download limit."
            }
            $Memory.Write($Buffer, 0, $Read)
          }
          $Bytes = $Memory.ToArray()
          if ($Bytes.Length -eq 0) {
            throw "Sidecar '$CanonicalUrl' returned an empty response."
          }
          if ($null -ne $RawCache) { $RawCache[$CacheKey] = $Bytes }
          return $Bytes
        } finally {
          $Memory.Dispose()
          $Stream.Dispose()
        }
      } finally {
        if ($null -ne $Response) { $Response.Dispose() }
        $Request.Dispose()
      }
    }
    throw "Sidecar fetch for '$CanonicalUrl' failed."
  } finally {
    $Cts.Dispose()
    $Client.Dispose()
    if ($OwnHandler) { $Handler.Dispose() }
  }
}

function Test-InstallerVerificationReceiptValid {
  <#
  .SYNOPSIS
    Check whether a stored verifier-owned receipt satisfies an obligation for exact file content SHA-256 at the current UTC time.
  #>
  [OutputType([bool])]
  param (
    [AllowNull()]$Receipt,
    [Parameter(Mandatory)][string]$PolicyDigest,
    [Parameter(Mandatory)][string]$ContentSha256,
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )

  if ($null -eq $Receipt -or $Receipt -isnot [Collections.IDictionary]) { return $false }
  if ($Receipt['Verified'] -ne $true) { return $false }
  if ([string]$Receipt['Mode'] -cne 'Enforce') { return $false }
  if ([string]$Receipt['PolicyDigest'] -cne $PolicyDigest) { return $false }
  if ([string]$Receipt['ContentSha256'] -cne $ContentSha256.ToUpperInvariant()) { return $false }
  $Expiry = $Receipt['ExpiresAtUtc']
  if ($null -ne $Expiry) {
    $ExpiryDto = if ($Expiry -is [DateTimeOffset]) { $Expiry } else {
      $Parsed = [DateTimeOffset]::MinValue
      if ([DateTimeOffset]::TryParse([string]$Expiry, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$Parsed)) { $Parsed } else { return $false }
    }
    if ($ExpiryDto -le $NowUtc) { return $false }
  }
  return $true
}

function Merge-InstallerFileEvidence {
  <#
  .SYNOPSIS
    Merge file evidence into a destination dictionary without erasing existing verification receipts on shared paths.
  #>
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Destination,
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][Collections.IDictionary]$Entry
  )

  if (-not $Destination.Contains($Path) -or $Destination[$Path] -isnot [Collections.IDictionary]) {
    $Destination[$Path] = [ordered]@{}
  }
  $Target = $Destination[$Path]
  foreach ($Pair in $Entry.GetEnumerator()) {
    $Key = [string]$Pair.Key
    if ($Key -ceq 'Verifications' -and $Pair.Value -is [Collections.IDictionary]) {
      if (-not $Target.Contains('Verifications') -or $Target['Verifications'] -isnot [Collections.IDictionary]) {
        $Target['Verifications'] = New-InstallerOrdinalDictionary
      }
      foreach ($Rec in $Pair.Value.GetEnumerator()) {
        $Target['Verifications'][[string]$Rec.Key] = Copy-Object -Value $Rec.Value
      }
    } else {
      $Target[$Key] = Copy-Object -Value $Pair.Value
    }
  }
}

function New-InstallerVerificationCache {
  return @{
    RawSidecars       = New-InstallerOrdinalDictionary
    VerifiedManifests = New-InstallerOrdinalDictionary
  }
}

function Invoke-InstallerArtifactVerification {
  <#
  .SYNOPSIS
    Verify one complete local installer file against a resolved verification specification.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][Collections.IDictionary]$Spec,
    [Collections.IDictionary]$Cache,
    $SidecarFetcher,
    $Logger = { param($Message, $Level) Write-Verbose "[$Level] $Message" },
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )

  Import-InstallerVerificationBcl
  $File = Get-Item -LiteralPath $Path -ErrorAction Stop
  if ($File -isnot [IO.FileInfo] -or $File.Length -le 0) {
    throw "Installer file '$Path' is missing or empty."
  }

  $IdentityBefore = Get-InstallerTrackingFileIdentity -Path $File.FullName
  $ActualSha256 = [Dumplings.Verification.InstallerHashUtility]::ComputeFileHashHex($File.FullName, 'SHA256')
  if ((Get-InstallerTrackingFileIdentity -Path $File.FullName) -cne $IdentityBefore) {
    throw 'Installer file changed while computing SHA-256.'
  }

  $RawCache = if ($null -ne $Cache) { $Cache['RawSidecars'] } else { $null }
  $VerifiedCache = if ($null -ne $Cache) { $Cache['VerifiedManifests'] } else { $null }

  try {
    $ChecksumResult = $null
    $ChecksumSigResult = $null
    $DirectSigResult = $null
    $EarliestExpiry = $null

    if ($Spec.HasChecksum) {
      $ManifestText = $null
      if (-not [string]::IsNullOrWhiteSpace($Spec.ExpectedHash)) {
        $Parsed = ConvertFrom-ChecksumText -Text $Spec.ExpectedHash -Algorithm $Spec.ChecksumAlgorithm -ChecksumFormat $Spec.ChecksumFormat
        $ChecksumResult = if ($Parsed.Algorithm -ceq 'SHA256') {
          if (-not [Dumplings.Verification.InstallerHashUtility]::FixedTimeEqualsHex($ActualSha256, $Parsed.Hash)) {
            throw "Installer SHA256 checksum mismatch: expected '$($Parsed.Hash)', observed '$ActualSha256'."
          }
          [pscustomobject]@{ Verified = $true; Algorithm = 'SHA256'; ExpectedHash = $Parsed.Hash; ObservedHash = $ActualSha256 }
        } else {
          Test-InstallerChecksum -Path $File.FullName -Algorithm $Parsed.Algorithm -ExpectedHash $Parsed.Hash
        }
      } else {
        $ChecksumBytes = if (-not [string]::IsNullOrWhiteSpace($Spec.ChecksumText)) {
          [Text.Encoding]::UTF8.GetBytes($Spec.ChecksumText)
        } else {
          Invoke-InstallerSidecarFetch -Uri $Spec.ChecksumUrl -MaxBytes $Script:InstallerVerificationMaxChecksumBytes `
            -Headers $Spec.Headers -AllowHttp:($Spec.AllowHttpSignedSidecar -and $Spec.HasChecksumSignature) `
            -SidecarFetcher $SidecarFetcher -RawCache $RawCache
        }
        if ($ChecksumBytes.Length -eq 0 -or $ChecksumBytes.Length -gt $Script:InstallerVerificationMaxChecksumBytes) {
          throw "Checksum sidecar size ($($ChecksumBytes.Length) bytes) is out of bounds."
        }
        $ChecksumContentSha = Get-InstallerVerificationBytesSha256 -Bytes $ChecksumBytes

        if ($Spec.HasChecksumSignature) {
          $ChecksumSigBytes = if ($Spec.ChecksumClearsigned) {
            [byte[]]@()
          } elseif (-not [string]::IsNullOrWhiteSpace($Spec.ChecksumSignatureText)) {
            [Text.Encoding]::UTF8.GetBytes($Spec.ChecksumSignatureText)
          } else {
            Invoke-InstallerSidecarFetch -Uri $Spec.ChecksumSignatureUrl -MaxBytes $Script:InstallerVerificationMaxSignatureBytes `
              -Headers $Spec.Headers -AllowHttp:$Spec.AllowHttpSignedSidecar `
              -SidecarFetcher $SidecarFetcher -RawCache $RawCache
          }
          $ChecksumSigSha = if ($Spec.ChecksumClearsigned) { 'CLEARSIGNED' } else { Get-InstallerVerificationBytesSha256 -Bytes $ChecksumSigBytes }
          $RootPolicyObj = Get-InstallerVerificationTrustRootPolicyObject -Root $Spec.ChecksumTrustRoot
          $RootPolicyDigest = Get-InstallerVerificationStringSha256 -Text ($RootPolicyObj | ConvertTo-Json -Depth 8 -Compress)
          $VerifiedKey = "${ChecksumContentSha}|${ChecksumSigSha}|${RootPolicyDigest}"

          if ($null -ne $VerifiedCache -and $VerifiedCache.Contains($VerifiedKey)) {
            $CachedManifest = $VerifiedCache[$VerifiedKey]
            if ($null -eq $CachedManifest.ExpiresAtUtc -or $CachedManifest.ExpiresAtUtc -gt $NowUtc) {
              $ManifestText = $CachedManifest.VerifiedText
              $ChecksumSigResult = $CachedManifest.SignatureResult
            }
          }

          if ($null -eq $ManifestText) {
            $TempDir = New-TempFolder
            try {
              $TempChecksumFile = Join-Path $TempDir 'checksums.input'
              [IO.File]::WriteAllBytes($TempChecksumFile, $ChecksumBytes)
              if ($Spec.ChecksumClearsigned) {
                $VerifiedOut = Join-Path $TempDir 'checksums.verified'
                $ChecksumSigResult = Test-InstallerDetachedSignature -Path $TempChecksumFile -TrustRoot $Spec.ChecksumTrustRoot `
                  -Clearsigned -VerifiedOutputPath $VerifiedOut -OpenPgpSignatureClass 'CanonicalText' -NowUtc $NowUtc
                $ManifestText = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($VerifiedOut))
              } else {
                $SigClass = if ($Spec.ChecksumTrustRoot.Scheme -ceq 'OpenPGP' -and $Spec.ChecksumTrustRoot.AllowCanonicalTextChecksumSignature) {
                  'BinaryOrCanonicalText'
                } else { 'Binary' }
                $ChecksumSigResult = Test-InstallerDetachedSignature -Path $TempChecksumFile -TrustRoot $Spec.ChecksumTrustRoot `
                  -SignatureBytes $ChecksumSigBytes -OpenPgpSignatureClass $SigClass -NowUtc $NowUtc
                $ManifestText = [Text.Encoding]::UTF8.GetString($ChecksumBytes)
              }
            } finally {
              Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if ($null -ne $VerifiedCache) {
              $VerifiedCache[$VerifiedKey] = [pscustomobject]@{
                VerifiedText    = $ManifestText
                SignatureResult = $ChecksumSigResult
                ExpiresAtUtc    = $ChecksumSigResult.ExpiresAtUtc
              }
            }
          }
          if ($null -ne $ChecksumSigResult.ExpiresAtUtc) {
            $EarliestExpiry = $ChecksumSigResult.ExpiresAtUtc
          }
        } else {
          $ManifestText = [Text.Encoding]::UTF8.GetString($ChecksumBytes)
        }

        $Parsed = ConvertFrom-ChecksumText -Text $ManifestText -Algorithm $Spec.ChecksumAlgorithm -ChecksumFormat $Spec.ChecksumFormat `
          -FileName $Spec.EffectiveTargetFileName -RequireFilenameMatch:$Spec.RequireFilenameMatch
        $ChecksumResult = if ($Parsed.Algorithm -ceq 'SHA256') {
          if (-not [Dumplings.Verification.InstallerHashUtility]::FixedTimeEqualsHex($ActualSha256, $Parsed.Hash)) {
            throw "Installer SHA256 checksum mismatch: expected '$($Parsed.Hash)', observed '$ActualSha256'."
          }
          [pscustomobject]@{ Verified = $true; Algorithm = 'SHA256'; ExpectedHash = $Parsed.Hash; ObservedHash = $ActualSha256 }
        } else {
          Test-InstallerChecksum -Path $File.FullName -Algorithm $Parsed.Algorithm -ExpectedHash $Parsed.Hash
        }
      }
    }

    if ($Spec.HasDirectSignature) {
      $SigBytes = if (-not [string]::IsNullOrWhiteSpace($Spec.SignatureText)) {
        [Text.Encoding]::UTF8.GetBytes($Spec.SignatureText)
      } elseif ($Spec.Contains('SignatureBytes') -and $Spec['SignatureBytes'] -is [byte[]] -and $Spec['SignatureBytes'].Length -gt 0) {
        [byte[]]$Spec['SignatureBytes']
      } elseif (-not [string]::IsNullOrWhiteSpace($Spec.SignaturePath)) {
        $SigFile = Get-Item -LiteralPath $Spec.SignaturePath -ErrorAction Stop
        if ($SigFile -isnot [IO.FileInfo] -or $SigFile.Length -le 0 -or $SigFile.Length -gt $Script:InstallerVerificationMaxSignatureBytes) {
          throw "SignaturePath '$($Spec.SignaturePath)' is invalid or exceeds $($Script:InstallerVerificationMaxSignatureBytes) bytes."
        }
        [IO.File]::ReadAllBytes($SigFile.FullName)
      } else {
        Invoke-InstallerSidecarFetch -Uri $Spec.SignatureUrl -MaxBytes $Script:InstallerVerificationMaxSignatureBytes `
          -Headers $Spec.Headers -AllowHttp:$Spec.AllowHttpSignedSidecar `
          -SidecarFetcher $SidecarFetcher -RawCache $RawCache
      }

      $DirectSigResult = Test-InstallerDetachedSignature -Path $File.FullName -TrustRoot $Spec.SignatureTrustRoot `
        -SignatureBytes $SigBytes -OpenPgpSignatureClass 'Binary' -ExpectedVersion $Spec.ExpectedVersion -NowUtc $NowUtc
      if ($null -ne $DirectSigResult.ExpiresAtUtc) {
        if ($null -eq $EarliestExpiry -or $DirectSigResult.ExpiresAtUtc -lt $EarliestExpiry) {
          $EarliestExpiry = $DirectSigResult.ExpiresAtUtc
        }
      }
    }

    $IdentityAfter = Get-InstallerTrackingFileIdentity -Path $File.FullName
    if ($IdentityBefore -cne $IdentityAfter) {
      throw 'Installer file changed during verification.'
    }

    $SummaryParts = [Collections.Generic.List[string]]::new()
    if ($ChecksumResult) { $SummaryParts.Add("checksum($($ChecksumResult.Algorithm))") }
    if ($ChecksumSigResult) { $SummaryParts.Add("checksum-sig($($ChecksumSigResult.Scheme))") }
    if ($DirectSigResult) { $SummaryParts.Add("signature($($DirectSigResult.Scheme))") }
    $Summary = $SummaryParts -join ' + '
    $null = & $Logger "Verified installer '$($Spec.InstallerUrl)': $Summary" 'Info'

    return [ordered]@{
      Verified          = $true
      Mode              = $Spec.Mode
      ContentSha256     = $ActualSha256
      PolicyDigest      = $Spec.PolicyDigest
      ExpiresAtUtc      = $EarliestExpiry
      Summary           = $Summary
      Checksum          = $ChecksumResult
      ChecksumSignature = $ChecksumSigResult
      DirectSignature   = $DirectSigResult
    }
  } catch {
    if ($Spec.Mode -ceq 'Warn') {
      $null = & $Logger "Installer verification warning for '$($Spec.InstallerUrl)' (Mode=Warn): $($_.Exception.Message)" 'Warning'
      return [ordered]@{
        Verified     = $false
        Mode         = 'Warn'
        ContentSha256 = $ActualSha256
        PolicyDigest = $Spec.PolicyDigest
        ExpiresAtUtc = $null
        Error        = $_.Exception.Message
      }
    }
    throw
  }
}

function Resolve-PackageTaskVerificationObligations {
  <#
  .SYNOPSIS
    Resolve all per-row verification specs for a candidate release against static Config.InstallerVerification and runtime registrations.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$CandidateState,
    [AllowNull()][Collections.IDictionary]$VerificationConfig,
    [AllowNull()][Collections.IDictionary]$Verifications,
    [AllowNull()][string]$TaskRootPath,
    [switch]$AllowUnmatchedRegistrations
  )

  $ResolvedConfig = Resolve-InstallerVerificationConfig -Config $VerificationConfig -TaskRootPath $TaskRootPath
  $CandidateUrls = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $NormalizedVerifications = New-InstallerOrdinalDictionary
  if ($null -ne $Verifications) {
    foreach ($Entry in $Verifications.GetEnumerator()) {
      $Key = Get-InstallerVerificationUrlKey -Uri ([string]$Entry.Key)
      $SpecObj = $Entry.Value
      $Raw = if ($SpecObj -is [Collections.IDictionary] -and $SpecObj.Contains('RawSpec')) { $SpecObj['RawSpec'] } else { $SpecObj }
      $ResolvedSpec = New-InstallerVerificationSpec -InstallerUrl $Key -RawSpec $Raw -ResolvedConfig $ResolvedConfig
      if ($NormalizedVerifications.Contains($Key) -and $NormalizedVerifications[$Key].PolicyDigest -cne $ResolvedSpec.PolicyDigest) {
        throw "Conflicting installer verification registrations for '$Key'."
      }
      $NormalizedVerifications[$Key] = $ResolvedSpec
    }
  }

  $ObligationsByIndex = [Collections.Generic.List[object]]::new()
  $Installers = @($CandidateState['Installer'])
  for ($i = 0; $i -lt $Installers.Count; $i++) {
    $Row = $Installers[$i]
    if ($Row -isnot [Collections.IDictionary] -or [string]::IsNullOrWhiteSpace([string]$Row['InstallerUrl'])) {
      if ($null -ne $ResolvedConfig -and $ResolvedConfig.Required) {
        throw "Installer #$($i + 1) has no InstallerUrl but Config.InstallerVerification requires verification."
      }
      $ObligationsByIndex.Add($null)
      continue
    }
    $UrlKey = Get-InstallerVerificationUrlKey -Uri ([string]$Row['InstallerUrl'])
    $null = $CandidateUrls.Add($UrlKey)
    $Spec = if ($NormalizedVerifications.Contains($UrlKey)) { $NormalizedVerifications[$UrlKey] } else { $null }
    if ($null -eq $Spec -and $null -ne $ResolvedConfig -and $ResolvedConfig.Required) {
      throw "Task requires InstallerVerification for '$UrlKey', but no verification specification was registered for this installer."
    }
    $ObligationsByIndex.Add($Spec)
  }

  if (-not $AllowUnmatchedRegistrations) {
    foreach ($Entry in $NormalizedVerifications.GetEnumerator()) {
      if ($Entry.Value.Mode -ceq 'Enforce' -and -not $CandidateUrls.Contains([string]$Entry.Key)) {
        throw "Enforced installer verification registration for '$($Entry.Key)' did not match any installer in the candidate release."
      }
    }
  }

  return [ordered]@{
    ResolvedConfig    = $ResolvedConfig
    SpecsByUrl        = $NormalizedVerifications
    ObligationsByRow  = $ObligationsByIndex.ToArray()
    HasAnyObligation  = @($ObligationsByIndex | Where-Object { $null -ne $_ }).Count -gt 0
  }
}

function Find-CompleteCachedInstallerFile {
  param (
    [Parameter(Mandatory)][string]$CanonicalUrl,
    [string]$RawUrl,
    [AllowNull()][Collections.IDictionary[]]$FileMaps,
    [AllowNull()][Collections.IDictionary]$FileEvidence
  )

  foreach ($Map in @($FileMaps)) {
    if ($null -eq $Map) { continue }
    $CandidatePaths = [Collections.Generic.List[string]]::new()
    if ($Map.Contains($CanonicalUrl)) { $CandidatePaths.Add([string]$Map[$CanonicalUrl]) }
    if ($RawUrl -and $RawUrl -cne $CanonicalUrl -and $Map.Contains($RawUrl)) { $CandidatePaths.Add([string]$Map[$RawUrl]) }
    foreach ($P in $CandidatePaths) {
      if ([string]::IsNullOrWhiteSpace($P)) { continue }
      $File = Get-Item -LiteralPath $P -ErrorAction SilentlyContinue
      if ($File -is [IO.FileInfo]) {
        $Ev = if ($null -ne $FileEvidence -and $FileEvidence.Contains($File.FullName)) { $FileEvidence[$File.FullName] } else { $null }
        if (Test-InstallerTrackingCompleteArtifact -File $File -Observation $Ev) {
          return $File
        }
      }
    }
  }
  return $null
}

function Invoke-PackageTaskInstallerVerification {
  <#
  .SYNOPSIS
    Enforce installer verification and hash-binding for a candidate release BEFORE any acceptance effect.
  .DESCRIPTION
    Resolves obligations, respects WinGetInstallerAcquisitionPolicy (CachedOnly never downloads),
    compares declared InstallerSha256 against observed SHA-256 on every protected row, stamps
    observed SHA-256 onto protected rows lacking a declaration, and stages acquired files and
    receipts until every row passes. Deletes newly staged files on failure.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$CandidateState,
    [AllowNull()][Collections.IDictionary]$VerificationConfig,
    [AllowNull()][Collections.IDictionary]$Verifications,
    [AllowNull()][string]$TaskRootPath,
    [string]$AcquisitionPolicy = 'Full',
    [AllowNull()][Collections.IDictionary[]]$ExistingFileMaps = @(),
    [AllowNull()][Collections.IDictionary]$ExistingFileEvidence = @{},
    [AllowNull()][Collections.IDictionary]$Services,
    $Logger = { param($Message, $Level) Write-Verbose "[$Level] $Message" },
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )

  $AcquisitionPolicy = Resolve-InstallerAcquisitionPolicy -Policy $AcquisitionPolicy
  $Plan = Resolve-PackageTaskVerificationObligations -CandidateState $CandidateState `
    -VerificationConfig $VerificationConfig -Verifications $Verifications -TaskRootPath $TaskRootPath

  if (-not $Plan.HasAnyObligation) {
    return [ordered]@{
      Protected      = $false
      CandidateState = $CandidateState
      StagedFiles    = New-InstallerOrdinalDictionary
      OwnedFiles     = [string[]]@()
      FileEvidence   = New-InstallerPathDictionary
    }
  }

  Import-InstallerVerificationBcl
  $StagedCandidate = Copy-Object -Value $CandidateState
  $StagedFiles = New-InstallerOrdinalDictionary
  $OwnedFiles = [Collections.Generic.List[string]]::new()
  $StagedEvidence = New-InstallerPathDictionary
  $ObservedShaByIdentity = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $Cache = New-InstallerVerificationCache

  $SidecarFetcher = $null
  $Downloader = $null
  if ($null -ne $Services) {
    if ($Services.Keys -ccontains 'Network.InstallerTracking.SidecarFetcher') {
      $Svc = $Services['Network.InstallerTracking.SidecarFetcher']
      if ($Svc -is [Collections.IDictionary] -and $Svc.Contains('Fetch')) { $SidecarFetcher = $Svc['Fetch'] }
      elseif ($Svc -is [scriptblock]) { $SidecarFetcher = $Svc }
    }
    if ($Services.Keys -ccontains 'WinGet.Download') {
      $DlSvc = $Services['WinGet.Download']
      if ($DlSvc -is [Collections.IDictionary] -and $DlSvc.Contains('Invoke-WinGetInstallerDownload')) {
        $Downloader = $DlSvc['Invoke-WinGetInstallerDownload']
      } elseif ($DlSvc -is [scriptblock]) {
        $Downloader = $DlSvc
      }
    }
  }

  $Succeeded = $false
  try {
    $Installers = @($StagedCandidate['Installer'])
    for ($i = 0; $i -lt $Installers.Count; $i++) {
      $Spec = $Plan.ObligationsByRow[$i]
      if ($null -eq $Spec) { continue }
      $Row = $Installers[$i]
      $RawUrl = [string]$Row['InstallerUrl']
      $UrlKey = $Spec.InstallerUrl

      $File = Find-CompleteCachedInstallerFile -CanonicalUrl $UrlKey -RawUrl $RawUrl `
        -FileMaps (@($StagedFiles) + @($ExistingFileMaps)) -FileEvidence $ExistingFileEvidence

      if ($null -eq $File) {
        if ($AcquisitionPolicy -ceq 'CachedOnly') {
          throw "Installer verification for '$UrlKey' requires a complete cached installer file under AcquisitionPolicy 'CachedOnly'."
        }
        $Destination = New-TempFile
        $OwnedFiles.Add($Destination)
        if ($null -ne $Downloader) {
          $DlResult = & $Downloader -Uri $UrlKey -DestinationPath $Destination
          if ($null -eq $DlResult -or $DlResult -is [array] -or [string]$DlResult.DestinationPath -cne $Destination) {
            throw "Injected downloader failed to produce expected destination for '$UrlKey'."
          }
          $File = Get-Item -LiteralPath $Destination -ErrorAction Stop
          if (-not (Test-InstallerTrackingCompleteArtifact -File $File -Observation $DlResult)) {
            throw "Downloaded installer for '$UrlKey' is incomplete."
          }
        } else {
          $DlResult = Invoke-HttpInstallerDownload -Uri $UrlKey -DestinationPath $Destination
          $File = Get-Item -LiteralPath $DlResult.DestinationPath -ErrorAction Stop
          if ($File.FullName -cne $Destination) { $OwnedFiles.Add($File.FullName) }
          if (-not (Test-InstallerTrackingCompleteArtifact -File $File -Observation $DlResult)) {
            throw "Downloaded installer for '$UrlKey' is incomplete."
          }
        }
        $StagedFiles[$UrlKey] = $File.FullName
      }

      $FullPath = $File.FullName
      $IdentityBefore = Get-InstallerTrackingFileIdentity -Path $FullPath
      $ActualSha256 = if ($ObservedShaByIdentity.ContainsKey($IdentityBefore)) {
        $ObservedShaByIdentity[$IdentityBefore]
      } else {
        $Computed = [Dumplings.Verification.InstallerHashUtility]::ComputeFileHashHex($FullPath, 'SHA256')
        if ((Get-InstallerTrackingFileIdentity -Path $FullPath) -cne $IdentityBefore) {
          throw "Installer file '$FullPath' changed while computing SHA-256."
        }
        $ObservedShaByIdentity[$IdentityBefore] = $Computed
        $Computed
      }

      # Bind every candidate row's declared InstallerSha256 against the actual verified bytes BEFORE adoption!
      if ($Row.Contains('InstallerSha256') -and -not [string]::IsNullOrWhiteSpace([string]$Row['InstallerSha256'])) {
        $DeclaredSha = ([string]$Row['InstallerSha256']).Trim().ToUpperInvariant()
        if ($DeclaredSha -cne $ActualSha256) {
          throw "InstallerSha256 mismatch for '$UrlKey': candidate declared '$DeclaredSha', but the installer file has '$ActualSha256'."
        }
      } else {
        $Row['InstallerSha256'] = $ActualSha256
      }

      # Check for an existing valid content-hash-bound receipt before re-verifying.
      $ExistingReceipt = $null
      foreach ($EvMap in @($StagedEvidence, $ExistingFileEvidence)) {
        if ($null -ne $EvMap -and $EvMap.Contains($FullPath) -and $EvMap[$FullPath] -is [Collections.IDictionary]) {
          $RecMap = $EvMap[$FullPath]['Verifications']
          if ($RecMap -is [Collections.IDictionary] -and $RecMap.Contains($Spec.PolicyDigest)) {
            $CandidateRec = $RecMap[$Spec.PolicyDigest]
            if (Test-InstallerVerificationReceiptValid -Receipt $CandidateRec -PolicyDigest $Spec.PolicyDigest -ContentSha256 $ActualSha256 -NowUtc $NowUtc) {
              $ExistingReceipt = $CandidateRec
              break
            }
          }
        }
      }

      $Receipt = if ($null -ne $ExistingReceipt) {
        $ExistingReceipt
      } else {
        $FreshRec = Invoke-InstallerArtifactVerification -Path $FullPath -Spec $Spec `
          -Cache $Cache -SidecarFetcher $SidecarFetcher -Logger $Logger -NowUtc $NowUtc
        if (-not [StringComparer]::Ordinal.Equals([string]$FreshRec.ContentSha256, $ActualSha256)) {
          throw "Installer file '$FullPath' changed between SHA-256 calculation ('$ActualSha256') and verification ('$($FreshRec.ContentSha256)')."
        }
        $FreshRec
      }

      $IdentityAfter = Get-InstallerTrackingFileIdentity -Path $FullPath
      if ($IdentityAfter -cne $IdentityBefore) {
        throw "Installer file '$FullPath' changed during verification."
      }
      $EvEntry = [ordered]@{
        Identity = $IdentityBefore
        Sha256   = $ActualSha256
      }
      if ($Receipt.Verified -and $Receipt.Mode -ceq 'Enforce') {
        $RecDict = New-InstallerOrdinalDictionary
        $RecDict[$Spec.PolicyDigest] = $Receipt
        $EvEntry['Verifications'] = $RecDict
      }
      Merge-InstallerFileEvidence -Destination $StagedEvidence -Path $FullPath -Entry $EvEntry
    }

    $Succeeded = $true
    return [ordered]@{
      Protected      = $true
      CandidateState = $StagedCandidate
      StagedFiles    = $StagedFiles
      OwnedFiles     = [string[]]$OwnedFiles.ToArray()
      FileEvidence   = $StagedEvidence
    }
  } finally {
    if (-not $Succeeded) {
      foreach ($Owned in $OwnedFiles) {
        if (Test-Path -LiteralPath $Owned) {
          Remove-Item -LiteralPath $Owned -Force -ErrorAction SilentlyContinue
        }
      }
    }
  }
}

function Assert-PackageTaskReleaseVerified {
  <#
  .SYNOPSIS
    Verify that a protected release snapshot already has valid content-hash-bound verification receipts before sending notifications.
  #>
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$CandidateState,
    [AllowNull()][Collections.IDictionary]$VerificationConfig,
    [AllowNull()][Collections.IDictionary]$Verifications,
    [AllowNull()][string]$TaskRootPath,
    [AllowNull()][Collections.IDictionary]$FileEvidence,
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )

  $Plan = Resolve-PackageTaskVerificationObligations -CandidateState $CandidateState `
    -VerificationConfig $VerificationConfig -Verifications $Verifications -TaskRootPath $TaskRootPath

  if (-not $Plan.HasAnyObligation) { return }

  $Installers = @($CandidateState['Installer'])
  for ($i = 0; $i -lt $Installers.Count; $i++) {
    $Spec = $Plan.ObligationsByRow[$i]
    if ($null -eq $Spec -or $Spec.Mode -cne 'Enforce') { continue }
    $Row = $Installers[$i]
    $DeclaredSha = if ($Row.Contains('InstallerSha256')) { ([string]$Row['InstallerSha256']).Trim().ToUpperInvariant() } else { '' }
    if ($DeclaredSha -cnotmatch '^[0-9A-F]{64}$') {
      throw "Cannot emit release notification for protected installer '$($Spec.InstallerUrl)' without verified InstallerSha256 evidence."
    }
    $FoundReceipt = $false
    if ($null -ne $FileEvidence) {
      foreach ($EvEntry in $FileEvidence.Values) {
        if ($EvEntry -isnot [Collections.IDictionary]) { continue }
        $RecMap = $EvEntry['Verifications']
        if ($RecMap -is [Collections.IDictionary] -and $RecMap.Contains($Spec.PolicyDigest)) {
          if (Test-InstallerVerificationReceiptValid -Receipt $RecMap[$Spec.PolicyDigest] -PolicyDigest $Spec.PolicyDigest -ContentSha256 $DeclaredSha -NowUtc $NowUtc) {
            $FoundReceipt = $true
            break
          }
        }
      }
    }
    if (-not $FoundReceipt) {
      throw "Cannot emit release notification for protected installer '$($Spec.InstallerUrl)': no valid cryptographic verification receipt exists for the selected snapshot."
    }
  }
}

Export-ModuleMember -Function @(
  'New-InstallerOrdinalDictionary'
  'New-InstallerPathDictionary'
  'Copy-InstallerOrdinalDictionary'
  'Resolve-InstallerAcquisitionPolicy'
  'Get-InstallerVerificationUrlKey'
  'Get-InstallerVerificationFileNameFromUrl'
  'Resolve-InstallerVerificationKeyFile'
  'ConvertFrom-ChecksumText'
  'Test-InstallerChecksum'
  'Test-InstallerDetachedSignature'
  'Resolve-InstallerVerificationConfig'
  'New-InstallerVerificationSpec'
  'Invoke-InstallerSidecarFetch'
  'Test-InstallerVerificationReceiptValid'
  'Merge-InstallerFileEvidence'
  'New-InstallerVerificationCache'
  'Invoke-InstallerArtifactVerification'
  'Resolve-PackageTaskVerificationObligations'
  'Find-CompleteCachedInstallerFile'
  'Invoke-PackageTaskInstallerVerification'
  'Assert-PackageTaskReleaseVerified'
)
